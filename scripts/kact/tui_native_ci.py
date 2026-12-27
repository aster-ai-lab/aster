"""Build on native runners, then recheck this run's K archives without publishing."""
import argparse
import hashlib
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

import cli_archive
import release_acp
import release_cli
import tui_matrix
from acp_readback import member
from candidate import checked_notice, dump, output, source_identity
from pair_runtime import ENGINE, VERSION, checked
from release import SUFFIX
from stage_cli import name_for, read
from toolchain import ROOT, SPEC, TARGET, sha

META = ("agent.json", "cli-input.json", "client.lock", "pair.json")
STANDALONE = SPEC["products"]["aster-acp"]["targets"]


def revision():
    commit = output("git", "-C", ROOT, "rev-parse", "HEAD")
    checked(re.fullmatch("[a-f0-9]{40}", commit), "Missing Git revision")
    return commit


def acp_name(target):
    ext = ".zip" if target.startswith("win32-") else ".tar.gz"
    return f"aster-acp-v{ENGINE}-{SUFFIX[target]}{ext}"


def inventory(target):
    files = {*META, name_for(target), "native.json", "build.json"}
    if target in STANDALONE:
        files.add(acp_name(target))
    return files


def platform_checks(target, pair, standalone):
    if not target.startswith("linux-"):
        return
    binaries = [pair / name for name in cli_archive.binaries(target)]
    if target.endswith("-musl"):
        machine = "aarch64" if "arm64" in target else "x86_64"
        for kind, paths in (("cli", binaries), ("acp", [standalone])):
            subprocess.run([sys.executable, ROOT / "tests" / f"{kind}_musl.py", "--machine",
                            machine, *paths], check=True)
    else:
        subprocess.run([sys.executable, ROOT / "scripts/check-glibc-symbols.py", "--max", "2.31",
                        *binaries], check=True)


def build(target, out):
    checked(TARGET == target.removesuffix("-musl"), "Require native OS and CPU")
    commit = revision()
    pair = out / "pair"
    release_cli.build_native(target, pair, "release-dist")
    folder = pair / "bin"
    sources, digest = source_identity()
    qa = out / "checks"
    qa.mkdir()
    row = tui_matrix.assess(target, pair, None, None, qa, sources, digest, True)
    checked(row["ok"] and row["evidence"] == "executed", str(row))
    checked(row["version"] == f"{VERSION} ({commit[:12]})", "Mismatched CLI revision")
    packet = out / "packet"
    packet.mkdir()
    for name in META:
        shutil.copyfile(pair / name, packet / name)
    for name in ("native.json", name_for(target)):
        shutil.copyfile(qa / target / name, packet / name)
    standalone = None
    info = dict(schema="aster.k.native-build.v1", commit=commit, target=target, k_digest=digest,
                release_eligible=False)
    if target in STANDALONE:
        archive = release_acp.release(SUFFIX[target], out / "acp")
        checked(archive.name == acp_name(target), "Wrong standalone ACP archive")
        standalone = archive.parent / cli_archive.binaries(target)[1]
        info.update(acp_bytes=standalone.stat().st_size, acp_sha256=sha(standalone))
        shutil.copyfile(archive, packet / archive.name)
    platform_checks(target, folder, standalone)
    checked(source_identity()[1] == digest and revision() == commit, "Build inputs changed")
    info["files"] = {p.name: sha(p) for p in packet.iterdir()}
    dump(packet / "build.json", info)
    print(target, commit, digest, row["build_id"], flush=True)


def validate(target, packet, commit, digest):
    checked(not packet.is_symlink() and packet.is_dir() and
            {p.name for p in packet.iterdir()} == inventory(target) and
            all(p.is_file() and not p.is_symlink() for p in packet.iterdir()), "Invalid artifact inventory")
    info = read(packet / "build.json")
    checked(info["schema"] == "aster.k.native-build.v1" and info["commit"] == commit
            and info["target"] == target and info["k_digest"] == digest and info["release_eligible"] is False,
            "Wrong revision or native build")
    checked(info["files"] == {n: sha(packet / n) for n in inventory(target) - {"build.json"}},
            "Artifact bytes changed")
    checked(read(packet / "cli-input.json")["version"] == f"{VERSION} ({commit[:12]})",
            "Wrong CLI revision")
    if target in STANDALONE:
        size = info["acp_bytes"]
        checked(type(size) is int and 0 < size <= cli_archive.MAX_EXECUTABLE, "Invalid ACP size")
        data = member(packet / acp_name(target), cli_archive.binaries(target)[1], size)
        checked(hashlib.sha256(data).hexdigest() == info["acp_sha256"] and
                f"aster-k-acp-v1:{digest}:{target}".encode() in data, "Wrong standalone ACP identity")
        with tempfile.TemporaryDirectory() as tmp:
            binary = Path(tmp) / cli_archive.binaries(target)[1]
            binary.write_bytes(data)
            checked_notice(binary)
    return info


def collect(root, out):
    commit = revision()
    _, digest = source_identity()
    checked({p.name for p in root.iterdir()} == {"k-native-" + t for t in tui_matrix.REQUIRED},
            "Expected exactly one artifact per CLI platform")
    pairs, archives, native, builds = {}, {}, {}, {}
    out.mkdir(parents=True)
    with tempfile.TemporaryDirectory(dir=out) as temp:
        for target in tui_matrix.REQUIRED:
            packet = root / ("k-native-" + target)
            builds[target] = validate(target, packet, commit, digest)
            pairs[target] = pair = Path(temp) / target
            pair.mkdir()
            for name in META:
                shutil.copyfile(packet / name, pair / name)
            receipt = read(pair / "pair.json")
            archives[target] = packet / name_for(target)
            native[target] = packet / "native.json"
            cli_archive.inspect(archives[target], target, receipt["build_id"], receipt["binaries"], pair / "bin")
        report = tui_matrix.matrix(out / "matrix", pairs, archives, native, False)
        for row in report["rows"]:
            print(row["target"], row["native"], row.get("error", ""))
        checked(report["ok"] and report["k_digest"] == digest and revision() == commit,
                "Incomplete native K evidence")
    dump(out / "builds.json", builds)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--target", choices=tui_matrix.REQUIRED)
    mode.add_argument("--collect", type=Path)
    parser.add_argument("--out", required=True, type=Path)
    args = parser.parse_args()
    if args.target:
        build(args.target, args.out.resolve())
    else:
        collect(args.collect.resolve(strict=True), args.out.resolve())
