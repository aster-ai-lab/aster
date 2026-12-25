"""Exercise both ACP companions inside independent development copies of a macOS bundle."""
import os
import re
import shutil
import subprocess
import tempfile
from pathlib import Path

from candidate import checked_notice, dump, output
from cli_archive import binaries
from pair_runtime import checked
from stage_cli import read, verify_source
from replay import probe
from toolchain import ROOT, SPEC, TARGET, sha


def verify(directory, platform):
    record = read(directory / "agent.json")
    stamp = record["build_id"]
    checked(record["target"] == platform and record["agent"] == "K"
            and record["release_eligible"] is False, "Unexpected desktop ACP provenance")
    checked(read(directory / "cli-input.json")["bundled_embedding"] is True,
            "Desktop requires bundled embeddings")
    verify_source(directory, platform, stamp)
    binary = directory / binaries(platform)[1]
    checked(not binary.is_symlink() and binary.is_file() and sha(binary) == record["sha256"],
            "Changed desktop ACP executable")
    checked_notice(binary)
    checked(stamp.encode("ascii") in binary.read_bytes(), "Missing desktop ACP build identity")
    return stamp


def rust_baseline(path, expected):
    checked(not path.is_symlink() and path.is_file() and sha(path) == expected,
            "Expected the separately pinned Rust ACP")
    # Both backends use the same CLI pair stamp. A K companion must not
    # pass as the reference even when its own digest is supplied.
    notice = ROOT / "k/third_party/klang-NOTICE"
    checked(sha(notice) == SPEC["klang-runtime"]["notices"]["k/third_party/klang-NOTICE"]
            and notice.read_bytes() not in path.read_bytes(), "K executable cannot be a Rust reference")
    checked(re.fullmatch(r"aster-cli-pair-v1:[0-9a-f]{40}:aarch64-apple-darwin", output(path, "--build-id")),
            "Expected Apple Silicon Rust ACP pair")
    return path


def main():
    if TARGET != "darwin-arm64":
        raise SystemExit("This Desktop packaging probe requires Apple Silicon")
    original = ROOT / "apps/desktop/target/release/bundle/macos/Aster.app"
    if not original.is_dir():
        raise SystemExit("Build the macOS Desktop app first using scripts/build-desktop-macos.sh")
    baseline = rust_baseline(Path(os.environ["ASTER_K_BASELINE"]), os.environ["ASTER_K_BASELINE_SHA256"])
    directory = ROOT / "target/desktop-acp" / TARGET
    stamp = verify(directory, TARGET)
    info = read(directory / "agent.json")
    relative = Path("Contents/MacOS/aster-acp")
    binary = original / relative
    pins = {"A": os.environ["ASTER_K_BASELINE_SHA256"], "B": info["sha256"]}
    checked(not binary.is_symlink() and sha(binary) == pins["B"] and pins["A"] != pins["B"]
            and output(binary, "--build-id") == stamp, "Expected bundled K ACP")
    base = ROOT / "target/k-candidates" / TARGET
    base.mkdir(parents=True, exist_ok=True)
    run = Path(tempfile.mkdtemp(dir=base, prefix="bundle-"))
    print("Desktop staging directory", run, flush=True)
    report = dict(scope="development bundle companions only", release_eligible=False,
                  source_bundle=str(original), k=info, arms={})
    for arm, path in (("A", baseline), ("B", binary)):
        app = run / arm / "Aster.app"
        shutil.copytree(original, app, symlinks=True)
        acp = app / relative
        if arm == "A":
            acp.unlink()
            shutil.copy2(path, acp)
        if sha(acp) != pins[arm] or sha(path) != pins[arm]:
            raise ValueError("Unexpected staged ACP bytes")
        subprocess.run(["codesign", "--force", "--sign", "-", app], check=True)
        subprocess.run(["codesign", "--verify", "--deep", "--strict", app], check=True)
        if sha(acp) != pins[arm] or sha(path) != pins[arm]:
            raise ValueError("Companion changed during bundle signing")
        report["arms"][arm] = probe(acp, arm == "B", ("--desktop-catalog", "--configured-models-only"))
    if report["arms"]["A"]["contract"] != report["arms"]["B"]["contract"]:
        raise ValueError("Bundled ACP text responses differ")
    dump(run / "desktop.json", report)
    print("Bundled transport passed", run / "desktop.json")


if __name__ == "__main__":
    main()
