"""Account CLI integration tests use synthetic credentials in a disposable home."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

import replay
from toolchain import EXE, ROOT


@unittest.skipUnless(os.environ.get("ASTER_K_PAIR"), "requires the K CLI")
class Accounts(unittest.TestCase):
    def setUp(self):
        self.home = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        self.env = replay.test_environment(self.home, 0)
        self.env.update(GROK_OIDC_ISSUER="https://example.invalid/sso/", GROK_OIDC_CLIENT_ID="demo")
        self.binary = Path(os.environ["ASTER_K_PAIR"]).resolve(strict=True) / ("aster" + EXE)
        self.store = self.home / ".aster/auth.json"
        self.store.parent.mkdir(mode=0o700)
        self.scope = "https://example.invalid/sso::demo"
        self.other = "https://example.invalid/sso::other"
        self.row = dict(key="synthetic-value-never-print", auth_mode="oidc",
                        create_time="2026-06-01T00:00:00Z", user_id="sample", email="private@test.invalid")

    def cli(self, *args, status=0):
        result = subprocess.run([self.binary, *args], cwd=self.home, env=self.env,
                                stdin=-3, capture_output=True, timeout=20)
        self.assertEqual(result.returncode, status, (result.stdout, result.stderr))
        for hidden in self.row["key"], self.row["email"]:
            self.assertNotIn(hidden.encode(), result.stdout + result.stderr)
        return result.stderr

    def write(self, entries):
        self.store.write_text(json.dumps(entries), encoding="utf-8")
        self.store.chmod(0o600)

    def test_logout_removes_only_the_selected_scope_and_then_is_idempotent(self):
        self.write({self.scope: self.row, self.other: dict(self.row, user_id="second")})
        self.assertIn(b"Logged out", self.cli("logout"))
        self.assertEqual(json.loads(self.store.read_bytes()), {self.other: dict(self.row, user_id="second")})
        if os.name == "posix":
            self.assertEqual(self.store.stat().st_mode & 0o777, 0o600)
        self.assertIn(b"No cached session", self.cli("logout"))
        self.env["GROK_OIDC_CLIENT_ID"] = "other"
        self.assertIn(b"Logged out", self.cli("logout"))
        self.assertFalse(self.store.exists())
        self.assertFalse((self.home / ".aster/logs").exists())

    def test_preserve_malformed_store_symlinks_and_injected_credentials(self):
        self.store.write_text("malformed", encoding="utf-8")
        self.assertIn(b"Failed to clear", self.cli("logout", status=1))
        self.assertEqual(self.store.read_text(), "malformed")
        self.write({self.scope: self.row})
        self.env["GROK_AUTH"] = json.dumps(self.row)
        self.assertIn(b"GROK_AUTH", self.cli("logout", status=1))
        del self.env["GROK_AUTH"]
        self.cli("logout", "extra", status=2)
        self.assertEqual(json.loads(self.store.read_bytes()), {self.scope: self.row})
        if os.name == "posix":
            target = self.store.with_name("original")
            self.store.rename(target)
            self.store.symlink_to(target)
            self.assertIn(b"Failed to clear", self.cli("logout", status=1))
            self.assertTrue(self.store.is_symlink())
            self.assertEqual(json.loads(target.read_bytes()), {self.scope: self.row})

    @unittest.skipUnless(os.name == "posix", "needs advisory lock")
    def test_busy_store_does_not_report_success_or_destroy_a_session(self):
        import fcntl
        self.write({self.scope: self.row})
        before = self.store.read_bytes()
        with self.store.with_suffix(".json.lock").open("wb") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            message = self.cli("logout", status=1)
            self.assertNotIn(b"Logged out", message)
            self.assertEqual(self.store.read_bytes(), before)
        self.assertIn(b"Logged out", self.cli("logout"))

    def test_guide_files_match_packaged_inputs_and_preserve_notes(self):
        guide = self.store.parent / "docs/user-guide"
        for flags in (("--version",), ("version", "--"), ("v", "--")):
            self.cli(*flags)
            self.assertFalse(guide.exists(), flags)
        self.cli("version")
        src = ROOT / "crates/terminal/crates/codegen/aster-pager/docs/user-guide"
        files = [p for p in src.glob("*.md") if p.name != "README.md"]
        self.assertEqual(len(files), 27)
        self.assertEqual({p.name: p.read_bytes() for p in guide.iterdir()},
                         {p.name: p.read_bytes() for p in files})
        for name in ("01-getting-started.md", "42-notes.md", "my notes"):
            (guide / name).write_text("preserved", encoding="utf-8")
        (guide / "02-authentication.md").unlink()
        self.cli("version", "--json")
        for name in ("01-getting-started.md", "42-notes.md", "my notes"):
            self.assertEqual((guide / name).read_text(), "preserved")
        self.assertEqual((guide / "02-authentication.md").read_bytes(), (src / "02-authentication.md").read_bytes())
