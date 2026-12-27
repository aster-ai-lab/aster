"""Check CLI exports of interactive ACP histories and older text update logs."""
from contextlib import ExitStack
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

import replay
from toolchain import EXE

if os.name == "posix":
    from k_bombadil_slash import Terminal, LEAVE, ENTER, FRAME
    from k_tui_screen import Screen


@unittest.skipUnless(os.environ.get("ASTER_K_PAIR"), "requires paired K CLI")
class Documents(unittest.TestCase):
    def setUp(self):
        stack = self.enterContext(ExitStack())
        self.home = Path(stack.enter_context(tempfile.TemporaryDirectory())).resolve()
        self.pair = Path(os.environ["ASTER_K_PAIR"]).resolve(strict=True)
        self.env = replay.test_environment(self.home, 0)
        self.id = "b4acada2-51ad-4a57-82f7-e6a50d763382"
        self.index = self.home / ".aster/sessions/example" / self.id
        self.index.mkdir(parents=True)
        self.summary = dict(info=dict(id=self.id, cwd=str(self.home)), generated_title="Title",
                            num_messages=2, session_kind="headless", current_model_id="mock/gpt")
        (self.index / "summary.json").write_text(json.dumps(self.summary))
        self.updates = self.index / "updates.jsonl"
        self.write([self.event("user_message_chunk", "first"), self.event("agent_message_chunk", "second")])

    def event(self, kind, text, **extra):
        update = dict(sessionUpdate=kind, content=dict(type="text", text=text), **extra)
        return dict(method="session/update", params=dict(sessionId=self.id, update=update))

    def write(self, items):
        self.updates.write_text("".join(json.dumps(item) + "\n" for item in items))

    def export(self, *args, status=0, sid=None):
        result = subprocess.run([self.pair / ("aster" + EXE), "export", sid or self.id, *args],
                                cwd=self.home, env=self.env, capture_output=True, timeout=15)
        self.assertEqual(result.returncode, status, (result.stdout, result.stderr))
        if status:
            self.assertFalse(result.stdout)
        return result.stdout.decode()

    def test_text_log_coalesces_chunks_and_omits_reasoning(self):
        self.write([self.event("user_message_chunk", "<resume-context>not exported</resume-context> first"),
                    self.event("agent_thought_chunk", "not exported"),
                    self.event("agent_message_chunk", "ans"), self.event("agent_message_chunk", "wer")])
        self.assertEqual(self.export(), "## User\n\nfirst\n\n## Assistant\n\nanswer\n")

    def test_malformed_or_hidden_update_never_truncates_output(self):
        output = self.home / "existing.md"
        output.write_text("existing")
        for invalid in [None, self.event("user_message_chunk", "hidden", _meta={"hideFromScrollback": True}),
                        self.event("tool_call", "private"), self.event("session_rewind", "old")]:
            self.write([self.event("user_message_chunk", "valid"), invalid])
            self.export(output, status=1)
            self.assertEqual(output.read_text(), "existing")

    @unittest.skipUnless(os.name == "posix", "POSIX links and owner permissions")
    def test_export_uses_private_regular_files(self):
        original = self.home / "original"
        original.write_text("preserve me")
        path = self.home / "destination"
        path.symlink_to(original)
        self.export(path, status=1)
        self.assertTrue(path.is_symlink())
        self.assertEqual(original.read_text(), "preserve me")
        path.unlink()
        self.export(path)
        self.assertEqual(path.stat().st_mode & 0o777, 0o600)

    @unittest.skipUnless(os.name == "posix", "real fullscreen terminal")
    def test_rewind_export_uses_only_the_committed_child_prefix_and_rejects_stale_history(self):
        stack = self.enterContext(ExitStack())
        term = Terminal(stack, self.pair, self.home / "interactive")
        self.env = term.env
        view = Screen(term.master, 40, 135)
        view.pending = term.start()
        view.observe("", "mock/gpt", "Type a message")
        original = term.sid
        for text in ["keep my message", "never include discarded text"]:
            view.observe(text, text)
            view.observe("\r", text, replay.CHUNKS[0], "Add a follow-up")
        view.observe("/undo\r", "Keep through turn 1 of 2")
        view.pending = term.turn(b"\r", LEAVE, ENTER, b"mock/gpt", FRAME)
        view.observe("", "keep my message", replay.CHUNKS[0])
        child, = term.sessions() - {original}
        term.turn(b"/exit\r", LEAVE)
        self.assertEqual(term.proc.wait(timeout=10), 0)
        term.close()
        self.assertIn("never include discarded text", self.export(sid=original))
        doc = self.export(sid=child)
        self.assertIn("keep my message", doc)
        self.assertIn(replay.CHUNKS[0], doc)
        self.assertNotIn("never include discarded text", doc)
        history, = term.work.glob(f".aster/sessions/*/{child}/history.k.json")
        facts = history.with_name(child + ".jsonl")
        before = facts.read_bytes()
        output = self.home / "existing.md"
        output.write_text("existing")
        for stale in [before.replace(b"keep my message", b"other statement"),
                      before + b'{"type":"turn.complete"}\n']:
            self.assertNotEqual(before, stale)
            facts.write_bytes(stale)
            self.export(output, sid=child, status=1)
            self.assertEqual(output.read_text(), "existing")
        self.assertEqual(len([r for r in term.model.requests if r.get("stream")]), 2)
