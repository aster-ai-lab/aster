"""Exercise K help routing and recoverable memory errors on an isolated real pair."""
from contextlib import ExitStack
import os
import re
from pathlib import Path
import subprocess
import tempfile
import unittest

if os.name == "posix":
    import termios
    from k_bombadil_slash import LEAVE, Terminal
    from k_tui_screen import Screen


@unittest.skipUnless(os.name == "posix" and os.environ.get("ASTER_K_PAIR"), "requires ASTER_K_PAIR and PTY")
class Recovery(unittest.TestCase):
    def setUp(self):
        stack = self.enterContext(ExitStack())
        home = Path(stack.enter_context(tempfile.TemporaryDirectory())).resolve() / "home"
        self.term = Terminal(stack, Path(os.environ["ASTER_K_PAIR"]).resolve(strict=True), home)

    def test_help_does_not_execute_env_commands(self):
        def invoke(*args, status=0):
            term = self.term
            result = subprocess.run([term.pair / "aster", *args], capture_output=True, timeout=10,
                                    cwd=term.work, env=term.env, stdin=subprocess.DEVNULL)
            self.assertEqual(result.returncode, status, args)
            if status:
                self.assertFalse(result.stdout)
                self.assertIn(b"error:", result.stderr)
            else:
                self.assertFalse(result.stderr)
                self.assertTrue(result.stdout)
            return result.stdout

        def snapshot():
            home = self.term.work.parent
            return {p.relative_to(home): p.read_bytes() for p in home.rglob("*") if p.is_file()}

        before = snapshot()
        for action in ((), ("set",), ("unset",), ("show",)):
            expected = invoke("env", *action, "--help")
            self.assertEqual(invoke("help", "env", *action), expected)
            self.assertEqual(invoke("env", "help", *action), expected)
        self.assertEqual(invoke("version", "--"), invoke("--version"))
        for line in ("version -- extra", "v -- extra", "version --json -- extra",
                     "help env set DUMMY=value", "env help set DUMMY=value", "help env unset DUMMY"):
            invoke(*line.split(), status=2)
        self.assertEqual(before, snapshot())
        self.assertFalse(self.term.model.requests)

    def start(self, resume=None):
        view = Screen(self.term.master, 40, 135)
        view.pending = self.term.start(resume)
        view.observe("", "mock/gpt")
        return view

    def finish(self):
        term = self.term
        term.turn(b"/quit\r", LEAVE)
        self.assertEqual(term.proc.wait(timeout=12), 0)
        self.assertEqual(termios.tcgetattr(term.slave), term.attrs)
        self.assertEqual(term.sessions(), {term.sid})
        self.assertFalse(term.model.requests)
        term.close()

    def test_manual_memory_survives_restart_and_deletion_needs_revision(self):
        view = self.start()
        note = "项目约定使用中文版本说明"
        view.observe("/remember " + note, note)
        saved = view.observe("\r", "Saved workspace memory.", "Add a follow-up")
        self.assertNotIn(note, saved)
        self.finish()
        view = self.start(self.term.sid)
        page = view.observe("/mem list 约定\r", "Stored memories: 1", note)
        found = re.search(r'- "([^"]+)" · semantic', page)
        self.assertIsNotNone(found)
        item = found.group(1)
        page = view.observe(f"/memory read {item}\r", "Revision:", "Type: semantic", "Add a follow-up")
        revision = re.search(r"Revision: ([0-9a-f]{64})", page).group(1)
        other = ("1" if revision[0] == "0" else "0") + revision[1:]
        view.observe(f"/memory delete {item} {other}\r", "Memory record changed.")
        view.observe(f"/mem delete {item} {revision}\r", f'Deleted memory "{item}".')
        view.observe(f"/mem read {item}\r", "Memory record unavailable.")
        self.finish()
        view = self.start(self.term.sid)
        view.observe("/memory\r", "Stored memories: 0")
        self.finish()

    def test_memory_validation_and_foreign_task_keep_session(self):
        view = self.start()
        view.observe("/remember\r", "Use /remember followed by")
        text = "password=synthetic_sample_only"
        page = view.observe("/remember " + text + "\r", "Sensitive text was not saved.")
        self.assertNotIn(text, page)
        view.observe("/memory next {}\r", "Invalid memory cursor.")
        view.observe("/tasks stop foreign\r", "does not belong to this session")
        view.observe("/tasks\r", "No background tasks.")
        view.observe("/memory\r", "Stored memories: 0")
        self.finish()
        for file in self.term.work.parent.rglob("*"):
            if file.is_file():
                self.assertNotIn(text.encode(), file.read_bytes())

    def test_invalid_legacy_item(self):
        self.recover("items/broken.json")

    def test_unavailable_memory_directory(self):
        self.recover("")

    def recover(self, relative):
        term = self.term
        broken = term.work / ".aster/memory" / relative
        broken.parent.mkdir(parents=True)
        broken.write_bytes(b'{"id":')
        view = Screen(term.master, 40, 135)
        view.pending = term.start()
        view.observe("", "mock/gpt")
        for count, text in enumerate(("/memory", "/mem list example"), 1):
            view.observe(text, text)
            reply = view.observe("\r", "Memory list failed.", text, "Add a follow-up")
            self.assertEqual(reply.count("Memory list failed."), count)
            self.assertNotIn("Stored memories:", reply)
            view.observe("/tasks", "/tasks")
            reply = view.observe("\r", "No background tasks.", "Add a follow-up")
            self.assertEqual(reply.count("No background tasks."), count)
            self.assertEqual(term.sessions(), {term.sid})
            self.assertEqual(broken.read_bytes(), b'{"id":')
        broken.unlink()
        view.observe("/mem list", "/mem list")
        view.observe("\r", "Stored memories: 0", "Add a follow-up")
        term.turn(b"/quit\r", LEAVE)
        self.assertEqual(term.proc.wait(timeout=12), 0)
        self.assertEqual(termios.tcgetattr(term.slave), term.attrs)
        self.assertEqual(term.sessions(), {term.sid})
        self.assertFalse(term.model.requests)


if __name__ == "__main__":
    unittest.main()
