"""Folder trust is explicit, canonical and private to the chosen home."""
import os
from pathlib import Path
import subprocess
import tempfile
import tomllib
import unittest

import replay
from toolchain import EXE


@unittest.skipUnless(os.environ.get("ASTER_K_PAIR"), "requires the K CLI")
class FolderTrust(unittest.TestCase):
    def setUp(self):
        self.exe = Path(os.environ["ASTER_K_PAIR"]).resolve(strict=True) / ("aster" + EXE)
        self.home = Path(self.enterContext(tempfile.TemporaryDirectory(prefix="aster trust "))).resolve()
        self.work = self.home / "测试 dir.v2"
        self.work.mkdir()
        self.env = replay.test_environment(self.home, 0)
        self.env["GIT_CEILING_DIRECTORIES"] = str(self.home)
        self.state = self.home / ".aster/trusted_folders.toml"

    def cli(self, *args, cwd=None, status=0):
        call = subprocess.run([self.exe, *args], cwd=cwd or self.work, env=self.env, timeout=30,
                              stdin=subprocess.DEVNULL, capture_output=True)
        self.assertEqual(call.returncode, status, call.stderr[:300])
        return call.stderr

    def test_explicit_store_and_idempotence(self):
        self.cli("--help", "--trust")
        self.cli("--trust-folder", "--version")
        self.cli()
        self.assertFalse(self.state.exists())
        self.cli("--trust-folder")
        saved = tomllib.loads(self.state.read_text(encoding="utf-8"))
        self.assertEqual(list(saved["folders"]), [str(self.work)])
        self.assertTrue(saved["folders"][str(self.work)]["trusted"])
        self.assertGreater(saved["folders"][str(self.work)]["decided_at"], 0)
        before = self.state.stat().st_mtime_ns
        self.cli("--trust")
        self.assertEqual(before, self.state.stat().st_mtime_ns)
        if os.name == "posix":
            self.assertEqual(self.state.stat().st_mode & 0o077, 0)

    def test_updates_only_the_chosen_folder(self):
        self.state.parent.mkdir()
        directory = self.work.as_posix() if os.name != "nt" else str(self.work).replace("\\", "\\\\")
        other = '[folders."/previous"]\ntrusted = false\ndecided_at = 10\n'
        self.state.write_text(other + f'[folders."{directory}"]\ntrusted = false # deliberately refused\ndecided_at = 12\n',
                              encoding="utf-8")
        self.cli("--cwd", str(self.work), "--trust", cwd=self.home)
        text = self.state.read_text(encoding="utf-8")
        self.assertIn(other, text)
        self.assertIn("# deliberately refused", text)
        entry = tomllib.loads(text)["folders"][str(self.work)]
        self.assertTrue(entry["trusted"])
        self.assertGreater(entry["decided_at"], 12)

    def test_corrupt_store_and_broad_roots(self):
        self.cli("--trust", cwd=self.home, status=1)
        self.assertFalse(self.state.exists())
        self.state.parent.mkdir(exist_ok=True)
        broken = b'[folders."broken"\ntrusted = false\n'
        self.state.write_bytes(broken)
        self.cli("--trust", status=1)
        self.assertEqual(self.state.read_bytes(), broken)

    @unittest.skipUnless(os.name == "posix", "requires symlinks")
    def test_symlink_directory_and_store(self):
        link = self.home / 'name with "quotes"'
        link.symlink_to(self.work, target_is_directory=True)
        self.cli("--cwd", str(link), "--trust")
        saved = tomllib.loads(self.state.read_text(encoding="utf-8"))
        self.assertEqual(list(saved["folders"]), [str(self.work)])
        actual = self.state.with_suffix(".backup")
        self.state.rename(actual)
        before = actual.read_bytes()
        self.state.symlink_to(actual)
        self.cli("--trust", status=1)
        self.assertEqual(actual.read_bytes(), before)


if __name__ == "__main__":
    unittest.main()
