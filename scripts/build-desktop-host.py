"""Build the pure-K HTTP/WebSocket host used by the Desktop and ToWork shells."""

from __future__ import annotations

import argparse
import contextlib
import os
from pathlib import Path
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parent / "kact"))
from toolchain import ROOT, TARGET, install


BUILD_ID = "unpaired-k-desktop-development"


def build(target: str) -> Path:
    if target != TARGET:
        raise SystemExit(f"K Desktop Host requires a native compiler target {TARGET}, got {target}")
    saved_stdout = os.dup(1)
    quiet = os.open(os.devnull, os.O_WRONLY)
    try:
        os.dup2(quiet, 1)
        with contextlib.redirect_stdout(sys.stderr):
            compiler = install()
    finally:
        os.dup2(saved_stdout, 1)
        os.close(saved_stdout)
        os.close(quiet)
    suffix = ".exe" if target.startswith("win32") else ""
    output = ROOT / "target" / "desktop-host" / target / f"aster-desktop-host{suffix}"
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=output.parent) as temporary:
        candidate = Path(temporary) / output.name
        subprocess.run(
            [str(compiler), "build", str(ROOT / "k/apps/aster-desktop/main.k"), "-o", str(candidate), "--offline"],
            cwd=ROOT,
            check=True,
            stdout=subprocess.DEVNULL,
        )
        probe = subprocess.check_output([str(candidate), "--build-id"], cwd=ROOT, text=True).strip()
        if probe != BUILD_ID:
            raise RuntimeError(f"unexpected K Desktop Host build id: {probe!r}")
        os.replace(candidate, output)
    return output


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("target", help="native desktop target such as darwin-arm64")
    args = parser.parse_args()
    print(build(args.target))


if __name__ == "__main__":
    main()
