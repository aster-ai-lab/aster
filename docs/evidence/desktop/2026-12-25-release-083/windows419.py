"""Run the scheduled-task protocol test in a disposable native Windows directory."""
import argparse
import hashlib
import io
from pathlib import Path
import subprocess
import sys
import zipfile

ROOT = Path.cwd()
sys.path.insert(0, str(ROOT / "scripts/kact"))
from desktop import verify
from toolchain import sha


RUNNER = """
from pathlib import Path
import hashlib, os, platform, subprocess, sys

if os.name != "nt" or platform.machine().lower() != "amd64":
    raise RuntimeError("Native Windows x64 required")
print(platform.system(), platform.machine(), platform.version(), flush=True)
acp = Path("aster-acp.exe").resolve()
digest = hashlib.sha256(acp.read_bytes()).hexdigest()
if digest != Path("sha256").read_text("ascii"):
    raise RuntimeError("Wrong ACP digest")
stamp = subprocess.check_output([acp, "--build-id"], text=True, timeout=20).strip()
if stamp != Path("stamp").read_text("ascii"):
    raise RuntimeError("Wrong ACP identity")
print("Build", stamp, flush=True)
subprocess.run([sys.executable, "-IBu", "tasks.py", "protocol", "--agent", acp],
               check=True, timeout=480)
"""


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("host", help="Approved Windows SSH host alias")
    host = parser.parse_args().host
    gates = (ROOT / "target/k-ga/gates").read_text("utf-8").splitlines()
    latest = next((g for g in reversed(gates) if g.startswith("083/verify-win-x64 ")), None)
    if latest != "083/verify-win-x64 0":
        raise SystemExit("Waiting for verified Windows x64 ACP")
    directory = ROOT / "target/desktop-acp/win32-x64"
    stamp = verify(directory, "win32-x64")
    agent = directory / "aster-acp.exe"
    if b"draft_scheduled_task" not in agent.read_bytes():
        raise SystemExit("Missing scheduled-task tool in executable")
    payload = io.BytesIO()
    with zipfile.ZipFile(payload, "w", zipfile.ZIP_DEFLATED) as package:
        for name in ("scripts/kact/replay.py", "scripts/kact/toolchain.py", ".kact/products.json"):
            package.write(ROOT / name, name)
        package.write(Path(__file__).with_name("task419.py"), "tasks.py")
        package.write(agent, "aster-acp.exe")
        package.writestr("stamp", stamp)
        package.writestr("sha256", sha(agent))
        package.writestr("run.py", RUNNER)
    data = payload.getvalue()
    command = ("import hashlib,io,sys,tempfile,zipfile,subprocess; "
               "d=sys.stdin.buffer.read(); "
               f"assert hashlib.sha256(d).hexdigest()=='{hashlib.sha256(data).hexdigest()}'; "
               "t=tempfile.TemporaryDirectory(); zipfile.ZipFile(io.BytesIO(d)).extractall(t.name); "
               "rc=subprocess.call([sys.executable,'-IBu','run.py'],cwd=t.name); t.cleanup(); "
               "print('Temporary directory removed'); sys.exit(rc)")
    subprocess.run(["ssh", "-o", "StrictHostKeyChecking=yes", "-o", "BatchMode=yes", "-o",
                    "ConnectTimeout=8", host, 'python -I -c "' + command + '"'],
                   input=data, timeout=900, check=True)


if __name__ == "__main__":
    main()
