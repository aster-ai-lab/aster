"""Fetch Linux build libraries concurrently and validate against Debian's signed package index."""

import concurrent.futures
import hashlib
import os
from pathlib import Path
import subprocess
import sys
import tempfile

root = Path(sys.argv[1])
archives = root / "archives"
archives.mkdir(exist_ok=True)
mirror = os.environ.get("DEBIAN_MIRROR", "https://deb.debian.org")


def fetch(record):
    info = dict(line.split(": ", 1) for line in record.splitlines()
                if line.startswith(("Filename: ", "SHA256: ")))
    name = info["Filename"]
    if not name.startswith("pool/") or not name.endswith(".deb") or ".." in Path(name).parts:
        raise ValueError(name)
    dest = archives / Path(name).name
    if dest.exists() and hashlib.sha256(dest.read_bytes()).hexdigest() == info["SHA256"]:
        return dest
    repo = "debian-security" if name.startswith("pool/updates/") else "debian"
    for host in dict.fromkeys([mirror, "https://deb.debian.org"]):
        with tempfile.NamedTemporaryFile(dir=archives, delete=False) as tmp:
            path = Path(tmp.name)
        try:
            result = subprocess.run(["curl", "-fsSL", "--retry", "1", "--max-time", "180",
                                     "-o", path, f"{host}/{repo}/{name}"])
            if result.returncode == 0 and hashlib.sha256(path.read_bytes()).hexdigest() == info["SHA256"]:
                path.replace(dest)
                return dest
        finally:
            path.unlink(missing_ok=True)
    raise RuntimeError(f"Could not fetch verified Debian package {name}")


records = (root / "records").read_text(encoding="utf-8").strip().split("\n\n")
with concurrent.futures.ThreadPoolExecutor(max_workers=10) as pool:
    verified = set(pool.map(fetch, records))
if verified != set(archives.glob("*.deb")):
    raise SystemExit("Unexpected package in Linux sysroot cache")
print(f"Verified {len(records)} Debian packages")
