"""Offline checks for the Kylin guest media, without touching registered VMs."""
from pathlib import Path
import shutil
import struct
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import kylin_collect
import kylin_vm as vm


class KylinLiveVM(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.kit = self.root / "kit"
        self.kit.mkdir()
        sums = []
        for name in vm.KIT:
            if name != "SHA256SUMS":
                content = ("test fixture " + name).encode()
                (self.kit / name).write_bytes(content)
                sums.append(f"{vm.hashlib.sha256(content).hexdigest()}  {name}\n")
        (self.kit / "SHA256SUMS").write_text("".join(sums))
        self.iso = self.root / "invalid.iso"
        self.iso.write_bytes(b"wrong image")
        self.output = self.root / "vm"
        self.output.mkdir()

    def test_input_boundary(self):
        with self.assertRaisesRegex(ValueError, "2503"):
            vm.create(self.iso, self.kit, self.output)
        extra = self.kit / "extra"
        extra.write_text("unexpected")
        with self.assertRaisesRegex(ValueError, "kit"):
            vm.create(self.iso, self.kit, self.output)
        extra.unlink()
        script = self.kit / "start.sh"
        script.unlink()
        with self.assertRaisesRegex(ValueError, "kit"):
            vm.create(self.iso, self.kit, self.output)
        script.symlink_to(self.iso)
        with self.assertRaisesRegex(ValueError, "kit"):
            vm.create(self.iso, self.kit, self.output)
        self.assertEqual(list(self.output.iterdir()), [])

    def test_rejects_changed_kit(self):
        (self.kit / "source.tgz").write_bytes(b"changed")
        with self.assertRaisesRegex(ValueError, "SHA256SUMS"):
            vm.create(self.iso, self.kit, self.output)
        self.assertFalse(list(self.output.iterdir()))

    def test_never_reuses_a_vm_directory(self):
        other = self.output / "state.db"
        other.write_bytes(b"original")
        with patch.object(vm, "SHA256", vm.hashlib.sha256(self.iso.read_bytes()).hexdigest()):
            with self.assertRaises(FileExistsError):
                vm.create(self.iso, self.kit, self.output)
        self.assertEqual(other.read_bytes(), b"original")

    def test_no_readback_from_active_vm(self):
        vm_dir = self.output / "krun-amd64"
        vm_dir.mkdir()
        for marker in ("qemu.pid", "qmp.sock"):
            (vm_dir / marker).touch()
            with self.assertRaisesRegex(RuntimeError, "shut down"):
                kylin_collect.collect(self.output, self.kit)
            (vm_dir / marker).unlink()

    def test_missing_or_unverified_results(self):
        with self.assertRaisesRegex(ValueError, "Missing"):
            kylin_collect.check_results(self.output, self.kit)
        for name in kylin_collect.FILES | {"SHA256SUMS"}:
            (self.output / name).touch()
        with self.assertRaisesRegex(ValueError, "checksum"):
            kylin_collect.check_results(self.output, self.kit)

    def test_reject_invalid_boot_before_creating_disk(self):
        path = self.root / "test.raw"
        for boot in (b"", b"bad", bytes(vm.DATA * vm.SECTOR)):
            with self.assertRaises(ValueError):
                vm.disk(path, boot, self.kit)
            self.assertFalse(path.exists())

    @unittest.skipUnless(shutil.which("mke2fs") and shutil.which("debugfs"), "needs e2fsprogs")
    def test_efi_and_ext4_readback(self):
        raw = self.root / "test.raw"
        boot = b"efi " * 256
        with patch.object(vm, "CAPACITY", 96 * 1024**2):
            vm.disk(raw, boot, self.kit)
        with raw.open("rb") as f:
            sector = f.read(512)
            self.assertEqual(sector[510:], b"\x55\xaa")
            efi, count = struct.unpack_from("<II", sector, 454)
            self.assertEqual(sector[450], 0xef)
            f.seek(efi * 512)
            self.assertEqual(f.read(count * 512), boot)
            data, blocks = struct.unpack_from("<II", sector, 470)
            self.assertEqual(sector[466], 0x83)
            self.assertGreaterEqual(data, efi + count)
            self.assertEqual((data + blocks) * 512, raw.stat().st_size)
        fs = f"{raw}?offset={data * 512}"
        owner = subprocess.check_output(["debugfs", "-R", "stat /", fs])
        self.assertRegex(owner, rb"User:\s+999\s+Group:\s+999")
        output = subprocess.check_output(["debugfs", "-R", "cat /start.sh", fs])
        self.assertEqual(output, b"test fixture start.sh")


if __name__ == "__main__":
    unittest.main()
