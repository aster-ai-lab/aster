"""Exercise the native Kylin build boundaries without a VM or a package install."""

import gzip
import hashlib
import os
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

    def test_guest_requires_source_inventory_and_verified_acp_before_export(self):
        with tempfile.TemporaryDirectory(prefix="麒麟 guest ") as folder:
            root = Path(folder)
            runtime = (ROOT / "scripts/desktop-kylin-libs.txt").read_text()
            (root / "runtime-libs.txt").write_text(runtime)
            # Stop at the first packaging tool. Never invoke APT or install anything.
            for tool in ("flatpak", "ostree", "apt-get"):
                script = root / tool
                script.write_text("#!/bin/sh\nexit 87\n")
                script.chmod(0o755)
            env = dict(os.environ, PATH=folder + os.pathsep + os.environ["PATH"], LC_ALL="C")
            files = {"ToWork/files/bin/towork.acl"}
            for name, app in (("Aster", "ai.aster.client"), ("ToWork", "com.toyou.towork.client")):
                prefix = f"{name}/files"
                files.update(f"{prefix}/bin/{binary}" for binary in (name, "aster-acp", "asterdive"))
                files.add(f"{prefix}/share/applications/{app}.desktop")
                files.add(f"{prefix}/share/icons/hicolor/128x128/apps/{app}.png")
                for line in runtime.splitlines():
                    package, library = line.split(":")
                    files.add(f"{prefix}/lib/{library}")
                    files.add(f"{prefix}/share/doc/{package}/copyright")
            digest = hashlib.sha256(b"current").hexdigest()

            def check(expected, stale=()):
                # Recalculate the inventory for each case as the host does.
                inventory = []
                for path in files:
                    data = b"earlier" if path in stale else b"current"
                    (root / path).parent.mkdir(parents=True, exist_ok=True)
                    (root / path).write_bytes(data)
                    inventory.append(f"{hashlib.sha256(data).hexdigest()}  {path}\n")
                (root / "files.sha256").write_text("".join(inventory))
                result = subprocess.run(
                    ["bash", ROOT / "scripts/package-desktop-kylin.sh", "x86_64", digest],
                    cwd=root, env=env, capture_output=True, text=True,
                )
                self.assertEqual(result.returncode, expected, result.stdout + result.stderr)
                self.assertFalse((root / "results").exists())

            check(87)
            for missing in ("ToWork/files/bin/towork.acl", "Aster/files/lib/libxdo.so.3",
                            "ToWork/files/share/doc/libxdo3/copyright"):
                with self.subTest(missing=missing):
                    files.remove(missing)
                    (root / missing).unlink()
                    check(1)
                    files.add(missing)
            check(1, ("ToWork/files/bin/aster-acp",))
            check(1, ("Aster/files/bin/aster-acp", "ToWork/files/bin/aster-acp"))
            files.add("Aster/files/bin/unlisted")
            check(1)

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

    @patch.object(office, "REQUIRED", ("index.html",))
    def test_pure_k_packaged_web_requires_matching_resources(self):
        with tempfile.TemporaryDirectory(prefix="麒麟 k-host ") as folder:
            root = Path(folder)
            dist = root / "dist"
            dist.mkdir()
            (dist / "index.html").write_bytes(b"current renderer")
            macos = root / "Aster.app/Contents/MacOS"
            web = root / "Aster.app/Contents/Resources/web"
            macos.mkdir(parents=True)
            web.mkdir(parents=True)
            host = macos / "Aster"
            host.write_bytes(b"thin-tauri-shell")
            (macos / "aster-desktop-host").write_bytes(b"k-host")
            (web / "index.html").write_bytes(b"current renderer")
            office.check(host, dist)
            (web / "index.html").write_bytes(b"stale renderer")
            with self.assertRaises(SystemExit):
                office.check(host, dist)


if __name__ == "__main__":
    unittest.main()
