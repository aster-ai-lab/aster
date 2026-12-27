"""Drive a real paired client and ACP server with loopback model requests."""
from contextlib import ExitStack
import json
import os
from pathlib import Path
import subprocess
import unittest

from k_bombadil_terminal import profile

if os.name == "posix":
    import fcntl
    import select
    import struct
    import time
    import termios
    from k_tui_screen import Screen


@unittest.skipUnless(os.environ.get("ASTER_K_PAIR"), "requires the K pair")
class Permissions(unittest.TestCase):
    def setUp(self):
        self.pair = Path(os.environ["ASTER_K_PAIR"]).resolve(strict=True)
        self.cli = self.pair / ("aster.exe" if os.name == "nt" else "aster")

    def headless(self, mode, prompt, answer, reported=None, policy=None, options=()):
        with profile(self.pair, "mode", 1) as (server, env):
            if policy:
                requirement = Path(env["ASTER_HOME"]) / "requirements.toml"
                requirement.parent.mkdir(exist_ok=True)
                requirement.write_text(policy, encoding="utf-8")
            result = subprocess.run([self.cli, "--permission-mode", mode, *options, "-p", prompt, "--output-format",
                                     "streaming-messages-json"], env=env, cwd=server.work, capture_output=True,
                                    stdin=subprocess.DEVNULL, timeout=45)
            self.assertEqual((result.returncode, server.errors), (0, []), result.stderr[:200])
            events = [json.loads(line) for line in result.stdout.splitlines()]
            self.assertEqual([e["permissionMode"] for e in events if e.get("subtype") == "init"], [reported or mode])
            self.assertEqual(events[-1]["result"], answer)
            self.assertEqual([item["role"] for item in server.requests],
                             ["user", "user" if prompt == "BlockedProbe" else "tool"])
            self.assertEqual((server.work / "report.txt").exists(), answer == "WriteOK")

    def test_excluded_write_stays_unavailable_even_for_auto_approval(self):
        for options in (("--tools", "read,search"), ("--disallowed-tools", "write")):
            with self.subTest(options=options):
                self.headless("bypassPermissions", "BlockedProbe", "BlockedOK", options=options)

    def test_mode_and_files_agree(self):
        for mode in ("default", "acceptEdits", "dontAsk", "auto", "bypassPermissions"):
            with self.subTest(mode=mode):
                write = mode in ("acceptEdits", "auto", "bypassPermissions")
                self.headless(mode, "PermitProbe" if write else "DenyProbe", "WriteOK" if write else "DeniedOK")

    def test_dont_ask_keeps_local_read_access(self):
        self.headless("dontAsk", "ReadProbe", "SignalReady42")

    def test_managed_restrictions_take_precedence(self):
        self.headless("acceptEdits", "DenyProbe", "DeniedOK", "default", "[auto_mode]\nenabled = false\n")
        self.headless("bypassPermissions", "DenyProbe", "DeniedOK", "default",
                      "[ui]\ndisable_bypass_permissions_mode = true\n")

    @unittest.skipUnless(os.name == "posix", "requires a PTY")
    def test_interactive_edit_and_dont_ask(self):
        for mode, label, prompt, answer in (("acceptEdits", "Accept edits", "PermitProbe", "WriteOK"),
                                             ("dontAsk", "Don't ask", "DenyProbe", "DeniedOK")):
            with self.subTest(mode=mode), profile(self.pair, mode, 1) as (server, env), ExitStack() as stack:
                master, slave = os.openpty()
                stack.callback(os.close, master)
                stack.callback(os.close, slave)
                fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 135, 0, 0))
                original = termios.tcgetattr(slave)
                proc = subprocess.Popen([self.cli, "--fullscreen", "--permission-mode", mode],
                                        cwd=server.work, env=env, stdin=slave, stdout=slave,
                                        stderr=slave, start_new_session=True)
                try:
                    view = Screen(master, 40, 135)
                    view.observe("", "Type a message", label)
                    view.observe(prompt, prompt)
                    view.observe("\r", answer, "Add a follow-up")
                    self.assertEqual((server.work / "report.txt").exists(), mode == "acceptEdits")
                    self.assertEqual(server.errors, [])
                    view.observe("/exit", "/exit")
                    os.write(master, b"\r")
                    deadline = time.monotonic() + 15
                    while proc.poll() is None and time.monotonic() < deadline:
                        if select.select([master], [], [], 0.1)[0]:
                            os.read(master, 65536)
                    self.assertEqual(proc.poll(), 0)
                    self.assertEqual(termios.tcgetattr(slave), original)
                finally:
                    if proc.poll() is None:
                        proc.kill()
                        proc.wait(timeout=10)


if __name__ == "__main__":
    unittest.main()
