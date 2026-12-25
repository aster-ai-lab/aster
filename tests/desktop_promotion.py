"""Verify both desktop promotion entry points using synthetic GitHub release records."""
from hashlib import sha256
from pathlib import Path
import subprocess
import sys
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
import publish_desktop
from publish_desktop import inventory, receipt, validate

VERSION = "0.8.3"
COMMIT = "a" * 40


class DraftTests(unittest.TestCase):
    def setUp(self):
        names, _ = inventory("Aster", VERSION)
        self.hashes = {name: sha256(name.encode()).hexdigest() for name in names}
        self.release = dict(draft=True, prerelease=False, tag_name="v" + VERSION,
                            target_commitish=COMMIT, body="Changes", assets=[
            dict(name=name, state="uploaded", size=10, digest="sha256:" + digest)
            for name, digest in self.hashes.items()])

    def check(self):
        return validate(self.release, "Aster", VERSION, COMMIT, receipt(self.hashes))

    def test_public_inventory(self):
        updates, hashes = self.check()
        self.assertEqual(len(hashes), 21)
        self.assertIn("latest.json", hashes)
        self.assertEqual(set(updates), {f"{os}-{arch}" for os in ("darwin", "linux", "windows")
                                       for arch in ("aarch64", "x86_64")})
        self.assertEqual(updates["darwin-aarch64"], "Aster-0.8.3-macos-arm64.app.tar.gz")
        self.assertEqual(updates["windows-x86_64"], "Aster-0.8.3-windows-x64-setup.exe")

    def test_private_inventory(self):
        names, updates = inventory("ToWork", VERSION)
        self.assertEqual(len(names), 21)
        self.assertEqual({n for n in names if not n.startswith("ToWork-")}, {"desktop-latest.json"})
        self.assertEqual(len(updates), 6)
        with self.assertRaises(ValueError):
            validate(self.release, "ToWork", VERSION, COMMIT, receipt(self.hashes))

    def test_rejects_unverified_artifacts(self):
        row = self.release["assets"][0]
        for change in ({"name": "other"}, {"size": 0}, {"digest": "sha256:" + "f"*64},
                       {"state": "uploading"}, {"digest": ""}):
            with self.subTest(change=change), self.assertRaises(ValueError):
                self.release["assets"][0] = row | change
                self.check()

    def test_requires_exact_membership(self):
        row = self.release["assets"].pop()
        with self.assertRaises(ValueError):
            self.check()
        self.release["assets"].extend([row, row])
        with self.assertRaises(ValueError):
            self.check()

    def test_requires_draft_at_source_head(self):
        for change in ({"draft": False}, {"body": ""}, {"prerelease": True},
                       {"target_commitish": "main"}, {"tag_name": "v0.8.2"}):
            with self.subTest(change=change), self.assertRaises(ValueError):
                validate(self.release | change, "Aster", VERSION, COMMIT, receipt(self.hashes))

    def test_channel_recovery_only_for_verified_current_release(self):
        live = self.release | dict(draft=False, id=7)
        tag = dict(type="commit", sha=COMMIT)
        digest = receipt(self.hashes)
        def recover(release=live, product="Aster", latest=7, ref=tag, expected=digest):
            return publish_desktop.validate_recovery(
                release, product, VERSION, COMMIT, expected, latest, ref)
        self.assertEqual(recover(), self.check())
        for changes in (dict(release=live | dict(draft=True)), dict(release=live | dict(prerelease=True)),
                        dict(release=live | dict(tag_name="v0.8.4")), dict(latest=8),
                        dict(ref=tag | dict(sha="b" * 40)), dict(ref=tag | dict(type="tree")),
                        dict(expected="0" * 64), dict(product="ToWork")):
            with self.subTest(changes=changes), self.assertRaises(ValueError):
                recover(**changes)

    def test_update_restores_previous_feed_if_upload_drops_it(self):
        uploads = []
        def fail_first_upload(*args):
            if args[1] == "download":
                return b"previous"
            uploads.append((Path(args[3]).read_bytes(), "--clobber" in args))
            if len(uploads) == 1:
                raise subprocess.CalledProcessError(1, "upload")
        with patch.object(publish_desktop, "gh", side_effect=fail_first_upload):
            with self.assertRaises(subprocess.CalledProcessError):
                publish_desktop.update_channel("org/test", b"new", True)
        self.assertEqual(uploads, [(b"new", True), (b"previous", False)])

    def test_missing_feed_recovery_and_idempotent_readback(self):
        with patch.object(publish_desktop, "gh", side_effect=[b"", b"new"]) as api:
            publish_desktop.update_channel("org/test", b"new", False)
            self.assertNotIn("--clobber", api.call_args_list[0].args)
            self.assertEqual(api.call_args_list[1].args[1], "download")
        with patch.object(publish_desktop, "gh", return_value=b"new") as api:
            publish_desktop.update_channel("org/test", b"new", True)
            self.assertEqual(api.call_count, 1)
            self.assertEqual(api.call_args.args[1], "download")

    def test_shared_release_entry_points(self):
        for script in ("scripts/publish_desktop.py", ".github/workflows/publish-desktop.yml"):
            self.assertEqual((ROOT/script).read_bytes(), (ROOT/"apps/work"/script).read_bytes())


if __name__ == "__main__":
    unittest.main()
