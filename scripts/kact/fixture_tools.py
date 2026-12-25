"""Link isolated comparison helpers using Cargo's existing test dependency pins.

No generated program in this directory is a shipped agent or launcher.
"""
import argparse
from pathlib import Path
import subprocess

from candidate import dump, output
from contracts import rust_options
from live_tui import build_observer
from toolchain import ROOT, EXE, sha


def prepare(acp, tui, out):
    apath, tpath = acp.resolve(strict=True), tui.resolve(strict=True)
    out = out.resolve()
    out.mkdir(mode=0o700, parents=True)
    receipt = dict(schema="aster.k.fixtures.v1", acp_anchor=sha(apath), tui_anchor=sha(tpath),
                   rustc=output("rustc", "--version"), helpers={}, release_eligible=False)
    opts = rust_options(apath)
    opts.remove("--test")
    specs = {
        "fixture": "k/verification/data/reference.rs",
        "publisher": "k/verification/plugin/reference.rs",
        "helper": "crates/code/core/examples/acl_env_config.rs",
        "viewport": "k/verification/tui/viewport.rs",
    }
    for label, source in specs.items():
        binary = out / (label+EXE)
        pin = sha(ROOT/source)
        if label == "viewport":
            build_observer(tpath, binary)
        else:
            extra = []
            if label == "helper" and not any(x.startswith("libc=") for x in opts):
                # Only the CLI directly depends on libc. Use its fingerprint
                # instead of guessing which copy of the library Cargo linked.
                linked = rust_options(tpath, "aster", dependencies={"libc"})
                libc, = (arg for arg in linked if arg.startswith("libc="))
                extra = ["--extern", libc]
            subprocess.run([*opts, *extra, ROOT/source, "-o", binary], cwd=ROOT, check=True)
        if sha(ROOT/source) != pin:
            raise ValueError("Test helper changed during linking")
        receipt["helpers"][label] = dict(file=binary.name, source=source, input_sha256=pin, sha256=sha(binary))
    if sha(apath) != receipt["acp_anchor"] or sha(tpath) != receipt["tui_anchor"]:
        raise ValueError("Cargo test inputs changed")
    dump(out/"receipt.json", receipt)
    print("Verified fixture tools", out)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--acp", type=Path, required=True)
    parser.add_argument("--tui", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    prepare(args.acp, args.tui, args.out)
