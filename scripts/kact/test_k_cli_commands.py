"""Verify the paired K CLI using offline help fingerprints and disposable homes."""
from hashlib import sha256
from http.server import ThreadingHTTPServer
import json
import os
from pathlib import Path
import shutil
import signal
import subprocess
import tempfile
import threading
import time
import unittest

import replay
from toolchain import EXE, ROOT


def command_paths(node, path=()):
    yield " ".join(path)
    for child in node["children"]:
        for name in (child["name"], *child["aliases"]):
            yield from command_paths(child, (*path, name))


@unittest.skipUnless(os.environ.get("ASTER_K_PAIR"), "requires a paired K CLI")
class Commands(unittest.TestCase):
    def setUp(self):
        self.binary = Path(os.environ["ASTER_K_PAIR"]).resolve(strict=True) / ("aster" + EXE)
        self.home = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        self.env = replay.test_environment(self.home, 0)
        self.env.update(TERM="dumb", COLUMNS="100", NO_COLOR="1")

    def cli(self, *args, expected=0):
        call = subprocess.run([self.binary, *args], cwd=self.home, env=self.env,
                              stdin=subprocess.DEVNULL, capture_output=True, timeout=25)
        self.assertEqual(call.returncode, expected, (args, call.stderr[:200]))
        if expected:
            self.assertFalse(call.stdout)
            self.assertTrue(call.stderr)
        else:
            self.assertFalse(call.stderr)
        return call.stdout

    def test_every_help_topic_and_alias_matches_the_frozen_public_registry(self):
        registry = ROOT / "docs/evidence/code/2026-12-26-pure-k-aster-tui/registry.json"
        data = json.loads(registry.read_bytes())
        archive = json.loads((ROOT / "k/verification/tui/command_help.json").read_bytes())
        self.assertEqual(archive["registry"], sha256(registry.read_bytes()).hexdigest())
        self.assertEqual(archive["source"]["build_id"], data["build_id"])
        self.assertEqual(archive["source"]["client_sha256"], data["executables"]["aster"])
        self.assertEqual(archive["source"]["acp_sha256"], data["executables"]["aster-acp"])
        paths = list(command_paths(data["cli"]))
        self.assertEqual(len(paths), 99)
        self.assertCountEqual(paths, archive["help"])
        for path in paths:
            with self.subTest(path=path):
                args = path.split()
                long = self.cli(*args, "--help")
                self.assertIn(b"Usage: aster", long)
                self.assertEqual(sha256(long).hexdigest(), archive["help"][path])
                self.assertEqual(long, self.cli("help", *args))
        short = self.cli("-h")
        self.assertIn(b"[possible values: plain, json, streaming-json, streaming-messages-json]", short)
        self.assertNotIn(b"Possible values:\n          - plain", short)
        self.cli("help", "does-not-exist", expected=2)
        self.assertFalse((self.home / ".aster/sessions").exists())

    def test_unknown_permission_modes_do_not_silently_become_normal(self):
        for name in ("acceptedits", "dontask", "unsupported"):
            self.cli("--permission-mode", name, expected=2)
        self.cli("--trust", "--trust-folder", expected=2)

    def test_shell_completion_uses_real_command_paths(self):
        prefixes = {"bash": b"_aster()", "zsh": b"#compdef aster", "fish": b"complete -c aster",
                    "powershell": b"using namespace System.Management.Automation", "elvish": b"use builtin"}
        for shell, prefix in prefixes.items():
            with self.subTest(shell=shell):
                source = self.cli("completions", shell)
                self.assertTrue(source.lstrip().startswith(prefix))
                for name in (b"sessions", b"search", b"worktree", b"models"):
                    self.assertIn(name, source)
                path = self.home / ("aster." + shell)
                path.write_bytes(source)
                if shell in ("bash", "zsh", "fish") and shutil.which(shell):
                    subprocess.run([shell, "-n", path], cwd=self.home, env=self.env, check=True, timeout=15)
        if os.name == "posix" and shutil.which("bash"):
            command = ('source "$1"; COMP_WORDS=(aster sessions sea); COMP_CWORD=2; '
                       '_aster aster; declare -p COMPREPLY')
            choices = subprocess.check_output(["bash", "--noprofile", "--norc", "-c", command,
                                               "--", self.home / "aster.bash"], cwd=self.home, env=self.env)
            self.assertIn(b'"search"', choices)
        self.cli("completions", "unknown", expected=2)

    @unittest.skipUnless(os.name == "posix", "POSIX pipe behavior")
    def test_completion_reader_closed(self):
        read, write = os.pipe()
        os.close(read)
        try:
            result = subprocess.run([self.binary, "completions", "bash"], cwd=self.home, env=self.env,
                                    stdin=subprocess.DEVNULL, stdout=write, stderr=-1, timeout=15)
        finally:
            os.close(write)
        self.assertEqual((result.returncode, result.stderr), (0, b""))

    @unittest.skipUnless(os.name == "posix", "POSIX signals")
    def test_interrupt_waiting_for_model_reaps_paired_process(self):
        self.check_interrupt(0)

    @unittest.skipUnless(os.name == "posix", "POSIX signals")
    def test_interrupt_during_acp_read_reaps_paired_process(self):
        # Let the CLI drain the initial events and block on the next ACP read.
        self.check_interrupt(0.015)

    def check_interrupt(self, delay):
        seen = threading.Event()
        done = threading.Event()

        class Waiting(replay.Model):
            def do_POST(self):
                self.rfile.read(int(self.headers["Content-Length"]))
                seen.set()
                done.wait(25)
                self.close_connection = True

        with ThreadingHTTPServer(("127.0.0.1", 0), Waiting) as server:
            env = replay.test_environment(self.home, server.server_port)
            threading.Thread(target=server.serve_forever, args=(0.05,), daemon=True).start()
            try:
                with subprocess.Popen([self.binary, "-p", "wait until interrupted"], cwd=self.home, env=env,
                                      stdin=-3, stdout=-1, stderr=-1, start_new_session=True) as proc:
                    try:
                        self.assertTrue(seen.wait(20))
                        if delay:
                            time.sleep(delay)
                        proc.send_signal(signal.SIGINT)
                        out, err = proc.communicate(timeout=10)
                        self.assertEqual((proc.returncode, out, err), (130, b"", b""))
                        with self.assertRaises(ProcessLookupError):
                            os.killpg(proc.pid, 0)
                    finally:
                        if proc.poll() is None:
                            proc.kill()
            finally:
                done.set()
                server.shutdown()
