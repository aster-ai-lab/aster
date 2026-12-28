"""ASTER_K_PAIR=.../bin python3 -B scripts/kact/test_k_tui_hints.py -v"""
import os
from pathlib import Path
import select
import struct
import subprocess
import sys
import time
import unittest

from k_bombadil_terminal import ACTIVE, CANCEL, READY, WELCOME, paired, profile
from k_tui_screen import Screen

if os.name == "posix":
    import fcntl
    import termios


NEWLINE = "Opt+Enter:newline" if sys.platform == "darwin" else "Alt+Enter:newline"


def click(column, row):
    return f"\x1b[<0;{column};{row}M\x1b[<0;{column};{row}m"


@unittest.skipUnless(os.name == "posix" and os.environ.get("ASTER_K_PAIR"), "requires ASTER_K_PAIR and PTY")
class HintTests(unittest.TestCase):
    def check_hints(self, stage, text, *required, keys=(), exact=False):
        with self.subTest(stage=stage):
            footer = text.split("\n")[-1]
            missing = [hint for hint in required if hint not in text]
            # Ctrl+Enter:send now must never satisfy the ordinary Enter:send assertion.
            labels = [item.strip() for item in footer.split("│")]
            missing += [hint for hint in keys if hint not in labels]
            unexpected = []
            if exact:
                self.assertEqual(labels, list(keys))
            elif "Enter:queue" in keys and "Enter:send" in labels:
                unexpected.append("Enter:send")
            if missing or unexpected:
                self.fail(f"missing={missing}, unexpected={unexpected}, footer={footer!r}")

    def exercise(self, rows, cols, scenario, expected, case="hints"):
        pair = Path(os.environ["ASTER_K_PAIR"]).resolve(strict=True)
        master, slave = os.openpty()
        self.addCleanup(os.close, master)
        self.addCleanup(os.close, slave)
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))
        saved = termios.tcgetattr(slave)
        with profile(pair, case, 2) as (server, env):
            with subprocess.Popen([pair / "aster", "--fullscreen", "--model", "local/fixture"],
                                  stdin=slave, stdout=slave, stderr=slave, start_new_session=True,
                                  cwd=server.work, env=env) as proc:
                try:
                    view = Screen(master, rows, cols)
                    home = view.observe("", "local/fixture")
                    self.assertTrue(paired(proc.pid, pair / "aster-acp"))
                    self.assertNotEqual(termios.tcgetattr(slave), saved)
                    scenario(view, server, home, cols)
                    os.write(master, CANCEL.encode())
                    # Drain terminal teardown before waiting. macOS may block
                    # restoring the PTY until the last bytes have been read.
                    output = bytearray()
                    deadline = time.monotonic() + 10
                    while time.monotonic() < deadline:
                        if select.select([master], [], [], .05)[0]:
                            output.extend(os.read(master, 65536))
                        elif proc.poll() is not None:
                            break
                    self.assertIn(b"\x1b[?1049l", output)
                    self.assertEqual(proc.wait(timeout=1), 0)
                    self.assertEqual(termios.tcgetattr(slave), saved)
                    self.assertEqual([r["users"] for r in server.requests], expected)
                    self.assertFalse(server.errors)
                finally:
                    if proc.poll() is None:
                        proc.kill()

    def check_composer(self, view, server, home, cols):
        narrow = cols == 48
        self.check_hints("home", home, "Type a message... (/goal · @file · /)")
        rows = [line.split() for line in home.splitlines() if line.strip()]
        first = rows.index(["New", "worktree", "ctrl+w"])
        self.assertEqual(rows[first:first + 4], [["New", "worktree", "ctrl+w"], ["Resume", "session", "ctrl+r"],
                                                ["Changelog"], ["Quit", "ctrl+q"]])
        draft = view.observe("IdleDraft", "IdleDraft")
        regular = ("Enter:send", NEWLINE)
        if not narrow:
            regular += ("Shift+Tab:mode", "Ctrl+p:commands", "Ctrl+x:shortcuts")
        self.check_hints("typing", draft, keys=regular, exact=True)
        cleared = view.observe(CANCEL, WELCOME)
        self.assertNotIn("IdleDraft", cleared)
        self.assertFalse(server.requests)
        active = view.observe("HoldProbe\r", "LiveChunk", ACTIVE)
        running = ("Shift+Tab:mode", "Ctrl+c:cancel") if narrow else (
            "Shift+Tab:mode", "Ctrl+p:commands", "Ctrl+c:cancel", "Ctrl+x:shortcuts")
        self.check_hints("streaming", active, keys=running, exact=True)
        followup = view.observe("LiveDraft", "LiveDraft")
        self.assertIsNone(server.released)
        actions = ("Enter:queue", "Ctrl+Enter:send now")
        if not narrow:
            actions += (NEWLINE, "Shift+Tab:mode", "Ctrl+x:shortcuts")
        self.check_hints("streaming draft", followup, keys=actions, exact=True)
        cleared = view.observe(CANCEL, ACTIVE)
        self.assertNotIn("LiveDraft", cleared)
        self.assertIsNone(server.released)
        # Wait for the auxiliary reply before teardown can close its HTTP connection.
        view.observe("", "TailDone", "Next question?")
        ready = view.observe("\x1b", "TailDone", READY)
        idle = ("Shift+Tab:mode", "Ctrl+p:commands")
        self.check_hints("complete", ready, keys=idle if narrow else idle + ("Ctrl+x:shortcuts",), exact=True)
        after = view.observe("AfterDraft", "AfterDraft")
        self.check_hints("follow-up", after, keys=regular, exact=narrow)
        self.assertNotIn("AfterDraft", view.observe(CANCEL, READY))

    def test_menu_navigation_and_worktree_refusal(self):
        def menu(view, server, home, cols):
            down = "\x1b[B"
            view.observe(down * 2 + "\r", "Resume session", "matches")
            view.observe("\x1b", WELCOME)
            view.observe("\x1b[A\x1b[A\r", "Release notes")
            view.observe("\x1b", WELCOME)
            for cancel in ("\x1b", "\x03", "\x04", "\x11"):
                view.observe("\x17", "Name (optional):")
                view.observe("\x1b[200~分支\r\none\x1b[201~", "分支one")
                closed = view.observe(cancel, WELCOME, "New worktree")
                self.assertNotIn("Name (optional):", closed)
            view.observe("\x17", "Name (optional):")
            label = "界" * 33 + "a"
            pasted = view.observe(f"\x1b[200~{label}extra\x1b[201~", label)
            self.assertNotIn(label + "e", pasted)
            view.observe("\x7fb", "界" * 33 + "b")
            view.observe("\x1b", WELCOME)
            row = next(i for i, line in enumerate(home.splitlines(), 1) if "ctrl+w" in line)
            view.observe(click(1 + home.splitlines()[row-1].index("New worktree"), row), "Name (optional):")
            view.observe("probe", "Name (optional): probe")
            view.observe("\r", "aster-acp cannot create worktree")
            view.observe("\x1b", WELCOME)
            self.assertFalse(server.requests)
        self.exercise(24, 108, menu, [])

    def test_footer_clicks_and_separator(self):
        def clicks(view, server, home, cols):
            draft = view.observe("StillHere", "Enter:send")
            footer = draft.splitlines()[-1]
            gap = footer.index("│") + 1
            newline = footer.index(NEWLINE) + len(NEWLINE)
            edited = view.observe(click(gap, 24) + click(newline, 24) + "second", "StillHere", "second")
            self.assertEqual(sum("StillHere" in line or "second" in line for line in edited.splitlines()), 2)
            self.assertFalse(server.requests)
            view.observe(CANCEL, WELCOME)
            draft = view.observe("HoldProbe", "Enter:send")
            edge = draft.splitlines()[-1].index("Enter:send") + len("Enter:send")
            live = view.observe(click(edge, 24), "LiveChunk", "Ctrl+c:cancel")
            stopped = view.observe(click(live.splitlines()[-1].index("Ctrl+c:cancel") + 1, 24), READY)
            self.assertNotIn("TailDone", stopped)
        self.exercise(24, 108, clicks, [["HoldProbe"]], "cancel-retry")

    def test_live_click_queues_or_interrupts(self):
        def send(view, server, home, cols):
            view.observe("HoldProbe\r", "LiveChunk", ACTIVE)
            draft = view.observe(message, message, "Ctrl+Enter:send now")
            column = draft.splitlines()[-1].index(label) + 1
            if queued:
                view.observe(click(column, 16), answer, "Other question?")
                done = view.observe("\x1b", answer, READY)
            else:
                done = view.observe(click(column, 16), answer, READY)
            self.assertEqual("TailDone" in done, queued)
            self.assertEqual("LiveChunkTailDone" in server.requests[1]["assistant"], queued)

        for label, message, answer, queued in (("Enter:queue", "draft", "SendNowOK", True),
                                                ("Ctrl+Enter:send now", "correct", "InterjectOK", False)):
            with self.subTest(label=label):
                self.exercise(16, 48, send, [["HoldProbe"], ["HoldProbe", message]],
                              "suggestion" if queued else "interject")

    def test_one_column_short(self):
        def narrow(view, server, home, cols):
            draft = view.observe("draft", "draft")
            self.check_hints("cut", draft, keys=("Enter:send",), exact=True)
            view.observe(CANCEL, WELCOME)
        self.exercise(16, 1 + len("Enter:send") + 5 + len(NEWLINE), narrow, [])

    def test_side_question_during_a_live_main_turn(self):
        def question(view, server, home, cols):
            view.observe("HoldProbe\r", "LiveChunk", ACTIVE)
            view.observe("/btw side probe", "/btw side probe")
            view.observe("\r", "Side question", "{}")
            self.assertIsNone(server.released)
            view.observe("\x1b", "LiveChunk")
            view.observe("", "TailDone", "Next question?")
            final = view.observe("\x1b", "TailDone", READY)
            self.assertNotIn("side probe", final)
            self.assertEqual(len(server.requests), 1)
            self.assertEqual(server.requests[0]["users"], ["HoldProbe"])
        self.exercise(24, 108, question, [["HoldProbe"]], "suggestion")

    def test_normal(self):
        self.exercise(24, 108, self.check_composer, [["HoldProbe"]], "suggestion")

    def test_narrow(self):
        self.exercise(16, 48, self.check_composer, [["HoldProbe"]], "suggestion")

    def test_help_scroll(self):
        def scroll(view, server, home, cols):
            self.assertIn("Ctrl+C exit", home)
            page = view.observe("\x10", "Commands", "/help", "Tab shortcuts")
            self.assertNotIn("/mcp", page)
            down, up = "\x1b[6~", "\x1b[5~"
            # Walk every line at 38 columns. Wrapping changes when the paired
            # server advertises additional actions.
            pages = [page]
            for _ in range(48):
                pages.append(view.observe(down, "Commands", "Tab shortcuts"))
                if "Review plan steps" in pages[-1]:
                    break
            self.assertIn("Review plan steps", pages[-1])
            self.assertNotIn("/help", pages[-1])
            visible = "\n".join(pages)
            for key in ("/doctor", "/model, /m", "/effort", "/plan", "/auto", "/yolo", "/minimal", "/history",
                        "/find", "/goal", "/tools", "/mcps, /mcp", "/usage, /cost", "/tasks", "/memory, /mem",
                        "/remember", "/flush", "/dream", "/dashboard", "/resume", "/rename, /title", "/btw",
                        "/recap, /summarize", "/compact ", "/delete", "/queue", "/multiline, /ml", "/compact-mode",
                        "/timestamps", "/timeline", "/toggle-mouse-reporting", "/scroll-debug", "/debug"):
                self.assertIn(key, visible)
            view.observe("\t", "Keyboard shortcuts", "Ctrl+p", "Tab commands")
            view.observe(down, "Shift+Tab", "Ctrl+r")
            bottom = view.observe(down * 5, "cancel turn or quit", "PgUp / PgDn")
            self.assertNotIn("Ctrl+p", bottom)
            view.observe(up * 6, "Ctrl+p", "Ctrl+Enter")
            view.observe("\x1b", "local/fixture", "Ctrl+C exit")
            self.assertFalse(server.requests)

        self.exercise(9, 38, scroll, [])


if __name__ == "__main__":
    unittest.main()
