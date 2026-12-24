"""Exercise the native Kylin build boundaries without a VM or a package install."""

import gzip
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
from scripts import check_desktop_office as office


class NativeKylin(unittest.TestCase):
    def test_rejects_unsupported_architecture_before_vm_access(self):
        result = subprocess.run(
            ["bash", "scripts/build-desktop-kylin.sh", "package", "i386"],
            cwd=ROOT, capture_output=True, text=True,
        )
        self.assertEqual(result.returncode, 2)
        self.assertIn("Expected x64, arm64 or all", result.stderr)

    def test_guest_rejects_invalid_targets_without_writing_files(self):
        with tempfile.TemporaryDirectory(prefix="麒麟 guest ") as folder:
            for script, args in (
                ("build-desktop-linux-sysroot.sh", ["vm-metadata", "i386"]),
                ("package-desktop-kylin.sh", ["i386"]),
            ):
                with self.subTest(script=script):
                    result = subprocess.run(
                        ["bash", ROOT / "scripts" / script, *args], cwd=folder,
                        capture_output=True, text=True,
                    )
                    self.assertEqual(result.returncode, 2)
                    self.assertEqual(list(Path(folder).iterdir()), [])

    def test_unlisted_macos_metadata_stops_guest_before_export(self):
        with tempfile.TemporaryDirectory(prefix="麒麟 guest ") as folder:
            root = Path(folder)
            (root / "Aster").mkdir()
            (root / "ToWork").mkdir()
            (root / "Aster/._bin").write_bytes(b"metadata")
            (root / "files.sha256").write_text("", encoding="utf-8")
            result = subprocess.run(
                ["bash", ROOT / "scripts/package-desktop-kylin.sh", "aarch64"],
                cwd=root, capture_output=True, text=True,
            )
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("+Aster/._bin", result.stdout)
            self.assertFalse((root / "results").exists())

    @patch.object(office, "REQUIRED", ("index.html",))
    def test_compressed_resource_requires_matching_snapshot_and_binary(self):
        with tempfile.TemporaryDirectory(prefix="麒麟 build ") as folder:
            root = Path(folder)
            web = root / "aster-core-abc/out/web"
            web.mkdir(parents=True)
            current = b"current renderer"
            packed = gzip.compress(current)
            entry = root / "index.html"
            entry.write_bytes(current)
            snapshot = web / "index.html.gz"
            snapshot.write_bytes(packed)
            host = root / "app"
            host.write_bytes(b"index.html" + packed)
            office.check(host, root, root)
            entry.write_bytes(b"new renderer")
            with self.assertRaises(SystemExit):
                office.check(host, root, root)
            snapshot.write_bytes(gzip.compress(entry.read_bytes()))
            with self.assertRaises(SystemExit):
                office.check(host, root, root)
            host.write_bytes(b"index.html" + entry.read_bytes())
            office.check(host, root)


if __name__ == "__main__":
    unittest.main()
