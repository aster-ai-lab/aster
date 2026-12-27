"""Check K disk reports against native filesystem metadata and isolated registries."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

import replay
from toolchain import EXE
from worktree_contracts import insert, record


def bytes_on_disk(path):
    info = path.lstat()
    return info.st_size if os.name == "nt" else info.st_blocks * 512


@unittest.skipUnless(os.environ.get("ASTER_K_PAIR"), "requires the K pair")
class DiskUsage(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory(prefix="K 用量 "))).resolve()
        self.home = self.root / ".aster"
        self.env = replay.test_environment(self.root, 0)
        self.env.update(GROK_SQLITE_JOURNAL_MODE="wal", ASTER_LOG_FILE="0")
        self.binary = Path(os.environ["ASTER_K_PAIR"]).resolve(strict=True) / ("aster" + EXE)
        self.db = self.home / "worktrees.db"

    def cli(self, *args, status=0):
        result = subprocess.run([self.binary, *args], cwd=self.root, env=self.env, stdin=-3,
                                capture_output=True, timeout=45)
        self.assertEqual(result.returncode, status, (args, result.stdout, result.stderr))
        return (result.stdout if status == 0 else result.stderr).decode()

    def report(self):
        data = json.loads(self.cli("du", "--json"))
        self.assertEqual(data["schema_version"], 2)
        self.assertEqual(Path(data["grok_home"]), self.home)
        self.assertEqual(data["total_bytes"], data["root_files_bytes"] +
                         sum(entry["bytes"] or 0 for entry in data["top_level_dirs"]))
        return data

    def test_missing_home_is_not_created_by_either_report(self):
        self.assertIn("Nothing on disk yet", self.cli("disk-usage"))
        data = self.report()
        self.assertEqual((data["registry"], data["registry_path"]), ("absent", ""))
        self.assertEqual((data["total_bytes"], data["top_level_dirs"], data["worktrees"]), (0, [], []))
        self.assertFalse(self.home.exists())

    def test_sparse_files_directory_sort_order_and_volume_units(self):
        self.home.mkdir()
        for name in ("large", "a", "b"):
            (self.home / name).mkdir()
        large = self.home / "large/one"
        large.write_bytes(os.urandom(80000))
        sparse = self.home / "b/file"
        with sparse.open("wb") as f:
            f.seek(2**20)
            f.write(b".")
        top = self.home / "root"
        top.write_bytes(b"unrelated")
        data = self.report()
        expected = [dict(name="a", bytes=0), dict(name="b", bytes=bytes_on_disk(sparse)),
                    dict(name="large", bytes=bytes_on_disk(large))]
        self.assertEqual(data["top_level_dirs"], sorted(expected, key=lambda e: (-e["bytes"], e["name"])))
        self.assertEqual(data["root_files_bytes"], bytes_on_disk(top))
        if os.name == "posix":
            stat = os.statvfs(self.home)
            self.assertEqual(data["volume_capacity_bytes"], stat.f_frsize * stat.f_blocks)
            self.assertGreater(data["volume_available_bytes"], 0)
        else:
            self.assertIsNone(data["volume_capacity_bytes"])
        self.assertIn("total", self.cli("du"))
        self.assertEqual(set(p.name for p in self.home.iterdir()), {"large", "a", "b", "root"})

    def test_tracked_and_untracked_paths_join_with_registry(self):
        local = self.home / "worktrees/repo/工作"
        other = self.home / "worktree_pool/repo/slot"
        pending = other.with_name("slot.claiming")
        for folder in (local, other, pending):
            folder.mkdir(parents=True)
            (folder / "note").write_bytes(b"content")
        self.cli("worktree", "gc", "--dry-run")
        row = record(local, 7, repo_name="repo", git_ref="refs/heads/published",
                     last_accessed_at=123, metadata={"label": "测试"})
        insert(self.db, row)
        insert(self.db, record(self.root, 8))
        data = self.report()
        self.assertEqual((data["registry"], data["worktrees_outside_managed_roots"]), ("read", 1))
        trees = {Path(tree["path"]): tree for tree in data["worktrees"]}
        self.assertEqual(set(trees), {local, other})
        self.assertTrue(trees[local]["tracked"])
        for key in ("id", "status", "repo_name", "git_ref", "last_accessed_at", "created_at"):
            self.assertEqual(trees[local][key], row[key])
        self.assertEqual(trees[local]["label"], "测试")
        self.assertFalse(trees[other]["tracked"])
        self.assertEqual(trees[other]["kind"], "pool")
        self.assertIsNone(trees[other]["id"])
        self.assertEqual(trees[other]["bytes"], bytes_on_disk(other / "note"))
        self.assertEqual(trees[other]["last_modified_at"], int((other / "note").stat().st_mtime))

    @unittest.skipUnless(os.name == "posix", "requires POSIX symlinks and filenames")
    def test_does_not_traverse_symlinks_or_emit_terminal_controls(self):
        self.home.mkdir()
        outside = self.root / "outside"
        outside.mkdir()
        (outside / "private").write_bytes(b"secret" * 131072)
        link = self.home / "alias"
        link.symlink_to(outside)
        unsafe = self.home / "worktrees/one/dir\x1b[3J"
        unsafe.mkdir(parents=True)
        (unsafe / "cycle").symlink_to(self.home)
        data = self.report()
        self.assertEqual(data["unfollowed_dir_symlinks"], 1)
        self.assertEqual(data["total_bytes"], bytes_on_disk(link) + bytes_on_disk(unsafe / "cycle"))
        self.assertEqual(data["worktrees"][0]["path"], str(unsafe))
        self.assertNotIn("\x1b", self.cli("du"))
        self.assertTrue((outside / "private").is_file())

    def test_damaged_registry_is_reported_without_repairs(self):
        sample = self.home / "worktrees/demo/one"
        sample.mkdir(parents=True)
        self.db.write_bytes(b"malformed database" * 64)
        before = self.db.read_bytes()
        data = self.report()
        self.assertEqual(data["registry"], "corrupt")
        self.assertFalse(data["worktrees"][0]["tracked"])
        self.assertIn("worktree db rebuild", self.cli("du"))
        self.assertEqual(self.db.read_bytes(), before)

    def test_redirect_flags_never_delete_unsupported_paths(self):
        sample = self.home / "worktrees/demo/one/note"
        sample.parent.mkdir(parents=True)
        sample.write_text("protected")
        for flags in (("--yes",), ("--clean",), ("--clean-orphaned",), ("--clean", "--clean-orphaned", "--yes")):
            self.cli("du", *flags, status=2)
        for flag in ("--clean", "--clean-orphaned"):
            self.assertIn("redirect cleanup is not available", self.cli("du", flag, "--yes", status=1))
        self.assertEqual(sample.read_text(), "protected")
