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

    def test_max_turns_stops_before_a_second_model_call_and_reports_the_limit(self):
        for output in ("plain", "json", "streaming-json", "streaming-messages-json"):
            with self.subTest(output=output), profile(self.pair, "mode", 1) as (server, env):
                result = subprocess.run([self.cli, "--max-turns=1", "-p", "ReadProbe", "--output-format", output],
                                        env=env, cwd=server.work, capture_output=True,
                                        stdin=subprocess.DEVNULL, timeout=60)
                self.assertEqual((result.returncode, server.errors), (1, []), result.stderr[:200])
                self.assertEqual([item["role"] for item in server.requests], ["user"])
                self.assertIn(b"max_turn_requests", result.stderr)
                self.assertNotIn(b"Cannot write to stdout", result.stderr)
                if output == "plain":
                    self.assertNotIn(b"SignalReady42", result.stdout)
                    continue
                if output == "json":
                    last = json.loads(result.stdout)
                else:
                    events = [json.loads(line) for line in result.stdout.splitlines()]
                    last = events[-1]
                    if output == "streaming-messages-json":
                        self.assertTrue(last["is_error"])
                        self.assertEqual((last["type"], last["subtype"]), ("result", "error_max_turns"))
                        self.assertTrue(last["errors"])
                    else:
                        self.assertEqual(last["type"], "end")
                        self.assertIn("max_turns_reached", [e["type"] for e in events[:-1]])
                self.assertEqual(last.get("stopReason", last.get("stop_reason")), "max_turn_requests")
                self.assertEqual(last["num_turns"], 1)
                self.assertNotEqual(last["outcome"], "completed")

    def test_second_turn_can_finish_at_the_configured_boundary(self):
        self.headless("default", "ReadProbe", "SignalReady42", options=("--max-turns", "2"))

    def test_permission_rules_repeat_and_denials_take_precedence(self):
        allows = ("--allow", "Edit", "--allow=Write(*.txt)")
        self.headless("default", "PermitProbe", "WriteOK", options=(*allows, "--deny", "Write(other.txt)"))
        for mode in ("default", "bypassPermissions"):
            with self.subTest(mode=mode):
                self.headless(mode, "BlockedProbe", "BlockedOK",
                              options=("--deny", "Edit", "--deny=Write(report.*)", *allows))
        self.headless("default", "DenyProbe", "DeniedOK", options=("--allow", "Write(other.txt)"))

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
        for mode, label, prompt, answer, options in (
            ("acceptEdits", "Accept edits", "PermitProbe", "WriteOK", ()),
            ("dontAsk", "Don't ask", "DenyProbe", "DeniedOK", ()),
            ("acceptEdits", "Accept edits", "BlockedProbe", "BlockedOK", ("--deny", "Write(*.txt)")),
            ("dontAsk", "Don't ask", "PermitProbe", "WriteOK", ("--allow", "Write(report.txt)")),
        ):
            with self.subTest(mode=mode), profile(self.pair, mode, 1) as (server, env), ExitStack() as stack:
                master, slave = os.openpty()
                stack.callback(os.close, master)
                stack.callback(os.close, slave)
                fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 135, 0, 0))
                original = termios.tcgetattr(slave)
                proc = subprocess.Popen([self.cli, "--fullscreen", "--permission-mode", mode, *options],
                                        cwd=server.work, env=env, stdin=slave, stdout=slave,
                                        stderr=slave, start_new_session=True)
                try:
                    view = Screen(master, 40, 135)
                    view.observe("", "Type a message", label)
                    view.observe(prompt, prompt)
                    view.observe("\r", answer, "Add a follow-up")
                    self.assertEqual((server.work / "report.txt").exists(), answer == "WriteOK")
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
