"""Exercise workspace-scoped K session switching using real paired ACP processes."""
from contextlib import ExitStack
import json
import os
from pathlib import Path
import tempfile
import unittest

if os.name == "posix":
    import termios
    from k_bombadil_slash import ENTER, LEAVE, FRAME, Terminal
    from k_tui_screen import Screen
    from live_cli import verify_child
    from replay import CHUNKS


@unittest.skipUnless(os.name == "posix" and os.environ.get("ASTER_K_PAIR"), "requires ASTER_K_PAIR and PTY")
class Sessions(unittest.TestCase):
    def setUp(self):
        stack = self.enterContext(ExitStack())
        self.home = Path(stack.enter_context(tempfile.TemporaryDirectory())).resolve() / "home"
        self.term = Terminal(stack, Path(os.environ["ASTER_K_PAIR"]).resolve(strict=True), self.home)
        self.opened(self.term.start(), "Type a message")

    def opened(self, data, *markers):
        self.view = Screen(self.term.master, 40, 135)
        self.view.pending = data
        self.assertTrue(verify_child(self.term.proc.pid, self.term.pair / "aster-acp"))
        return self.view.observe("", "mock/gpt", *markers)

    def command(self, text, *markers):
        self.view.observe(text, text)
        return self.view.observe("\r", *markers)

    def switch(self, text, *markers):
        if text:
            self.view.observe(text, text)
        data = self.term.turn(b"\r", LEAVE, ENTER, b"mock/gpt", FRAME)
        self.assertLess(data.index(LEAVE), data.index(ENTER))
        return self.opened(data, *markers)

    def summary(self, sid):
        return next((self.home / ".aster/sessions").glob(f"*/{sid}/summary.json"))

    def close(self, *prompts):
        term = self.term
        term.turn(b"/exit\r", LEAVE)
        self.assertEqual(term.proc.wait(timeout=12), 0)
        self.assertEqual(termios.tcgetattr(term.slave), term.attrs)
        self.assertEqual([call["messages"][-1]["content"] for call in term.model.requests if call.get("stream")],
                         list(prompts))
        if not prompts:
            self.assertFalse(term.model.requests)

    def test_same_title_and_filtered_resume_replay_only_the_selected_session(self):
        prompt = "save this transcript"
        original = self.term.sid
        self.command(prompt, CHUNKS[0], "Add a follow-up")
        self.command("/rename 构建报告", "Session renamed")
        record = json.loads(self.summary(original).read_bytes())
        self.assertTrue(record["title_is_manual"])
        self.assertEqual(record["generated_title"], "构建报告")
        self.switch("/new", "Type a message")
        other, = self.term.sessions() - {original}
        self.command("/title 构建报告", "Session renamed")
        page = self.command("/sessions", "Agent Dashboard", "2 matches", original, other)
        self.assertEqual(page.count("构建报告"), 2)
        self.view.observe("\x1b", "Type a message")
        self.command("/session-info", other, "Session Info")
        self.view.observe("\x1b", "Type a message")
        self.command("/resume", "Resume session", original, "1 matches")
        self.view.observe("unmatched", "No matching sessions.")
        self.view.observe("\x15", original, "1 matches")
        self.view.observe("报告", "› 报告", original)
        self.switch("", prompt, CHUNKS[0])
        self.command("/rename --auto", "Session renamed")
        record = json.loads(self.summary(original).read_bytes())
        self.assertFalse(record["title_is_manual"])
        self.assertEqual(record["generated_title"], prompt)
        self.assertEqual(self.term.sessions(), {original, other})
        self.close(prompt)

    def test_pending_directory_and_invalid_paths_leave_original_untouched(self):
        original = self.term.sid
        folder = self.term.work / "项目 一"
        folder.mkdir()
        (folder / "file").write_text("fixed", "utf-8")
        self.command("/cd 项目 一", "Directory set for /new")
        self.command("/cd file", "Cannot open that directory")
        self.command("/cd missing", "Cannot open that directory")
        self.command("/session-info", original, "Session Info")
        self.view.observe("\x1b", "Type a message")
        self.switch("/new", "Type a message")
        other, = self.term.sessions() - {original}
        self.assertEqual(json.loads(self.summary(original).read_bytes())["info"]["cwd"], str(self.term.work))
        self.assertEqual(json.loads(self.summary(other).read_bytes())["info"]["cwd"], str(folder))
        page = self.command("/dashboard", other, "1 matches")
        self.assertNotIn(original, page)
        self.view.observe("\x1b", "Type a message")
        self.close()

    def test_stale_summary_falls_back_to_current_session(self):
        original = self.term.sid
        stale = "01234567-89ab-4cde-a123-456789abcdef"
        previous = self.summary(original)
        record = json.loads(previous.read_bytes())
        record["info"]["id"] = stale
        dest = previous.parent.parent / stale / "summary.json"
        dest.parent.mkdir()
        dest.write_text(json.dumps(record), "utf-8")
        self.switch("/resume " + stale, "Returned to your previous session.")
        self.command("/session-info", "Session Info", original)
        self.view.observe("\x1b", "Type a message")
        self.assertEqual(json.loads(dest.read_bytes()), record)
        self.close()


if __name__ == "__main__":
    unittest.main()
