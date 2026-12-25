"""Build the configured CLI distribution matrix serially and rehearse local readback."""
import argparse
import json
from contextlib import contextmanager
import os
from pathlib import Path
import re
import shutil
import subprocess
import traceback

from candidate import dump, output, source_identity
from cli_pair import build_pair
from linux_archive import archive_tools
from stage_cli import SPECIFICATION, checked, package, stage, validate_pair
from toolchain import ROOT, sha


def identity():
    return dict(head=output("git", "rev-parse", "HEAD"), digest=source_identity()[1])


def space():
    policy = (ROOT/".kact/build.kcl").read_text()
    minimum = int(re.search(r"(?m)^\s*min_free_disk_gb\s*=\s*(\d+)\s*$", policy)[1])
    checked(shutil.disk_usage(ROOT).free >= minimum * 1024**3, f"CLI build requires {minimum} GiB free")


# Both Linux x86_64 builds bundle this same static musl executable.
RG_X64 = "0ba0eb29936b942e281d2745cd0cfff2c7e1eca84c165f01ee2666f238e56399"


@contextmanager
def local_rg(target, pair):
    source = os.environ.get("ASTER_K_RG_LINUX_X64")
    if not source or target not in ("linux-x64", "linux-x64-musl"):
        yield
        return
    keys = ("GROK_TOOLS_BUNDLE_RG_PATH", "GROK_SHELL_BUNDLE_RG_PATH")
    for name in ("aster-tools", "aster-shell"):
        script = ROOT/"crates/terminal/crates/codegen"/name/"build.rs"
        checked('const RG_VER: &str = "15.0.0";' in script.read_text(), "Update ripgrep pin for this CLI")
    checked(not any(os.environ.get(k) for k in keys), "Conflicting ripgrep overrides")
    path = pair/"rg-15.0.0-x86_64-unknown-linux-musl.bin"
    with Path(source).open("rb") as src, path.open("xb") as dest:
        shutil.copyfileobj(src, dest)
    checked(sha(path) == RG_X64, "Linux x64 ripgrep digest mismatch")
    previous = {key: os.environ.get(key) for key in keys}
    os.environ.update(dict.fromkeys(keys, str(path.resolve())))
    try:
        print(target, "pinned Linux ripgrep", RG_X64, flush=True)
        yield
        checked(sha(path) == RG_X64, "Linux x64 ripgrep changed during build")
    finally:
        for key, value in previous.items():
            if value is None:
                os.environ.pop(key, None)
            else:
                os.environ[key] = value


def prepare(target, out, existing, digest):
    if existing is None:
        pair = out/"pairs"/target
        pair.mkdir(mode=0o700, parents=True)
        with archive_tools(target), local_rg(target, pair):
            build_pair(pair, ROOT/"target/k-cli-cargo", "release-dist", target, distribution=True)
    else:
        pair = existing
    receipt, pin, _ = validate_pair(pair)
    checked(receipt["target"] == target and receipt["profile"] == "release-dist" and pin == digest,
            "Unexpected target, build profile or K sources")
    package(pair, out/"archives"/target)
    return pair


def run(out, previous):
    before = identity()
    out.mkdir(mode=0o700, parents=True)
    results = {}
    pairs = {}
    record = dict(schema="aster.k.cli-matrix.v1", source=before, targets=results, release_eligible=False)
    targets = SPECIFICATION["targets"]
    for target in targets:
        checked(identity() == before, "Source set changed during matrix build")
        space()
        existing = previous/"pairs"/target if previous else None
        if existing and not (existing/"pair.json").is_file():
            existing = None
        print(target, "validate and repackage" if existing else "build", flush=True)
        try:
            if existing:
                checked(json.loads((existing/"cli-input.json").read_bytes())["bundled_embedding"] is False,
                        "Matrix reuse requires an external-embedding distribution pair")
            pairs[target] = prepare(target, out, existing, before["digest"])
            results[target] = dict(ok=True, reused=existing is not None)
        except (OSError, ValueError, KeyError, subprocess.SubprocessError) as exc:
            traceback.print_exc()
            results[target] = dict(ok=False, failure=type(exc).__name__)
        dump(out/"matrix.json", record)
    checked(all(t["ok"] for t in results.values()), "Incomplete CLI matrix")
    checked(identity() == before, "Source set changed before staging")
    for pair in pairs.values():
        validate_pair(pair)
    pending = [t for t in targets if not json.loads((out/"archives"/t/"receipt.json").read_bytes())["runtime"]["runner"]["native"]]
    if pending:
        record["native_required"] = pending
        dump(out/"matrix.json", record)
        raise ValueError("Unpublished archives require native qualification: " + ", ".join(pending))
    stage([out/"archives"/t for t in targets], out/"rehearsal")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--previous", default="")
    args = parser.parse_args()
    run(args.out.resolve(), Path(args.previous).resolve(strict=True) if args.previous else None)
