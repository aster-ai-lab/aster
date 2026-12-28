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

    def test_resume_renamed_session_by_first_prompt_and_jump_without_sending(self):
        first, second = "review the release checklist", "inspect the package"
        original = self.term.sid
        self.command(first, CHUNKS[0], "Add a follow-up")
        self.command("/rename 发布记录", "Session renamed")
        self.switch("/new", "Type a message")
        self.command("/resume", "Resume session", original)
        self.view.observe("release checklist", "search: release checklist", original, "1 matches")
        self.switch("", first, CHUNKS[0])
        self.command(second, second, "Add a follow-up")
        self.command("/jump", "Jump to which turn?", "› " + second, first)
        self.view.observe("j", "› " + first)
        self.view.observe("k", "› " + second)
        self.view.observe("\r", "Selected message")
        self.command("/session-info", original, "Turn: 2", "Context:")
        self.view.observe("\x1b", "Add a follow-up")
        self.close(first, second)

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

    def test_delete_needs_a_key_and_preserves_other_session(self):
        older = self.term.sid
        self.switch("/new", "Type a message")
        target, = self.term.sessions() - {older}
        self.command("/delete", "y confirm", target)
        self.view.observe("\x1b[200~y\n\x1b[201~\x1b", "Operation cancelled")
        self.assertEqual(self.term.sessions(), {older, target})
        self.command("/delete", "y confirm", target)
        data = self.term.turn(b"y", LEAVE, ENTER, FRAME, b"mock/gpt")
        self.opened(data, "Type a message")
        remaining = self.term.sessions()
        self.assertIn(older, remaining)
        self.assertNotIn(target, remaining)
        self.assertEqual(len(remaining), 2)
        self.assertFalse(list((self.term.work / ".aster/sessions").glob(f"*/{target}")))
        self.assertTrue(self.summary(older).is_file())
        self.close()

    def test_compaction_modes_and_restore(self):
        sid = self.term.sid
        prompt = "preserve snapshot content"
        self.command("/compact", "Nothing to compact yet.")
        self.view.observe("\x1b", "Type a message")
        self.command(prompt, CHUNKS[0], "Add a follow-up")
        self.command("/compact --snapshot", "Context compacted using a local snapshot.")
        self.view.observe("\x1b", "Add a follow-up")
        self.command("/compact focus on the agent", "Context compacted using the selected model.")
        self.view.observe("\x1b", "Add a follow-up")
        logs = self.term.work.glob(f".aster/sessions/*/{sid}/*.jsonl")
        records = [json.loads(line) for file in logs for line in file.read_text().splitlines()]
        summaries = [r["payload"] for r in records if r.get("type") == "compaction.done"]
        self.assertEqual([r["mode"] for r in summaries], ["deterministic_snapshot", "llm"])
        self.assertIn(prompt, summaries[0]["summary"])
        self.assertIn(CHUNKS[0], summaries[1]["summary"])
        streams = [c["messages"][-1]["content"] for c in self.term.model.requests if c.get("stream")]
        self.assertEqual(len(streams), 2)
        self.assertIn("focus on the agent", streams[-1])
        self.assertIn(prompt, streams[-1])
        self.switch("/new", "Type a message")
        self.switch("/resume " + sid, "Compacted context", CHUNKS[0])
        self.close(*streams)

    def fact_log(self, sid):
        file, = (self.term.work / ".aster/sessions").glob(f"*/{sid}/{sid}.jsonl")
        return file

    def test_fork_preserves_source_and_continues_in_child(self):
        source = self.term.sid
        prompt = "independent child history"
        self.command(prompt, CHUNKS[0], "Add a follow-up")
        path = self.fact_log(source)
        before = path.read_bytes()
        page = self.switch("/fork --no-worktree check this branch", prompt, CHUNKS[0], "check this branch")
        self.assertNotIn("/fork", page)
        child, = self.term.sessions() - {source}
        self.assertEqual(path.read_bytes(), before)
        self.assertIn(prompt.encode(), self.fact_log(child).read_bytes())
        self.view.observe("\r", "check this branch", "Add a follow-up")
        self.command("/session-info", "Session Info", child)
        self.view.observe("\x1b", "Add a follow-up")
        self.assertEqual(path.read_bytes(), before)
        self.assertIn(b"check this branch", self.fact_log(child).read_bytes())
        original = self.switch("/resume " + source, prompt, CHUNKS[0])
        self.assertNotIn("check this branch", original)
        self.close(prompt, "check this branch")

    def test_rewind_select_and_cancel_without_editing_source(self):
        source = self.term.sid
        self.command("/undo", "No previous completed turn.")
        self.view.observe("\x1b", "Type a message")
        questions = [f"rewind point {n}" for n in range(1, 4)]
        for prompt in questions:
            self.command(prompt, prompt, "Add a follow-up")
        path = self.fact_log(source)
        before = path.read_bytes()
        self.command("/rewind", "Rewind conversation", "Keep through turn 2 of 3", questions[1])
        self.view.observe("\x1b[A", "Keep through turn 1 of 3", questions[0])
        self.view.observe("\x1b[B", "Keep through turn 2 of 3", questions[1])
        self.view.observe("\x1b", "Rewind cancelled")
        self.assertEqual(self.term.sessions(), {source})
        self.command("/undo", "Keep through turn 2 of 3", "Enter branch")
        self.view.observe("\x1b[A", "Keep through turn 1 of 3")
        page = self.switch("", questions[0], CHUNKS[0])
        child, = self.term.sessions() - {source}
        facts = self.fact_log(child).read_bytes()
        self.assertIn(questions[0].encode(), facts)
        for removed in questions[1:]:
            self.assertNotIn(removed, page)
            self.assertNotIn(removed.encode(), facts)
        self.assertEqual(path.read_bytes(), before)
        self.close(*questions)

    def test_recover_starts_with_editable_unsent_review(self):
        source = self.term.sid
        prompt = "remember this draft"
        self.command(prompt, "Add a follow-up")
        before = self.fact_log(source).read_bytes()
        self.switch("/recover", "Review session " + source, "Last request: " + prompt, "Last reply: " + CHUNKS[0])
        child, = self.term.sessions() - {source}
        self.view.observe("!", "Last reply:", "!")
        self.view.observe("\x03", "Type a message")
        self.command("/session-info", "Session Info", child)
        self.view.observe("\x1b", "Type a message")
        self.assertEqual(self.fact_log(source).read_bytes(), before)
        self.close(prompt)

    def test_fork_more_than_one_page(self):
        source = self.term.sid
        prompts = [f"page over turn {n:02}" for n in range(12)]
        for prompt in prompts:
            self.command(prompt, prompt, "Add a follow-up")
        self.switch("/fork", prompts[-1], CHUNKS[0])
        child, = self.term.sessions() - {source}
        original = self.fact_log(source).read_bytes()
        fork = self.fact_log(child).read_bytes()
        for prompt in prompts:
            self.assertIn(prompt.encode(), original)
            self.assertIn(prompt.encode(), fork)
        self.close(*prompts)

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
