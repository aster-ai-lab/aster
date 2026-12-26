"""Run against the native K terminal probe with stdin/stderr on a real PTY."""
import fcntl
import os
import select
import signal
import struct
import subprocess
import sys
import termios
import time
import unittest
from pathlib import Path


class TerminalTests(unittest.TestCase):
    def setUp(self):
        self.master, self.slave = os.openpty()
        self.addCleanup(os.close, self.master)
        self.addCleanup(os.close, self.slave)
        self.resize(44, 112)
        self.original = termios.tcgetattr(self.slave)
        self.data = bytearray()

    def resize(self, rows, cols):
        fcntl.ioctl(self.slave, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))

    def read_until(self, text):
        deadline = time.monotonic() + 5
        while text not in self.data:
            timeout = deadline - time.monotonic()
            if timeout <= 0 or not select.select([self.master], [], [], timeout)[0]:
                self.fail(f"Missing {text!r} in {self.data!r}")
            chunk = os.read(self.master, 4096)
            self.assertTrue(chunk)
            self.data.extend(chunk)

    def start(self, mode):
        self.child = subprocess.Popen(
            [PROBE, mode], stdin=self.slave, stdout=subprocess.PIPE, stderr=self.slave,
        )
        self.addCleanup(self.child.communicate, timeout=5)
        self.addCleanup(self.child.kill)
        if mode == "minimal":
            self.read_until(b"\x1b[6n")
            os.write(self.master, b"\x1b[1;1R")
        self.read_until(b"ready 112x44")
        self.assertFalse(termios.tcgetattr(self.slave)[3] & (termios.ICANON | termios.ECHO))
        self.assertIn(b"\x1b[?2004h", self.data)
        self.assertIn(b"\x1b[?1004h", self.data)
        self.assertEqual(mode == "full", b"\x1b[?1049h" in self.data)
        self.assertEqual(mode == "full", self.data.rfind(b"\x1b[?1006h") > self.data.rfind(b"\x1b[?1006l"))

    def finish(self, code=0):
        # POSIX TCSAFLUSH waits until the terminal consumes the reset sequence.
        self.read_until(b"\x1b[?25h")
        self.assertIn(b"\x1b[?2004l", self.data)
        self.assertIn(b"\x1b[?1004l", self.data)
        if b"\x1b[?1049h" in self.data:
            self.read_until(b"\x1b[?1049l")
            self.assertIn(b"\x1b[?1006l", self.data)
        else:
            self.assertNotIn(b"\x1b[?1049l", self.data)
        output, _ = self.child.communicate(timeout=5)
        self.assertEqual(self.child.returncode, code)
        self.assertEqual(output, b"restored\n" if code == 0 else b"")
        self.assertEqual(termios.tcgetattr(self.slave), self.original)

    def test_fullscreen_paste_resize_and_interrupt(self):
        self.start("full")
        pasted = "\x1b[200~汉字 🧑🏽‍💻\nline two\x1b[201~".encode("utf-8")
        os.write(self.master, pasted)
        self.read_until("汉字 🧑🏽‍💻".encode("utf-8"))
        # KTUI skips the unchanged space between the two words.
        self.read_until(b"\x1b[2;1Hline\x1b[2;6Htwo")
        self.resize(20, 60)
        self.child.send_signal(signal.SIGWINCH)
        self.read_until(b"size 60x20")
        os.write(self.master, b"\x03")
        self.finish()

    def test_minimal_without_mouse_or_alternate_screen(self):
        self.start("minimal")
        os.write(self.master, b"\x03")
        self.finish()

    def test_sigterm_does_not_send_reset_to_stdout(self):
        self.start("full")
        self.child.terminate()
        self.finish(-signal.SIGTERM)

    def test_non_terminal_is_rejected(self):
        for source, sink in [(self.slave, subprocess.PIPE), (subprocess.PIPE, self.slave)]:
            result = subprocess.run(
                [PROBE, "full"], stdin=source, stdout=subprocess.PIPE, stderr=sink, timeout=5,
            )
            self.assertEqual(result.returncode, 2)
            self.assertFalse(result.stdout or result.stderr)
            self.assertEqual(termios.tcgetattr(self.slave), self.original)


if __name__ == "__main__":
    PROBE = Path(sys.argv.pop(1)).resolve(strict=True)
    unittest.main()
