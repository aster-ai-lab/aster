"""Build or read back a native K CLI release. This entry point never publishes."""
import argparse
from pathlib import Path
import tarfile
import tempfile
import zipfile

import cli_archive
import tui_matrix
import tui_pair
from candidate import checked_notice, output, source_identity
from pair_runtime import PROBE, VERSION, checked, runtime
from release import SUFFIX
from session_contracts import Peer
from stage_cli import SPECIFICATION, read
from toolchain import ROOT, TARGET, sha


def release_target(platform):
    targets = [t for t in SPECIFICATION["targets"] if SUFFIX[t] == platform]
    checked(len(targets) == 1, "Unknown CLI release platform")
    return targets[0]


def native_target(platform, host=TARGET):
    target = release_target(platform)
    checked(target == host or (host.startswith("linux-") and target == host + "-musl"),
            "CLI releases require the target OS and CPU")
    return target


def build_native(target, pair, profile):
    checked(profile == "release-dist", "Expected release-dist")
    tui_pair.candidate(pair, target)
    pure_receipt(target, pair)


def pure_receipt(target, pair):
    checked(read(pair / "pair.json").get("schema") == "aster.k.tui-pair.v1",
            "Missing native K release receipt")
    receipt, version = tui_matrix.validate_pair(target, pair, *source_identity())
    checked(version == f"{VERSION} ({output('git', 'rev-parse', 'HEAD')[:12]})", "Wrong CLI revision")
    tui_matrix.validate_runtime(target, receipt, version)
    return receipt["build_id"], receipt["binaries"]


def release_receipt(target, pair):
    # Older local packaging fixtures still use the mixed client receipt.
    receipt = read(pair / "pair.json")
    if receipt.get("schema") == "aster.k.tui-pair.v1":
        return pure_receipt(target, pair)
    checked(receipt.get("schema") == "aster.k.cli-pair.v1" and receipt.get("release_eligible") is False
            and receipt["target"] == target and receipt["profile"] == "release-dist"
            and receipt["agent"] == "K" and receipt["runtime"]["runner"]["native"] is True,
            "Missing native K release receipt")
    runner = receipt["runtime"]["runner"]
    checked(native_target(SUFFIX[target], runner["host"]) == target and runner["script"] == sha(PROBE),
            "Wrong native K release probe")
    names = cli_archive.binaries(target)
    hashes = {name: receipt[key]["sha256"] for name, key in zip(names, ("aster", "acp"), strict=True)}
    stamp = receipt["build_id"]
    cli_archive.metadata(target, stamp, hashes)
    probes = receipt["runtime"]["probes"]
    checked(set(probes) == set(names) and all(p["build-id"] == stamp for p in probes.values()),
            "Unmatched native K release probes")
    return stamp, hashes


def check_stage(target, pair, folder):
    stamp, hashes = release_receipt(target, pair)
    for name, digest in hashes.items():
        path = folder / name
        checked(not path.is_symlink() and path.is_file() and sha(path) == digest,
                "Staged CLI executable differs from native K release receipt")
    checked_notice(folder / cli_archive.binaries(target)[1])
    for name, digest in cli_archive.EMBEDDING.items():
        checked(sha(folder / name) == digest, "Changed embedding asset")
    return stamp


def check_archive(target, pair, archive):
    stamp, hashes = pure_receipt(target, pair)
    names = cli_archive.binaries(target)
    with tempfile.TemporaryDirectory() as tmp:
        folder = Path(tmp) / "installed"
        cli_archive.inspect(archive, target, stamp, hashes, folder)
        checked_notice(folder / names[1])
        checked(runtime(target, folder, stamp, distribution=True)["runner"]["native"],
                "Installed package did not run natively")
        with Peer(folder / names[1], Path(tmp)) as peer:
            opened = peer.rpc("session/new", dict(cwd=str(peer.workspace), mcpServers=[]))
            checked(bool(opened.get("result", {}).get("sessionId")), "Installed ACP failed to open a session")
        checked(all(sha(folder / n) == hashes[n] for n in names), "Installed binaries changed")


def check_download(target, archive):
    """Recheck downloaded artifacts without running foreign code on the publisher."""
    checked(not archive.is_symlink() and archive.is_file() and
            0 < archive.stat().st_size <= 2*cli_archive.MAX_EXECUTABLE + 4*cli_archive.MAX_ASSET,
            "Invalid archive")
    # Only bootstrap identity and digests here. inspect enforces canonical metadata,
    # the full closed inventory, size limits, file types, asset pins and hashes.
    fields = {}
    if target.startswith("win32-"):
        with zipfile.ZipFile(archive) as package:
            for name in cli_archive.META:
                with package.open(name) as data:
                    fields[name] = data.read(512)
    else:
        with tarfile.open(archive, "r|gz") as package:
            for index, info in enumerate(package):
                checked(index < 7 and info.isreg() and info.size <= cli_archive.MAX_EXECUTABLE,
                        "Unexpected CLI archive member")
                if info.name in cli_archive.META:
                    with package.extractfile(info) as data:
                        fields[info.name] = data.read(512)
                if len(fields) == len(cli_archive.META):
                    break
    checked(set(fields) == set(cli_archive.META), "Missing CLI archive metadata")
    stamp = fields["BUILD_ID"].decode("ascii").strip()
    hashes = {line[66:]: line[:64] for line in fields["SHA256SUMS"].decode("ascii").splitlines()}
    with tempfile.TemporaryDirectory() as tmp:
        folder = Path(tmp) / "installed"
        cli_archive.inspect(archive, target, stamp, hashes, folder)
        checked_notice(folder / cli_archive.binaries(target)[1])
        for name in hashes:
            checked(stamp.encode("ascii") in (folder / name).read_bytes(), "Missing embedded pair identity")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("platform")
    parser.add_argument("--pair", type=Path, default=ROOT / "target/k-release")
    action = parser.add_mutually_exclusive_group(required=True)
    action.add_argument("--profile")
    action.add_argument("--archive", type=Path)
    action.add_argument("--stage", type=Path)
    args = parser.parse_args()
    if args.stage:
        print(check_stage(release_target(args.platform), args.pair, args.stage))
    elif args.archive:
        check_archive(native_target(args.platform), args.pair.resolve(), args.archive)
    else:
        build_native(native_target(args.platform), args.pair.resolve(), args.profile)
