"""Cross-build Windows API tests and run them with the matching ACP on a native test host."""
import hashlib
import io
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import zipfile

ROOT = Path(__file__).resolve().parents[4]
sys.path.insert(0, str(ROOT / "scripts/kact"))
import windows_contracts as windows
from desktop import verify
from toolchain import sha

RUNNER = """
from pathlib import Path
import json, os, platform, subprocess, sys
sys.path.insert(0, str(Path("scripts/kact").resolve()))
import replay, windows_probe, toolchain
if os.name != "nt" or platform.machine().lower() != "amd64":
    raise RuntimeError("Requires native Windows x64")
acp = Path("aster-acp.exe").resolve()
stamp = subprocess.check_output([acp, "--build-id"], text=True).strip()
if stamp != Path("stamp").read_text() or toolchain.sha(acp) != Path("sha256").read_text():
    raise RuntimeError("Wrong ACP")
result = replay.probe(acp, True)
print(json.dumps(dict(acp=stamp, sha256=result["sha256"], transport=True)), flush=True)
trial = subprocess.run([sys.executable, "-IBu", "scripts/kact/windows_probe.py", "probe.exe"],
                       input=Path("synthetic.pem").read_bytes(), capture_output=True, timeout=620)
rows = [json.loads(line) for line in trial.stdout.splitlines()]
if [r["case"] for r in rows] != list(windows_probe.CASES):
    raise RuntimeError("Incomplete Windows probe output")
print(json.dumps({r["case"]:r["ok"] for r in rows}))
if trial.returncode or not all(r["ok"] is True for r in rows):
    raise RuntimeError("Windows contracts failed")
"""


def run(host, probe):
    folder = ROOT / "target/desktop-acp/win32-x64"
    stamp = verify(folder, "win32-x64")
    payload = io.BytesIO()
    with tempfile.TemporaryDirectory() as tmp, zipfile.ZipFile(payload, "w", zipfile.ZIP_DEFLATED) as package:
        key, cert = Path(tmp)/"key", Path(tmp)/"cert"
        subprocess.run(["openssl", "req", "-new", "-newkey", "rsa:2048", "-nodes", "-x509", "-days", "1",
                        "-subj", "/CN=127.0.0.1", "-keyout", key, "-out", cert], check=True,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        package.writestr("synthetic.pem", key.read_bytes()+cert.read_bytes())
        for file in ("scripts/kact/windows_probe.py", "scripts/kact/toolchain.py",
                     "scripts/kact/replay.py", ".kact/products.json"):
            package.write(ROOT/file, file)
        package.write(folder/"aster-acp.exe", "aster-acp.exe")
        package.write(probe, "probe.exe")
        package.writestr("stamp", stamp)
        package.writestr("sha256", sha(folder/"aster-acp.exe"))
        package.writestr("run.py", RUNNER)
    data = payload.getvalue()
    command = ("import hashlib,io,sys,tempfile,zipfile,subprocess; "
               "d=sys.stdin.buffer.read(); "
               f"assert hashlib.sha256(d).hexdigest()=='{hashlib.sha256(data).hexdigest()}'; "
               "t=tempfile.TemporaryDirectory(); zipfile.ZipFile(io.BytesIO(d)).extractall(t.name); "
               "rc=subprocess.call([sys.executable,'-IBu','run.py'],cwd=t.name); t.cleanup(); sys.exit(rc)")
    subprocess.run(["ssh","-o","StrictHostKeyChecking=yes","-o","BatchMode=yes","-o","ConnectTimeout=8",
                    host, 'python -I -c "' + command + '"'], input=data, timeout=900, check=True)


if __name__ == "__main__":
    output = Path(sys.argv[2]).resolve()
    output.mkdir(parents=True, exist_ok=True)
    compiler = windows.install()
    sources, digest = windows.source_identity()
    sources[windows.ENTRY] = sha(ROOT/windows.ENTRY)
    lock = windows.build(compiler, sources, "win32-x64", output/"probe.exe")
    print(digest, lock, sha(output/"probe.exe"), flush=True)
    run(sys.argv[1], output/"probe.exe")
    if any(sha(ROOT/p) != v for p,v in sources.items()):
        raise RuntimeError("Windows inputs changed")
