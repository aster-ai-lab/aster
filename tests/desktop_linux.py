"""Hermetic checks for Linux desktop packaging on a local kact runner."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]


class LinuxDesktop(unittest.TestCase):
    def test_workflow_uses_native_guest_and_keeps_package_gates(self):
        for name in (".kact/desktop-linux.yml", "scripts/build-desktop-linux.sh",
                     "scripts/build-desktop-linux-debs.sh", "scripts/build-desktop-linux-sysroot.sh"):
            with self.subTest(name=name):
                self.assertNotIn("docker", (ROOT / name).read_text(encoding="utf-8").lower())
        for script in ("build-desktop-linux.sh", "build-desktop-linux-debs.sh"):
            subprocess.run(["bash", "-n", ROOT / "scripts" / script], check=True)

    def test_bad_architecture_stops_before_guest_access(self):
        result = subprocess.run(["bash", ROOT / "scripts/build-desktop-linux.sh", "sysroot", "i386"],
                                capture_output=True, text=True)
        self.assertEqual(result.returncode, 2)
        self.assertIn("Expected arm64 or x64", result.stderr)

    def test_missing_vm_does_not_publish_a_partial_cache(self):
        with tempfile.TemporaryDirectory(prefix="Linux 桌面 ") as tmp:
            root = Path(tmp)
            (root / "scripts").mkdir()
            script = root / "scripts/build-desktop-linux.sh"
            shutil.copyfile(ROOT / "scripts" / script.name, script)
            result = subprocess.run(["bash", script, "sysroot", "arm64"], cwd=root,
                                    env={"PATH": os.environ["PATH"]}, capture_output=True, text=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("DESKTOP_LINUX_VM", result.stderr)
            self.assertEqual(list((root / "target/desktop-linux").iterdir()), [])

    def test_mismatched_guest_architecture_refuses_packaging(self):
        with tempfile.TemporaryDirectory(prefix="Linux guest ") as tmp:
            root = Path(tmp)
            dpkg = root / "dpkg"
            dpkg.write_text('#!/bin/sh\ntest "$1" = --print-architecture && echo arm64\n', encoding="utf-8")
            dpkg.chmod(0o755)
            result = subprocess.run(["bash", ROOT / "scripts/build-desktop-linux-debs.sh",
                                     "x64", "x86_64-unknown-linux-gnu", "amd64", "0.1.0", "unused"],
                                    cwd=root, env={"PATH": str(root) + os.pathsep + os.environ["PATH"]})
            self.assertEqual(result.returncode, 1)
            self.assertEqual(list(root.iterdir()), [dpkg])


if __name__ == "__main__":
    unittest.main()
