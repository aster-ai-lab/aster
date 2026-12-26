"""Prepare an isolated kact VM from the Kylin live ISO and an offline build kit."""
import hashlib
import os
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tempfile

EFI = 2048
DATA = 65536
SECTOR = 512
CAPACITY = 16 * 1024**3
SHA256 = "f888d10de1dc15c740da11fd7416905e0bde0523323528d4ebacde6d3aa0dd68"

KIT = ("start.sh", "build.py", "verify.sh", "verify.py", "k_pty.py",
       "SHA256SUMS", "source.tgz", "compiler-libc.deb", "python.tgz", "revision")


def disk(path, boot, kit):
    if not boot or len(boot) % SECTOR or EFI * SECTOR + len(boot) > DATA * SECTOR:
        raise ValueError("Unexpected EFI image size")
    # The kact Linux driver attaches seed.iso as a read-only virtio disk.
    # The ISO's own GRUB searches for /.disk/info on that second device.
    def part(kind, start, sectors):
        return struct.pack("<B3sB3sII", 0, b"\xfe\xff\xff", kind, b"\xfe\xff\xff", start, sectors)

    with path.open("xb") as handle:
        handle.truncate(CAPACITY)
        handle.seek(446)
        handle.write(part(0xef, EFI, len(boot) // SECTOR))
        handle.write(part(0x83, DATA, CAPACITY // SECTOR - DATA))
        handle.seek(510)
        handle.write(b"\x55\xaa")
        handle.seek(EFI * SECTOR)
        handle.write(boot)
    subprocess.run(["mke2fs", "-q", "-F", "-t", "ext4", "-E", f"offset={DATA*SECTOR},root_owner=999:999",
                    "-b", "4096", "-L", "ASTERBUILD", "-O", "^orphan_file,^metadata_csum_seed",
                    "-d", kit, path, str((CAPACITY - DATA * SECTOR) // 4096)], check=True)


def create(iso, kit, root):
    if {item.name for item in kit.iterdir()} != set(KIT) or any(
        (kit / name).is_symlink() or not (kit / name).is_file() for name in KIT
    ):
        raise ValueError("Expected the K-only offline kit of regular files")
    manifest = (kit / "SHA256SUMS").read_text().splitlines()
    expected = []
    for name in set(KIT) - {"SHA256SUMS"}:
        with (kit / name).open("rb") as stream:
            expected.append(hashlib.file_digest(stream, "sha256").hexdigest() + "  " + name)
    if sorted(manifest) != sorted(expected):
        raise ValueError("Offline kit SHA256SUMS mismatch")
    with iso.open("rb") as source:
        if hashlib.file_digest(source, "sha256").hexdigest() != SHA256:
            raise ValueError("Expected Kylin Desktop V10 SP1 2503 x86_64 20250430")
    if not root.is_dir() or any(root.iterdir()):
        raise FileExistsError("Use a new, empty VM directory")
    vm = root / "krun-amd64"
    if len(os.fsencode(vm / "qmp.sock")) >= 104:
        raise ValueError("VM path too long for a macOS QMP socket")
    vm.mkdir(mode=0o700)
    boot = subprocess.check_output(["tar", "-xOf", iso, "boot/grub/efi.img"])
    with tempfile.TemporaryDirectory(dir=root) as temp:
        raw = Path(temp) / "build.raw"
        disk(raw, boot, kit)
        subprocess.run(["qemu-img", "convert", "-f", "raw", "-O", "qcow2", raw, vm / "disk.qcow2"], check=True)
    shutil.copyfile("/opt/homebrew/share/qemu/edk2-i386-vars.fd", vm / "vars.fd")
    (vm / "seed.iso").symlink_to(iso)
    env = dict(os.environ, KACT_BUILD_DB=str(root / "state.db"))
    subprocess.run(["kact", "vm", "import-root", root], check=True, env=env)
    subprocess.run(["kact", "vm", "start", vm.name], check=True, env=env)
    print("Boot requested. The build result must be checked in the guest.")


if __name__ == "__main__":
    if len(sys.argv) != 4 or not all(sys.argv[1:]):
        sys.exit("Set KYLIN_ISO, KYLIN_KIT and KYLIN_VM_ROOT")
    create(*(Path(arg).resolve(strict=True) for arg in sys.argv[1:]))
