"""Exercise the paired CLI and ACP using temporary worktree registries."""
from contextlib import closing
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import tempfile
import unittest

import replay
from session_contracts import Peer
from toolchain import EXE
from worktree_contracts import insert, record, rpc


@unittest.skipUnless(os.environ.get("ASTER_K_PAIR"), "requires the K pair")
class Worktrees(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory(prefix="Aster 工作树 "))).resolve()
        self.home = self.root / "home"
        self.home.mkdir()
        self.workspace = self.root / "workspace"
        self.workspace.mkdir()
        self.env = replay.test_environment(self.home, 0)
        self.env["GROK_SQLITE_JOURNAL_MODE"] = "wal"
        self.app = self.home / ".aster"
        self.db = self.app / "worktrees.db"
        self.folder = self.app / "worktrees/alpha"
        self.folder.mkdir(parents=True)
        self.pair = Path(os.environ["ASTER_K_PAIR"]).resolve(strict=True)

    def cli(self, *args, status=0):
        result = subprocess.run([self.pair / ("aster" + EXE), "worktree", *args],
                                env=self.env, cwd=self.workspace, stdin=-3, capture_output=True, timeout=45)
        self.assertEqual(result.returncode, status, (args, result.stdout, result.stderr))
        return (result.stdout if status == 0 else result.stderr).decode()

    def rows(self):
        return json.loads(self.cli("ls", "--all", "--json"))

    def seed(self):
        self.assertIn("Dry run", self.cli("prune", "--dry-run"))
        self.assertTrue(self.db.is_file())
        first = self.folder / "local"
        first.mkdir()
        self.a = record(first, 1, metadata={"label": "portable \x1b[31m"})
        self.b = record(self.folder / "absent", 2, status="dead")
        for row in (self.a, self.b):
            insert(self.db, row)

    def test_empty_read_paths_do_not_create_a_database(self):
        self.assertEqual(self.cli("db", "path").strip(), str(self.db))
        self.assertEqual(self.rows(), [])
        self.assertIn("No worktrees found", self.cli("list"))
        self.assertEqual(json.loads(self.cli("db", "stats")), dict(path=str(self.db), total=0, alive=0, dead=0))
        self.assertFalse(self.db.exists())
        self.cli("show", "missing", status=1)

    def test_filters_aliases_details_stats_and_collection(self):
        self.seed()
        self.assertEqual(self.rows(), [self.b, self.a])
        self.assertEqual(json.loads(self.cli("list", "--json", "--repo=alpha", "--type", "SESSION")), [self.a])
        self.assertEqual(json.loads(self.cli("ls", "--repo", "other", "--json")), [])
        for types in (("--type", "session,fork"), ("--type=session", "--type", "fork")):
            self.assertEqual(json.loads(self.cli("list", "--json", "--all", *types)), [self.b, self.a])
        self.cli("list", "--type", "session,unknown", status=2)
        text = self.cli("list")
        self.assertIn("id-1", text)
        self.assertNotIn("\x1b", text)
        for arg in (self.a["id"], self.a["path"], os.path.relpath(self.a["path"], self.workspace)):
            self.assertEqual(json.loads(self.cli("show", arg)), self.a)
        self.assertEqual(json.loads(self.cli("db", "stats")), dict(path=str(self.db), total=2, alive=1, dead=1))
        self.assertIn("Dead records removed:", self.cli("gc", "--dry-run"))
        self.assertEqual(self.rows(), [self.b, self.a])
        self.cli("prune")
        self.assertEqual(self.rows(), [self.a])
        self.assertTrue(Path(self.a["path"]).exists())

    def test_remove_preview_partial_failure_and_untracked_managed_path(self):
        self.seed()
        target = Path(self.a["path"])
        self.assertIn(str(target), self.cli("rm", "--dry-run", "-f", self.a["id"]))
        self.assertTrue(target.exists())
        self.assertEqual(self.rows(), [self.b, self.a])
        diagnostic = self.cli("rm", "unknown", self.a["id"], "--force", status=1)
        self.assertIn("error removing unknown", diagnostic)
        self.assertFalse(target.exists())
        self.assertEqual(self.rows(), [self.b])
        target.mkdir()
        self.cli("rm", str(target), "--force")
        self.assertFalse(target.exists())
        with closing(sqlite3.connect(self.db)) as conn:
            self.assertEqual(conn.execute("pragma integrity_check").fetchone(), ("ok",))

    def test_guards_keep_content_processes_and_unrelated_directories(self):
        self.seed()
        protected = self.folder / "protected"
        protected.mkdir()
        secret = protected / "local.txt"
        secret.write_text("preserve me")
        hold = self.folder / "held"
        hold.mkdir()
        insert(self.db, record(hold, 3, creator_pid=os.getpid()))
        self.cli("rm", "id-3", status=1)
        self.assertTrue(hold.is_dir())
        outside = self.home / "other"
        outside.mkdir()
        insert(self.db, record(outside, 4))
        for arg in (str(protected), "id-4", str(outside)):
            self.cli("rm", "--force", arg, status=1)
        if os.name == "posix":
            link = self.folder / "link"
            link.symlink_to(outside)
            self.cli("rm", "--force", str(link), status=1)
            self.assertTrue(link.is_symlink())
        self.assertTrue(outside.exists())
        self.assertEqual(secret.read_text(), "preserve me")
        self.assertEqual(len(self.rows()), 4)

    def test_rebuild_recovers_only_recognized_layouts_without_overwriting(self):
        self.seed()
        # Inert marker files only. No Git repository or linked checkout is created.
        sample = self.app / "worktree_pool/proj/slot"
        (sample / ".git/objects").mkdir(parents=True)
        (sample / ".git/HEAD").write_bytes(b"")
        (sample / "note").write_text("keep")
        hidden = sample.with_name(".pending")
        hidden.mkdir()
        first = json.loads(self.cli("db", "rebuild"))
        self.assertEqual(first, dict(added=1, existing=0, skipped=1))
        result = self.rows()
        self.assertEqual(result[1:], [self.b, self.a])
        self.assertEqual(result[0]["kind"], "pool")
        self.assertEqual(result[0]["path"], str(sample))
        self.assertEqual(json.loads(self.cli("db", "rebuild")), dict(added=0, existing=1, skipped=1))
        self.assertEqual(self.rows(), result)
        self.cli("rm", result[0]["id"], status=1)
        self.assertEqual((sample / "note").read_text(), "keep")

    def test_argument_errors_and_invalid_database_are_failures(self):
        for args in (("db",), ("show",), ("rm", ""), ("list", "--repo", "a", "--repo=b"),
                     ("gc", "--max-age", "1h", "--max-age", "2h"), ("rm", "-f", "--force", "missing")):
            self.cli(*args, status=2)
        self.assertFalse(self.db.exists())
        self.db.write_bytes(b"not a database")
        for args in (("list",), ("db", "stats"), ("db", "rebuild"), ("rm", "--force", "missing")):
            self.cli(*args, status=1)
        self.assertEqual(self.db.read_bytes(), b"not a database")

    def test_acp_rejects_unrecognized_fields_and_invalid_types(self):
        with Peer(self.pair / ("aster-acp" + EXE), self.root, journal="wal") as peer:
            for name, extra in (("show", {"idOrPath": 3}), ("remove", {"idOrPath": "x", "dryRun": 0}),
                                ("remove", {"idOrPath": "", "force": True}), ("db/stats", {"unknown": False}),
                                ("db/rebuild", {"directory": str(self.home)})):
                rpc(peer, name, extra, -32602)
        self.assertFalse(self.db.exists())
