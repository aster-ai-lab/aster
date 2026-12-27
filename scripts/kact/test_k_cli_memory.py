"""Run the K memory commands against disposable, disjoint storage roots."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

import replay
from toolchain import EXE


@unittest.skipUnless(os.environ.get("ASTER_K_PAIR"), "requires the K CLI")
class Memory(unittest.TestCase):
    def setUp(self):
        self.home = Path(self.enterContext(tempfile.TemporaryDirectory(prefix="K memory 测试 "))).resolve()
        self.env = replay.test_environment(self.home, 0)
        self.binary = Path(os.environ["ASTER_K_PAIR"]).resolve(strict=True) / ("aster" + EXE)
        self.project = self.home / "project"
        self.project.mkdir()
        self.app = self.home / ".aster"
        self.app.mkdir(mode=0o700)
        self.config = self.app / "config.toml"
        self.shared = self.app / "memory/MEMORY.md"
        self.work = self.shared.parent / "ktui-f55016cd"
        self.neighbor = self.work.with_name("other-ca11ab1e")
        self.global_v2 = self.app / "memory-v2/global"
        self.work_v2 = self.app / "memory-v2/workspaces" / self.work.name
        self.record = self.project / ".aster/memory/record"
        for f in (self.shared, self.work / "log/a", self.neighbor / "log/a",
                  self.global_v2 / "index", self.work_v2 / "log/a", self.record):
            f.parent.mkdir(parents=True, exist_ok=True)
            f.write_bytes(b"keep-private")
        if os.name == "posix":
            git = self.home / "bin/git"
            git.parent.mkdir()
            git.write_text("#!/bin/sh\ncase \"$*\" in\n"
                           "  *'config --local --get remote.origin.url') echo git@github.com:kense-labs/ktui.git;;\n"
                           "  *) exit 1;;\nesac\n", encoding="utf-8")
            git.chmod(0o700)
            self.env["PATH"] = str(git.parent)

    def cli(self, *args, answer=b"", status=0):
        result = subprocess.run([self.binary, "memory", *args], cwd=self.project, env=self.env,
                                input=answer, capture_output=True, timeout=20)
        data = result.stdout + result.stderr
        self.assertEqual(result.returncode, status, data)
        self.assertNotIn(b"keep-private", data)
        for f in (self.neighbor / "log/a", self.record):
            self.assertEqual(f.read_bytes(), b"keep-private")
        return data

    @unittest.skipUnless(os.name == "posix", "uses a temporary git executable")
    def test_cancel_default_workspace_and_idempotence(self):
        for answer in (b"", b"n\n", b"yesterday\n"):
            self.assertIn(b"Cancelled", self.cli("clear", answer=answer))
            self.assertTrue(self.work.is_dir())
        self.assertIn(b"workspace memory", self.cli("clear", answer=b" Yes \n"))
        self.assertFalse(self.work.exists())
        self.assertIn(b"Nothing to clear", self.cli("clear", "--workspace", "--yes"))
        self.assertTrue(self.shared.is_file())
        self.assertTrue(self.work_v2.is_dir())

    def test_global_is_explicit_and_limited_to_active_layout(self):
        self.assertIn(b"Memory cleared.", self.cli("clear", "--global", "-y"))
        self.assertFalse(self.shared.exists())
        self.assertTrue(self.work.is_dir())
        self.assertTrue(self.global_v2.is_dir())
        self.config.write_text("[memory_v2]\nenabled = true\n")
        self.assertIn(b"Memory cleared.", self.cli("clear", "--global", answer=b"Y\n"))
        self.assertFalse(self.global_v2.exists())
        self.assertTrue(self.work_v2.is_dir())

    @unittest.skipUnless(os.name == "posix", "uses a temporary git executable")
    def test_all_keeps_other_workspaces_and_inactive_storage(self):
        self.config.write_text("[memory_v2]\nenabled = true\n")
        self.assertIn(b"Memory cleared.", self.cli("clear", "--all", "--yes"))
        self.assertFalse(self.global_v2.exists() or self.work_v2.exists())
        self.assertTrue(self.shared.is_file() and self.work.is_dir())
        self.config.write_text("[memory_v2]\nenabled = false\n")
        self.cli("clear", "--all", "-y")
        self.assertFalse(self.shared.exists() or self.work.exists())

    def test_invalid_configuration_disabled_writes_and_relative_home(self):
        for data in ("[bad", '[memory_v2]\nenabled = "true"\n',
                     "[memory_v2]\nenabled = true\nfile_writes_enabled = false\n"):
            self.config.write_text(data)
            self.cli("clear", "--all", "--yes", status=1)
        self.config.unlink()
        self.env["ASTER_HOME"] = "../.aster"
        self.cli("clear", "--all", "-y", status=1)
        self.assertTrue(self.shared.is_file() and self.work.is_dir())
        self.assertTrue(self.global_v2.is_dir() and self.work_v2.is_dir())

    @unittest.skipUnless(os.name == "posix", "requires symlinks")
    def test_links_rejected_before_deleting_any_selected_memory(self):
        for entry in (self.shared, self.work, self.shared.parent, self.app, self.work_v2.parent):
            if entry == self.work_v2.parent:
                self.config.write_text("[memory_v2]\nenabled = true\n")
            saved = self.home / "saved"
            entry.rename(saved)
            entry.symlink_to(saved)
            self.cli("clear", "--all", "-y", status=1)
            self.assertTrue(entry.is_symlink())
            entry.unlink()
            saved.rename(entry)
            self.assertTrue(self.shared.is_file() and self.work.is_dir())
            self.assertTrue(self.global_v2.is_dir() and self.work_v2.is_dir())

    @unittest.skipUnless(os.name == "posix", "uses a temporary git executable")
    def test_partly_completed_clear_returns_failure(self):
        import select
        with subprocess.Popen([self.binary, "memory", "clear", "--all"], cwd=self.project,
                              env=self.env, stdin=-1, stdout=-1, stderr=-1) as proc:
            try:
                seen = b""
                while b"[y/N]" not in seen:
                    self.assertTrue(select.select([proc.stdout], [], [], 15)[0], seen)
                    chunk = os.read(proc.stdout.fileno(), 4096)
                    self.assertTrue(chunk, seen)
                    seen += chunk
                saved = self.home / "moved"
                self.work.rename(saved)
                self.work.write_text("file replaces old directory")
                out, err = proc.communicate(b"y\n", timeout=15)
            finally:
                if proc.poll() is None:
                    proc.kill()
            self.assertEqual(proc.returncode, 1, (seen, out, err))
            self.assertIn(b"partially cleared", out + err)
            self.assertTrue(self.work.is_file() and saved.is_dir())
            self.assertFalse(self.shared.exists())

    def test_help_and_argument_errors_leave_files_unchanged(self):
        self.assertIn(b"aster memory clear", self.cli("clear", "--help"))
        for args in (("forget",), ("clear", "--global", "--workspace"),
                     ("clear", "--all", "--global"), ("clear", "-y", "--yes"),
                     ("clear", "--unknown")):
            self.cli(*args, status=2)
        self.assertTrue(self.shared.is_file() and self.work.is_dir())
