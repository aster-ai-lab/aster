"""Install the locked K release in the selected cache (default target/k-toolchain)."""
import hashlib
import json
import os
import platform
import re
import shutil
import subprocess
import tempfile
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
CONFIG = ROOT / ".kact"
SPEC = json.loads((CONFIG / "products.json").read_text("utf-8"))
VERSION = SPEC["klang"]
SYSTEM = {"Darwin": "darwin", "Windows": "win32", "Linux": "linux"}[platform.system()]
ARCH = {"x86_64": "x64", "amd64": "x64", "aarch64": "arm64", "arm64": "arm64"}[platform.machine().lower()]
TARGET = f"{SYSTEM}-{ARCH}"
EXE = ".exe" if SYSTEM == "win32" else ""
STORE = Path(os.environ.get("KACT_TOOLCHAIN_STORE", ROOT / "target" / "k-toolchain"))


def engine_version(lock=ROOT / "k/k.lock"):
    """Read the project version from the compiler-verified KLOCK v1 manifest."""
    lines = lock.read_text(encoding="utf-8").splitlines()
    projects = [line.split("\t") for line in lines if line.startswith("project\t")]
    if (lines[:1] != ["KLOCK\t1"] or len(projects) != 1 or len(projects[0]) != 5
            or projects[0][1:3] != ["aster_acp", "."]
            or not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", projects[0][3])
            or not re.fullmatch(r"[0-9a-f]{64}", projects[0][4])):
        raise ValueError("Expected a single locked aster_acp project")
    return projects[0][3]


def sha(path):
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def install(*, rc=False):
    version = SPEC["klang-rc"] if rc else VERSION
    os_name = {"win32": "windows", "darwin": "macos", "linux": "linux"}[SYSTEM]
    flavor = ("-core" if rc else "-cloud") if TARGET == "linux-arm64" else ""
    name = f"klang-v{version}-{os_name}-{ARCH}{flavor}"
    archive = name + (".zip" if EXE else ".tar.gz")
    lock = CONFIG / f"klang-v{version}.sha256"
    pins = {file: digest for digest, file in (line.split() for line in lock.read_text().splitlines())}
    if archive not in pins:
        raise SystemExit(f"No locked K compiler for {TARGET}")
    STORE.mkdir(parents=True, exist_ok=True)
    cache = STORE / archive
    with tempfile.TemporaryDirectory(dir=STORE) as temp:
        if not cache.exists():
            download = Path(temp) / archive
            url = f"https://github.com/kense-labs/klang/releases/download/v{version}/{archive}"
            with urllib.request.urlopen(url, timeout=120) as response, download.open("wb") as output:
                shutil.copyfileobj(response, output)
            if sha(download) != pins[archive]:
                raise SystemExit("K download checksum mismatch")
            download.replace(cache)
        if sha(cache) != pins[archive]:
            raise SystemExit(f"K toolchain checksum mismatch: {cache}")
        shutil.unpack_archive(str(cache), temp)
        compiler = next(Path(temp).rglob("k" + EXE))
        destination = STORE / (name + "-verified")
        if not destination.exists():
            compiler.parent.rename(destination)
        elif sha(compiler) != sha(destination / compiler.name):
            raise SystemExit("Cached K compiler differs from pinned archive")
    from quickjs_source import install_quickjs
    install_quickjs()
    binary = destination / compiler.name
    subprocess.run([binary, "--version"], check=True)
    return binary


if __name__ == "__main__":
    print(install())
