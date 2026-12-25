"""Build the bundled K companion or revalidate it before desktop packaging."""

import argparse
import os
from pathlib import Path
import shutil
import subprocess
import sys

# As in kact/local.py, Xcode's Python 3.9 lacks tomllib.
if __name__ == "__main__" and sys.version_info < (3, 11):
    if not shutil.which("uv"):
        sys.exit("K builds require Python 3.11 or newer on PATH")
    python = subprocess.check_output(["uv", "python", "find", "--offline", ">=3.11"], text=True).strip()
    if os.name == "nt":
        sys.exit(subprocess.call([python, *sys.argv]))
    os.execv(python, [python, *sys.argv])

sys.path.insert(0, str(Path(__file__).resolve().parent / "kact"))
from candidate import build, dump
from cli_archive import TARGETS
from cli_pair import prepare
from pair_runtime import checked
from desktop import verify
from stage_cli import read
from stage_desktop import companion
from toolchain import ROOT, TARGET, sha


def build_companion(directory, platform):
    directory.mkdir(parents=True, exist_ok=True)
    inputs = prepare(directory, platform, bundled=True)
    binary, info = build(directory, None if platform == TARGET else platform, pair_inputs=inputs)
    dump(directory / "agent.json", dict(agent="K", target=platform, build_id=info["build_id"],
                                        sha256=sha(binary), release_eligible=False))
    verify(directory, platform)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("target", choices=[t for t in TARGETS if not t.endswith("-musl")])
    action = parser.add_mutually_exclusive_group()
    action.add_argument("--verify", action="store_true")
    action.add_argument("--pair", type=Path)
    args = parser.parse_args()
    directory = ROOT / "target/desktop-acp" / args.target
    if args.pair:
        pair = args.pair.resolve(strict=True)
        checked(read(pair / "cli-input.json")["bundled_embedding"] is True,
                "Desktop requires bundled embeddings")
        print(companion(pair, args.target)[0])
    elif args.verify:
        print(verify(directory, args.target))
    else:
        build_companion(directory, args.target)


if __name__ == "__main__":
    main()
