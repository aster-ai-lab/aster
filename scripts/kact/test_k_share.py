"""Paused sharing must reject both entry points without contacting the account service."""
from contextlib import ExitStack
from http.server import ThreadingHTTPServer
import json
import os
from pathlib import Path
import subprocess
import tempfile
import threading
import time
import unittest

import replay
from test_k_tui_host import Service
from toolchain import EXE

if os.name == "posix":
    from k_bombadil_slash import Terminal, LEAVE
    from k_tui_screen import Screen


@unittest.skipUnless(os.environ.get("ASTER_K_PAIR"), "requires paired K CLI")
class Sharing(unittest.TestCase):
    def setUp(self):
        self.stack = self.enterContext(ExitStack())
        self.home = Path(self.stack.enter_context(tempfile.TemporaryDirectory())).resolve() / "home"
        self.pair = Path(os.environ["ASTER_K_PAIR"]).resolve(strict=True)
        self.server = self.stack.enter_context(ThreadingHTTPServer(("127.0.0.1", 0), Service))
        self.calls = self.server.calls = []
        self.replies = self.server.replies = []
        threading.Thread(target=self.server.serve_forever, args=(0.01,), daemon=True).start()
        self.stack.callback(self.server.shutdown)
        self.host = f"http://127.0.0.1:{self.server.server_port}"
        self.auth = dict(GROK_DEPLOYMENT_KEY="test-deployment", GROK_CLI_CHAT_PROXY_BASE_URL=self.host + "/v1",
                         GROK_AGENT_ID="test-agent", GROK_CODE_WEB_URL=self.host + "/web/")
        self.sid = "bca758f0-5e42-426f-b410-7bafc82a23b0"

    def fixture(self):
        self.home.mkdir()
        self.env = replay.test_environment(self.home, 0)
        self.env.update(self.auth)
        self.index = self.home / ".aster/sessions/example" / self.sid
        self.index.mkdir(parents=True)
        summary = dict(info=dict(id=self.sid, cwd=str(self.home)), generated_title="Build report",
                       num_messages=2, session_kind="headless", current_model_id="mock/gpt")
        (self.index / "summary.json").write_text(json.dumps(summary))
        with (self.index / "updates.jsonl").open("w") as sink:
            for kind, text in (("user_message_chunk", "visible question"),
                               ("agent_thought_chunk", "internal-only"), ("agent_message_chunk", "final")):
                update = dict(sessionUpdate=kind, content=dict(type="text", text=text), _meta=dict(extra="internal-only"))
                params = dict(sessionId=self.sid, update=update, _meta=dict(promptId="internal-only"))
                sink.write(json.dumps(dict(method="session/update", params=params)) + "\n")

    def invoke(self, *items, status=1):
        result = subprocess.run([self.pair / ("aster" + EXE), "share", *items], cwd=self.home,
                                env=self.env, capture_output=True, timeout=15)
        self.assertEqual(result.returncode, status, (result.stdout, result.stderr))
        for secret in (b"internal-only", b"test-deployment", b"service-private-message"):
            self.assertNotIn(secret, result.stdout + result.stderr)
        if status:
            self.assertFalse(result.stdout)
        return result

    def test_cli_refuses_before_lookup_or_upload(self):
        self.fixture()
        self.invoke(status=2)
        self.invoke(self.sid, "other", status=2)
        for sid in (self.sid, "../" + self.sid, "53fbba5d-b6d0-4d82-8b2c-ef4610cbe031"):
            self.assertEqual(self.invoke(sid).stderr, b"Error: Session sharing is temporarily disabled\n")
        del self.env["GROK_DEPLOYMENT_KEY"]
        self.assertEqual(self.invoke(self.sid).stderr, b"Error: Session sharing is temporarily disabled\n")
        self.assertFalse(self.calls)

    @unittest.skipUnless(os.name == "posix", "requires fullscreen terminal")
    def test_disabled_preview_cannot_publish_even_with_a_populated_session(self):
        term = Terminal(self.stack, self.pair, self.home)
        term.env.update(self.auth)
        view = Screen(term.master, 40, 135)
        view.pending = term.start()
        view.observe("", "mock/gpt", "Type a message")
        for populated in (False, True):
            if populated:
                view.observe("review the message", "review the message")
                deadline = time.monotonic() + 15
                view.observe("\r", replay.CHUNKS[0], "Add a follow-up")
                # The reply can paint before title, memory and follow-up requests arrive.
                while len(term.model.requests) < 4 and time.monotonic() < deadline:
                    time.sleep(.01)
                self.assertEqual(len(term.model.requests), 4)
                self.assertEqual(sum(bool(r.get("stream")) for r in term.model.requests), 1)
            before = len(term.model.requests)
            screen = view.observe("/share\r", "Session sharing is temporarily disabled")
            self.assertNotIn("Share conversation", screen)
            self.assertNotIn("y upload and share", screen)
            self.assertEqual(len(term.model.requests), before)
            self.assertFalse(self.calls)
        term.turn(b"/exit\r", LEAVE)
        self.assertEqual(term.proc.wait(timeout=10), 0)
        term.close()
        self.assertEqual(len(term.model.requests), before)
        self.assertFalse(self.calls)
