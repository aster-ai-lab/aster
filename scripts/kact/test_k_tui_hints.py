"""ASTER_K_PAIR=.../bin python3 -B scripts/kact/test_k_tui_hints.py -v"""
import os
from pathlib import Path
import select
import struct
import subprocess
import time
import unittest

from k_bombadil_terminal import ACTIVE, CANCEL, READY, WELCOME, paired, profile
from k_tui_screen import Screen

if os.name == "posix":
    import fcntl
    import termios


UNSUPPORTED = ("/compact-mode", "Shift+Tab:mode", "ctrl+w", "New worktree",
               "ctrl+r", "Resume session", "@file", "Changelog")


@unittest.skipUnless(os.name == "posix" and os.environ.get("ASTER_K_PAIR"), "requires ASTER_K_PAIR and PTY")
class HintTests(unittest.TestCase):
    def check_hints(self, stage, text, *required, keys=(), exact=False):
        with self.subTest(stage=stage):
            footer = text.split("\n")[-1]
            missing = [hint for hint in required if hint not in text]
            # Ctrl+Enter:send now must never satisfy the ordinary Enter:send assertion.
            labels = [item.strip() for item in footer.split("│")]
            missing += [hint for hint in keys if hint not in labels]
            unexpected = [hint for hint in UNSUPPORTED if hint not in keys and hint.lower() in text.lower()]
            if exact:
                self.assertEqual(labels, list(keys))
            elif "Enter:queue" in keys and "Enter:send" in labels:
                unexpected.append("Enter:send")
            if missing or unexpected:
                self.fail(f"missing={missing}, unexpected={unexpected}, footer={footer!r}")

    def exercise(self, rows, cols, scenario, expected):
        pair = Path(os.environ["ASTER_K_PAIR"]).resolve(strict=True)
        master, slave = os.openpty()
        self.addCleanup(os.close, master)
        self.addCleanup(os.close, slave)
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))
        saved = termios.tcgetattr(slave)
        with profile(pair, "hints", 2) as (server, env):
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
        menu = ("/new", "/session-info", "/minimal", "ctrl+q")
        self.check_hints("home", home, "Type a message... (/help · /session-info)")
        with self.subTest(stage="menu"):
            items = [line.split()[-1] for line in home.splitlines() if line.strip()]
            self.assertEqual([key for key in items if key in menu], list(menu))
        draft = view.observe("IdleDraft", "IdleDraft")
        regular = ("Enter:send", "Ctrl+c:clear")
        if not narrow:
            regular += ("Ctrl+p:commands", "Ctrl+x:shortcuts")
        tip = () if narrow else ("Tight on space? Try /minimal",)
        self.check_hints("typing", draft, *tip, keys=regular, exact=narrow)
        cleared = view.observe(CANCEL, WELCOME)
        self.assertNotIn("IdleDraft", cleared)
        self.assertFalse(server.requests)
        active = view.observe("HoldProbe\r", "LiveChunk", ACTIVE)
        idle = ("Shift+Tab:mode", "Ctrl+p:commands")
        if not narrow:
            idle += ("Ctrl+x:shortcuts",)
        self.check_hints("streaming", active, keys=idle, exact=True)
        followup = view.observe("LiveDraft", "LiveDraft")
        self.assertIsNone(server.released)
        actions = ("Enter:queue", "Ctrl+Enter:send now")
        if not narrow:
            actions += ("Ctrl+c:clear",)
        self.check_hints("streaming draft", followup, keys=actions, exact=narrow)
        cleared = view.observe(CANCEL, ACTIVE)
        self.assertNotIn("LiveDraft", cleared)
        self.assertIsNone(server.released)
        ready = view.observe("", "TailDone", READY)
        self.check_hints("complete", ready, keys=idle, exact=True)
        after = view.observe("AfterDraft", "AfterDraft")
        self.check_hints("follow-up", after, keys=regular, exact=narrow)
        self.assertNotIn("AfterDraft", view.observe(CANCEL, READY))

    def test_side_question_during_a_live_main_turn(self):
        def question(view, server, home, cols):
            view.observe("HoldProbe\r", "LiveChunk", ACTIVE)
            view.observe("/btw side probe", "/btw side probe")
            view.observe("\r", "Side question", "{}")
            self.assertIsNone(server.released)
            view.observe("\x1b", "LiveChunk")
            final = view.observe("", "TailDone", READY)
            self.assertNotIn("side probe", final)
            self.assertEqual(len(server.requests), 1)
            self.assertEqual(server.requests[0]["users"], ["HoldProbe"])
        self.exercise(24, 108, question, [["HoldProbe"]])

    def test_normal(self):
        self.exercise(24, 108, self.check_composer, [["HoldProbe"]])

    def test_narrow(self):
        self.exercise(16, 48, self.check_composer, [["HoldProbe"]])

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
