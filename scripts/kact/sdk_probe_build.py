"""Preserve both SDK probes and their input hashes for paired local experiments."""
import argparse
from pathlib import Path

from candidate import dump
import sdk_live
from toolchain import sha


def build(anchor, out):
    out.mkdir(mode=0o700, parents=True)
    work = out/"work"
    work.mkdir()
    binaries, inputs = sdk_live.build(anchor.resolve(strict=True), out, work)
    assert all(sha(binary) == inputs["binaries"][arm] for arm, binary in binaries.items())
    dump(out/"build.json", dict(inputs, sdk_runner=sha(Path(sdk_live.__file__)),
         builder=sha(Path(__file__)), release_eligible=False))
    print(inputs["k_sources"], inputs["binaries"])


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("anchor", type=Path)
    parser.add_argument("out", type=Path)
    args = parser.parse_args()
    build(args.anchor, args.out.resolve())
