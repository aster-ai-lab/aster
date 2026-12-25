"""Use existing Linux test guests, each with a private disposable data directory."""
import datetime
import io
import json
from pathlib import Path
import re
import subprocess
import sys
import tarfile
import tempfile

ROOT = Path.cwd()
sys.path.insert(0, str(ROOT / "scripts/kact"))
from desktop import verify
from toolchain import sha


GUEST = """
import json, os, platform, subprocess, sys
from pathlib import Path
sys.path.insert(0, str(Path("scripts/kact").resolve()))
import replay, toolchain

manifest = json.loads(Path("agent.json").read_bytes())
binary = Path("aster-acp").resolve()
host_arch = {"linux-arm64":"aarch64","linux-x64":"x86_64"}[manifest["target"]]
if platform.system() != "Linux" or platform.machine() != host_arch or os.getuid() == 0:
    raise RuntimeError("Wrong host")
print(platform.system(), platform.machine(), platform.release(), platform.libc_ver(), os.getuid(), flush=True)
if toolchain.sha(binary) != manifest["sha256"]:
    raise RuntimeError("Unexpected digest")
stamp = subprocess.check_output([binary, "--build-id"], text=True, timeout=90).strip()
if stamp != manifest["build_id"]:
    raise RuntimeError("Build identity mismatch")
print("BUILD_ID", stamp, flush=True)
print("ACP_SHA", manifest["sha256"], flush=True)
report = replay.probe(binary, True, ("--desktop-catalog", "--configured-models-only"))
if report["sha256"] != manifest["sha256"]:
    raise RuntimeError("Binary changed")
print("PROTOCOL_RESULT", json.dumps(report["contract"]), flush=True)
print("one stream; errors -32700, -32601, -32602; clean EOF", flush=True)
"""


def run(arch):
    target = "linux-" + arch
    config = ROOT / "target/desktop-linux/vms/ssh_config"
    binary_dir = ROOT / "target/desktop-acp" / target
    if "083/linux-acp-" + arch + " 0" not in (ROOT / "target/k-ga/gates").read_text().splitlines():
        raise RuntimeError("Target build incomplete")
    stamp = verify(binary_dir, target)
    inputs = json.loads((binary_dir / "cli-input.json").read_bytes())
    if len(inputs["k_sources"]) != 293 or inputs["k_digest"] != "487f78361afea1816731afad7359ef162cfd0e8cd3aa6b7a24b8fcb73d4d1c03":
        raise RuntimeError("K source identity differs from V5")
    print("Verified", arch, stamp, len(inputs["k_sources"]), inputs["k_digest"], flush=True)
    ssh = ["ssh", "-F", config, "-o", "BatchMode=yes", arch]
    with tempfile.TemporaryDirectory(dir=ROOT / "target") as temp:
        archive = Path(temp) / "payload.tar.gz"
        with tarfile.open(archive, "w:gz", compresslevel=1) as package:
            for name in (".kact/products.json", "scripts/kact/toolchain.py", "scripts/kact/replay.py"):
                package.add(ROOT / name, arcname=name)
            for name in ("agent.json", "aster-acp"):
                package.add(binary_dir / name, arcname=name)
            data = GUEST.encode()
            info = tarfile.TarInfo("run.py")
            info.size = len(data)
            package.addfile(info, io.BytesIO(data))
        remote = subprocess.check_output([*ssh, "mktemp -d /tmp/k-acp-probe.XXXXXXXX"], timeout=180, text=True).strip()
        if not re.fullmatch(r"/tmp/k-acp-probe\.[a-zA-Z0-9]{8}", remote):
            raise RuntimeError("Expected private guest directory")
        print("Temporary directory ready", flush=True)
        try:
            subprocess.run(["scp", "-q", "-F", config, "-o", "BatchMode=yes", archive,
                            arch + ":" + remote + "/"], timeout=580, check=True)
            print("Transfer complete", archive.stat().st_size, flush=True)
            command = (f"cd {remote} && export HOME=$PWD TMPDIR=$PWD && "
                       f"echo {sha(archive)}'  payload.tar.gz' | sha256sum -c - && "
                       "tar -xzf payload.tar.gz && python3 -IBu run.py")
            subprocess.run([*ssh, command], timeout=540, check=True)
        finally:
            subprocess.run([*ssh, f"rm -rf -- {remote} && test ! -e {remote}"], timeout=160, check=True)
            print("Temporary guest data removed", flush=True)
    print("PROBE_PASSED", arch, datetime.datetime.now(datetime.timezone.utc), flush=True)


if __name__ == "__main__":
    if len(sys.argv) != 2 or sys.argv[1] not in ("arm64", "x64"):
        raise SystemExit("Use arm64 or x64")
    print("Started", sys.argv[1], datetime.datetime.now(datetime.timezone.utc), flush=True)
    run(sys.argv[1])
