"""Real paired K terminal checks for presentation and input controls."""
from contextlib import ExitStack
import os
from pathlib import Path
import re
import tempfile
import unittest

if os.name == "posix":
    import termios
    from k_bombadil_slash import LEAVE, Terminal
    from k_tui_screen import Screen
    from replay import CHUNKS


@unittest.skipUnless(os.name == "posix" and os.environ.get("ASTER_K_PAIR"), "requires ASTER_K_PAIR and PTY")
class Display(unittest.TestCase):
    def setUp(self):
        stack = self.enterContext(ExitStack())
        home = Path(stack.enter_context(tempfile.TemporaryDirectory())).resolve() / "home"
        self.term = Terminal(stack, Path(os.environ["ASTER_K_PAIR"]).resolve(strict=True), home)
        self.view = Screen(self.term.master, 40, 135)
        self.view.pending = self.term.start()
        self.view.observe("", "Type a message")

    def command(self, name, *markers):
        self.view.observe("/" + name, "/" + name)
        return self.view.observe("\r", *markers)

    def finish(self, *prompts):
        term = self.term
        term.turn(b"/exit\r", LEAVE)
        self.assertEqual(term.proc.wait(timeout=10), 0)
        self.assertEqual(termios.tcgetattr(term.slave), term.attrs)
        self.assertEqual(term.sessions(), {term.sid})
        self.assertEqual([call["messages"][-1]["content"] for call in term.model.requests if call.get("stream")],
                         list(prompts))
        if not prompts:
            self.assertFalse(term.model.requests)

    def test_guides_and_context_do_not_submit(self):
        self.command("guides editing", "How-to guides", "/docs editing", "Ctrl+y")
        self.view.observe("\x1b", "Type a message")
        self.command("howto unknown", "No matching guide.")
        self.view.observe("\x1b", "Type a message")
        self.command("context", "Context window", "No measured prompt usage yet.")
        self.view.observe("\x1b", "Type a message")
        self.term.model.stream_usage = dict(prompt_tokens=237, completion_tokens=3, total_tokens=240)
        prompt = "real context reading"
        self.view.observe(prompt, prompt)
        self.view.observe("\r", CHUNKS[0], "Add a follow-up")
        context = self.command("context", "Context window", "Latest prompt", "free tokens")
        self.assertRegex(context, r"Latest prompt\s+237 / \d+ tokens")
        self.assertRegex(context, r"Turns\s+1\b")
        self.view.observe("\x1b", prompt, "Add a follow-up")
        self.command("welcome", "Type a message")
        self.view.observe("\x1b", prompt, CHUNKS[0])
        self.finish(prompt)

    def test_plan_replayed_from_isolated_session(self):
        term = self.term
        prompt = "checkpoint before restart"
        self.view.observe(prompt, prompt)
        self.view.observe("\r", CHUNKS[0], "Add a follow-up")
        term.turn(b"/exit\r", LEAVE)
        self.assertEqual(term.proc.wait(timeout=12), 0)
        term.close()
        record, = (term.work / ".aster/sessions").glob(f"*/{term.sid}/session.json")
        checklist = record.with_name("checklist.k.json")
        original = (b'{"plan":[{"id":"verify","step":"First check","status":"failed"},'
                    b'{"id":"repair","step":"Retry","status":"in_progress"}]}')
        checklist.write_bytes(original)
        self.view = Screen(term.master, 40, 135)
        self.view.pending = term.start(term.sid)
        self.view.observe("", prompt, CHUNKS[0], "Add a follow-up")
        self.command("plan-view", "Current plan", "[failed] First check", "[in_progress] Retry")
        self.view.observe("\x1b", prompt, CHUNKS[0])
        self.finish(prompt)
        self.assertEqual(checklist.read_bytes(), original)

    def test_search_draft_and_jump_preserve_turns(self):
        prompts = [f"question-{n:02d}" for n in range(9)]
        for prompt in prompts:
            self.view.observe(prompt, prompt)
            last = self.view.observe("\r", prompt, "Add a follow-up")
        self.assertNotIn(prompts[0], last)
        self.view.observe("\x12", "Prompt history", prompts[0], prompts[-1])
        self.view.observe("question-00", "1 matches", prompts[0])
        restored = self.view.observe("\r", "Enter:send", prompts[0])
        self.assertNotIn("Prompt history", restored)
        self.view.observe("\x03", "Add a follow-up")
        self.command("find question-00", "search: question-00", "1/1", prompts[0])
        first = self.view.observe("\r", prompts[0], "1/1")
        self.assertNotIn(prompts[-1], first)
        self.view.observe("i", "Add a follow-up", prompts[0])
        self.command("jump", "Jump to turn", prompts[0], prompts[-1])
        self.view.observe("\r", prompts[-1], "Selected message")
        self.command("find", "search:")
        self.view.observe("\x1b[200~你好\x1b[201~", "9/9", CHUNKS[0])
        self.view.observe("\x1b[B", "1/9", prompts[0])
        self.view.observe("\x1b[A", "9/9", prompts[-1])
        self.view.observe("\x15", "search:", prompts[-1])
        self.view.observe("absent", "no matches")
        self.view.observe("[", "bad pattern")
        self.view.observe("\x1b", prompts[-1], "Add a follow-up")
        self.command("history", "Messages:", "Tokens:", "Session:  " + self.term.sid[:8])
        self.finish(*prompts)

    def test_settings_change_session_and_theme_changes_terminal_colors(self):
        self.command("prefs", "Session settings", "Multiline         Off")
        self.view.observe("\x1b[B", "› Multiline")
        self.view.observe("\r", "Multiline         On")
        self.view.observe("\x1b", "Shift+Enter: send")
        self.command("ml", "Multiline off")
        self.command("theme", "Color theme", "› Dark")
        self.view.observe("\x1b[B", "› Light")
        self.view.observe("\x1b", "Type a message")
        self.command("settings", "Color theme       Dark")
        self.view.observe("\x1b", "Type a message")
        self.command("announcements show", "Announcements shown")
        self.command("home", "What's new in K", "/release-notes")
        self.command("announcements hide", "Announcements hidden")
        self.assertNotIn("What's new in K", self.command("home", "Type a message"))
        self.command("t no-such-theme", "Unknown theme.")
        self.view.observe("/theme light", "/theme light")
        light = self.term.turn(b"\r", b"48;2;249;249;245", b"Theme Light", b"\x1b[?2026l")
        self.assertIn(b"38;2;16;22;30", light)
        self.term.turn(b"/t dark\r", b"48;2;17;17;18", b"Theme Dark", b"\x1b[?2026l")
        self.finish()

    def test_vim_scrollback_and_yank(self):
        text = "save this question"
        self.view.observe(text, text)
        self.view.observe("\r", CHUNKS[0], "Add a follow-up")
        self.command("vim-mode", "Vim mode on")
        self.view.observe("h", "y yank selected block")
        self.view.observe("y", "Yanked")
        self.view.observe("i", "Vim insert")
        pasted = self.view.observe("\x19", "Enter:send", CHUNKS[0])
        self.assertGreaterEqual(pasted.count(CHUNKS[0]), 2)
        self.view.observe("\x03", "Add a follow-up")
        self.command("vim-mode", "Vim mode off")
        self.finish(text)

    def test_file_export_and_reply_copy(self):
        folder = self.term.work
        self.command("copy", "No matching assistant response")
        self.command("export", "No conversation to export")
        self.command("tasks", "No background tasks.", "Add a follow-up")
        self.command("mcps", "No MCP servers connected.", "Add a follow-up")
        self.command("copy 2 第一条.txt", "Saved to file")
        first = folder / "第一条.txt"
        self.assertEqual(first.read_text().strip(), "No background tasks.")
        self.command("copy 第一条.txt", "Output path already exists")
        self.assertEqual(first.read_text().strip(), "No background tasks.")
        self.command("export saved chat.md", "Conversation exported to saved chat.md")
        doc = folder / "saved chat.md"
        self.assertEqual(doc.stat().st_mode & 0o777, 0o600)
        self.assertEqual(doc.read_bytes(), b"## User\n\n/tasks\n\n## Assistant\n\nNo background tasks.\n\n"
                         b"## User\n\n/mcps\n\n## Assistant\n\nNo MCP servers connected.")
        link = folder / "alias.txt"
        link.symlink_to(doc)
        self.command("copy alias.txt", "Output path already exists")
        self.assertTrue(link.is_symlink())
        self.command("transcript", "Conversation transcript", "/tasks", "No MCP servers connected.")
        self.view.observe("\x1b", "Add a follow-up")
        self.finish()

    def test_editor_review_rejection_and_clean_tty(self):
        term = self.term
        self.command("edit-prompt", "draft-from-editor", "Review before sending")
        self.assertFalse(term.model.requests)
        self.view.observe("\x03", "Type a message")
        editor = Path(term.env["EDITOR"])
        editor.write_text('#!/bin/sh\nprintf "\\033[2Jbad" > "$1"\n')
        self.command("edit-prompt", "Invalid draft from editor")
        editor.write_text('#!/bin/sh\nprintf "partial" > "$1"\nexit 1\n')
        self.command("edit-prompt", "Editor or pager exited with an error")
        self.assertFalse(list(Path(term.env["TMPDIR"]).glob("aster-tui-*")))
        self.finish()

    def test_pager_receives_transcript_and_restores_terminal(self):
        term = self.term
        text = "pager test"
        self.view.observe(text, text)
        self.view.observe("\r", CHUNKS[0], "Add a follow-up")
        term.turn(b"/exit\r", LEAVE)
        self.assertEqual(term.proc.wait(timeout=12), 0)
        term.close()
        viewer = term.work / "read only pager"
        viewer.write_text('#!/bin/sh\ncat "$1" > "$HOME/viewed"\nprintf "%s" "$1" > "$HOME/filename"\n')
        viewer.chmod(0o700)
        term.env["PAGER"] = str(viewer)
        self.view = Screen(term.master, 40, 135)
        self.view.pending = term.start(term.sid)
        self.view.observe("", text, CHUNKS[0], "Add a follow-up")
        self.command("log", "Transcript closed")
        viewed = (term.work.parent / "viewed").read_text()
        self.assertIn(text, viewed)
        self.assertIn(CHUNKS[0], viewed)
        self.assertFalse(Path((term.work.parent / "filename").read_text()).exists())
        self.finish(text)

    def test_layout_changes_preserve_turn(self):
        text = "time-stamped message"
        self.view.observe(text, text)
        first = self.view.observe("\r", CHUNKS[0], "Add a follow-up")
        stamp = r"\b\d{1,2}:\d{2} [AP]M\b"
        self.assertGreaterEqual(len(re.findall(stamp, first)), 2)
        hidden = self.command("timestamps", "Timestamps off", text, CHUNKS[0])
        self.assertNotRegex(hidden, stamp)
        restored = self.command("timestamps", "Timestamps on", text)
        self.assertGreaterEqual(len(re.findall(stamp, restored)), 2)

        def gap(screen):
            return screen[:screen.index(CHUNKS[0])].count("\n") - screen[:screen.index(text)].count("\n")

        compact = self.command("compact-mode", "Compact mode on", text, CHUNKS[0])
        self.assertLess(gap(compact), gap(first))
        self.assertEqual(gap(self.command("compact-mode", "Compact mode off", text, CHUNKS[0])), gap(first))
        sidebar = self.command("timeline", "Timeline on", "1. " + text)
        self.assertEqual(sidebar.count(text), 2)
        self.assertEqual(self.command("timeline", "Timeline off", text).count(text), 1)
        self.finish(text)

    def test_multiline_enter_and_shift_enter(self):
        self.command("ml", "Multiline on")
        self.view.observe("one", "one", "Shift+Enter:send", "Enter:newline")
        self.view.observe("\r", "Shift+Enter:send")
        self.view.observe("\x1b[200~二\nthree\x1b[201~", "three")
        self.assertFalse(self.term.model.requests)
        self.view.observe("\x1b[13;2u", CHUNKS[0], "Add a follow-up")
        self.command("multiline", "Multiline off")
        self.view.observe("four", "four", "Enter:send")
        self.view.observe("\r", "four", "Add a follow-up")
        self.finish("one\n二\nthree", "four")

    def test_debug_controls_and_bad_arguments(self):
        self.command("debug fps", "FPS ", "Debug overlay on")
        display = self.view.observe("", "FPS 1")
        self.assertRegex(display, r"FPS [1-9]\d*")
        self.command("debug log", "Events", "Debug overlay on")
        self.view.observe("\x1b[200~secret-example\x1b[201~", "Events paste", "secret-example")
        screen = self.view.observe("\x03", "Events paste key")
        self.assertNotIn("secret-example", screen)
        self.command("scroll-debug", "Scroll 0  blocks 0  135x40")
        self.assertNotIn("Scroll 0", self.command("debug scroll", "Debug overlay off"))
        for invalid in ("debug none", "timestamps off", "timeline x", "compact-mode -v", "ml 123"):
            self.command(invalid, "Unsupported command in this TUI. Nothing was sent.")
        self.finish()


if __name__ == "__main__":
    unittest.main()
