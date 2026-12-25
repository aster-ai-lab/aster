"""Exercise the K Windows API bindings with the same probes on Wine and Windows."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

from candidate import dump, output, select_modules, source_identity
from cross import TRIPLES
from toolchain import install, ROOT, sha, SPEC, TARGET
from windows_probe import CASES


PROBE = Path(__file__).with_name("windows_probe.py").resolve()
ENTRY = "k/verification/windows/main.k"


def build(compiler, files, target, exe):
    with tempfile.TemporaryDirectory(dir=exe.parent) as isolated:
        for name, checksum in files.items():
            if not name.startswith("k/"):
                continue
            path = Path(isolated) / name
            path.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(ROOT / name, path)
            if sha(path) != checksum:
                raise ValueError("Changed probe input")
        project = Path(isolated) / "k"
        entry = Path(isolated) / ENTRY
        lock = select_modules(compiler, project, target, False)
        if os.name == "nt":
            subprocess.run([compiler, "build", entry, "--offline", "-o", exe], cwd=project, check=True)
        else:
            if output("zig", "version") != SPEC["zig"]:
                raise ValueError("Unpinned Zig version")
            subprocess.run([compiler, "--emit-runtime", "runtime.c"], cwd=entry.parent, check=True)
            subprocess.run([compiler, "-o", "probe.c", "main.k"], cwd=entry.parent, check=True)
            subprocess.run(["zig", "cc", "-target", TRIPLES[target], "-O2", "-fno-sanitize=undefined",
                            "probe.c", "runtime.c", "-o", exe, "-lm", "-pthread", "-lws2_32", "-lwinhttp",
                            "-lsecur32", "-lbcrypt", "-lcrypt32", "-ladvapi32", "-liphlpapi"], cwd=entry.parent, check=True)
    return lock


def main():
    compiler = install()
    subprocess.run([compiler, "lock", "--locked", "--offline"], cwd=ROOT / "k", check=True)
    files, digest = source_identity()
    files[ENTRY] = sha(ROOT / ENTRY)
    native = os.name == "nt"
    target = TARGET if native else "win32-x64"
    out = Path(tempfile.mkdtemp(dir=ROOT / "target", prefix="k-windows-"))
    print("Windows API evidence", out, flush=True)
    exe = out / "probe.exe"
    lock = build(compiler, files, target, exe)
    spec = dict(schema="aster.k.windows-api.v1", native_windows=native, target=target, source=digest,
                lock=lock, compiler=sha(compiler), binary=sha(exe), test=files[ENTRY], runner=sha(PROBE),
                build=sha(Path(__file__)), cases=list(CASES), live=False, release_eligible=False)
    if native:
        command = [sys.executable, "-IBu", PROBE, exe]
    else:
        from linux_runtime import wine_image, WINE
        spec.update(wine=wine_image(), recipe=sha(WINE), zig=SPEC["zig"])
        command = ["docker", "run", "-i", "--rm", "--platform", "linux/amd64", "--network", "none",
                   "--read-only", "--cap-drop", "ALL", "--security-opt=no-new-privileges", "--pids-limit=224",
                   "--memory=2g", "--tmpfs", "/tmp:rw,nosuid,nodev,size=1400m,uid=65534,gid=65534,mode=0700",
                   "--mount", f"type=bind,src={exe},dst=/opt/transport.exe,readonly",
                   "--mount", f"type=bind,src={PROBE},dst=/opt/probe.py,readonly",
                   spec["wine"], "python3", "-IBu", "/opt/probe.py", "/opt/transport.exe"]
    manifest, raw = out / "manifest.json", out / "trials.jsonl"
    dump(manifest, spec)
    with raw.open("xb") as handle, tempfile.TemporaryDirectory() as directory:
        # Generate only a one-off, untrusted fixture identity. No root is installed.
        key, cert = Path(directory) / "key.pem", Path(directory) / "cert.pem"
        subprocess.run(["openssl", "req", "-new", "-newkey", "rsa:2048", "-nodes", "-x509", "-days", "1",
                        "-subj", "/CN=127.0.0.1", "-keyout", key, "-out", cert], check=True,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        result = subprocess.run(command, stdout=handle, input=key.read_bytes() + cert.read_bytes(), timeout=620)
    rows = [json.loads(line) for line in raw.read_text().splitlines()]
    if ([r["case"] for r in rows] != list(CASES) or sha(exe) != spec["binary"]
            or sha(PROBE) != spec["runner"] or json.loads(manifest.read_text()) != spec
            or any(sha(ROOT / k) != v for k, v in files.items())):
        raise ValueError("Incomplete or changed Windows contract inputs")
    failed = [r["case"] for r in rows if r.get("ok") is not True]
    dump(out / "report.json", dict(manifest=sha(manifest), trials=sha(raw), total=len(rows), failed=failed,
                                   passed=len(rows) - len(failed), native_windows=native, release_eligible=False))
    print("Passed", len(rows) - len(failed), "of", len(rows), "native_windows", native, "failed", failed)
    if result.returncode or failed:
        raise SystemExit(1)


if __name__ == "__main__":
    main()
