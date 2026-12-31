"""Build the pure-K HTTP/WebSocket host used by the Desktop and ToWork shells."""

from __future__ import annotations

import argparse
import contextlib
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

# macOS may still point python3 at Xcode's Python 3.9.
if __name__ == "__main__" and sys.version_info < (3, 11):
    candidate = next(
        (p for p in ("/opt/homebrew/bin/python3.12", "/opt/homebrew/bin/python3.13",
                     shutil.which("python3.12"), shutil.which("python3.13"), shutil.which("python3.11"))
         if p and os.path.isfile(p)),
        None,
    )
    if not candidate and shutil.which("uv"):
        candidate = subprocess.check_output(["uv", "python", "find", "--offline", ">=3.11"], text=True).strip()
    if not candidate:
        sys.exit("K Desktop Host builds require Python 3.11 or newer on PATH")
    if os.name == "nt":
        sys.exit(subprocess.call([candidate, *sys.argv]))
    os.execv(candidate, [candidate, *sys.argv])

sys.path.insert(0, str(Path(__file__).resolve().parent / "kact"))
from candidate import select_modules
from cross import TRIPLES, compile_for
from quickjs_source import install_quickjs
from kasr import build_kasr
from toolchain import ROOT, TARGET, install


BUILD_ID = "unpaired-k-desktop-development"


def build(target: str) -> Path:
    if target != TARGET and target not in TRIPLES:
        raise SystemExit(f"Unsupported K Desktop Host target: {target}")
    saved_stdout = os.dup(1)
    quiet = os.open(os.devnull, os.O_WRONLY)
    try:
        os.dup2(quiet, 1)
        with contextlib.redirect_stdout(sys.stderr):
            compiler = install()
            if target != TARGET:
                install_quickjs()
    finally:
        os.dup2(saved_stdout, 1)
        os.close(saved_stdout)
        os.close(quiet)
    suffix = ".exe" if target.startswith("win32") else ""
    output = ROOT / "target" / "desktop-host" / target / f"aster-desktop-host{suffix}"
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=output.parent) as temporary:
        candidate = Path(temporary) / output.name
        if target == TARGET:
            subprocess.run(
                [str(compiler), "build", str(ROOT / "k/apps/aster-desktop/main.k"), "-o", str(candidate), "--offline"],
                cwd=ROOT,
                check=True,
                stdout=subprocess.DEVNULL,
            )
            probe = subprocess.check_output([str(candidate), "--build-id"], cwd=ROOT, text=True).strip()
            if probe != BUILD_ID:
                raise RuntimeError(f"unexpected K Desktop Host build id: {probe!r}")
        else:
            isolated = Path(temporary) / "k"
            shutil.copytree(ROOT / "k", isolated, ignore=shutil.ignore_patterns(".git", "target", "verification"))
            select_modules(compiler, isolated, target, bundled=False, cross_link=True)
            compile_for(compiler, isolated / "apps/aster-desktop", target, candidate)
            if not candidate.is_file() or candidate.stat().st_size == 0:
                raise RuntimeError(f"empty cross-built K Desktop Host for {target}")
        build_kasr(compiler, target, output.parent)
        os.replace(candidate, output)
    return output


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("target", help="native desktop target such as darwin-arm64")
    args = parser.parse_args()
    print(build(args.target))


if __name__ == "__main__":
    main()
