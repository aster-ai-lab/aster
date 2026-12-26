"""Read a stopped Kylin guest's verification results and recheck the package."""
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import tempfile

import cli_archive
from kylin_vm import DATA, SECTOR
from toolchain import sha

PACKAGE = "aster-k-kylin-2503-x86_64.tar.gz"
FILES = {"system.txt", "inputs.sha256", "compile.log", "gcc.log", "pair.json", "cli-input.json",
         "agent.json", "client.lock", "checks.json", "glibc.txt", "install.log", "pty.json", PACKAGE}


def check_results(folder, kit):
    if {p.name for p in folder.iterdir()} != FILES | {"SHA256SUMS"} or any(
            p.is_symlink() or not p.is_file() for p in folder.iterdir()):
        raise ValueError("Missing or unexpected guest results")
    sums = sorted((folder / "SHA256SUMS").read_text().splitlines())
    if sums != sorted(f"{sha(folder / name)}  {name}" for name in FILES):
        raise ValueError("Guest output checksum mismatch")
    if (folder / "inputs.sha256").read_bytes() != (kit / "SHA256SUMS").read_bytes():
        raise ValueError("Guest did not use the requested kit")
    if not (folder / "system.txt").read_text().startswith("dist_id=Kylin-Desktop-V10-SP1-2503-Release-20250430-X86_64-"):
        raise ValueError("Unexpected Kylin guest")
    pair, pty, checks, inputs = [json.loads((folder / name).read_text())
                                for name in ("pair.json", "pty.json", "checks.json", "cli-input.json")]
    pin = hashlib.sha256(json.dumps(inputs, sort_keys=True).encode()).hexdigest()
    stamp = f"aster-cli-pair-v1:{pin[:40]}:x86_64-unknown-linux-gnu"
    if (pair["target"] != "linux-x64" or pair["release_eligible"] is not False
            or sha(folder / "cli-input.json") != pair["input_sha256"]
            or sha(folder / "client.lock") != inputs["client_lock_sha256"]
            or pair["build_id"] != stamp or pty["buildId"] != stamp
            or pty["sha256"] != pair["binaries"] or pty["status"] != "PASS"
            or not checks["runtime"]["runner"]["native"]):
        raise ValueError("Invalid native K verification record")
    archive = cli_archive.inspect(folder / PACKAGE, "linux-x64", stamp, pair["binaries"])
    if archive != checks["archive"]:
        raise ValueError("Installed archive differs from the exported package")


def collect(root, kit, guest="/"):
    vm = root / "krun-amd64"
    if (vm / "qmp.sock").exists() or (vm / "qemu.pid").exists():
        raise RuntimeError("Wait for the Kylin VM to shut down")
    disk = vm / "disk.qcow2"
    dest = root / "results"
    if dest.exists():
        raise FileExistsError(dest)
    subprocess.run(["qemu-img", "check", "-f", "qcow2", disk], check=True)
    with tempfile.TemporaryDirectory(dir=root) as tmp:
        raw = Path(tmp) / "image.raw"
        subprocess.run(["qemu-img", "convert", "-f", "qcow2", "-O", "raw", disk, raw], check=True)
        fs = f"{raw}?offset={DATA * SECTOR}"
        # Read only the expected files. Recursive dumps try to apply the live
        # user's uid to the host files, which would require elevated privileges.
        folder = Path(tmp) / "results"
        folder.mkdir()
        commands = [f"dump {guest}run.log run.log"]
        commands.extend(f"dump {guest}k-work/results/{name} results/{name}"
                        for name in sorted(FILES | {"SHA256SUMS"}))
        subprocess.run(["debugfs", "-f", "-", fs], cwd=tmp, check=True, text=True,
                       input="\n".join(commands) + "\n", stdout=subprocess.DEVNULL)
        log = Path(tmp) / "run.log"
        if not log.exists():
            raise ValueError("Missing guest log")
        log.rename(root / "guest.log")
        if not (root / "guest.log").read_text().rstrip().endswith("PASS Kylin native K pair"):
            raise ValueError(f"Guest did not finish verification. See {root / 'guest.log'}")
        check_results(folder, kit)
        folder.rename(dest)
    print("Verified native K package", dest / PACKAGE)


if __name__ == "__main__":
    collect(*(Path(p).resolve(strict=True) for p in sys.argv[1:]))
