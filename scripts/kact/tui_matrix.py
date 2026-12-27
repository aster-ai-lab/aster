"""Check K/KTUI pairs, closed CLI archives and installed native probes without publishing."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

if __name__ == "__main__" and sys.version_info < (3, 11):
    if not shutil.which("uv"):
        sys.exit("K builds require Python 3.11+")
    python = subprocess.check_output(["uv", "python", "find", "--offline", ">=3.11"], text=True).strip()
    sys.exit(subprocess.call([python, *sys.argv]))

import cli_archive as archive
from candidate import checked_notice, dump, source_identity
from ktui_source import SHA256
from pair_runtime import ENGINE, PROBE, VERSION, checked, runtime
from session_contracts import Peer
from stage_cli import SPECIFICATION, name_for, read
from toolchain import ROOT, TARGET, sha
from tui_pair import PAGER_ASSETS

REQUIRED = tuple(SPECIFICATION["targets"])


def inputs(rows):
    result = {}
    for target, path in rows:
        checked(target in REQUIRED and target not in result, "Unexpected or duplicate CLI target: " + target)
        result[target] = Path(path).absolute()
    return result


def validate_pair(target, pair, sources, digest):
    receipt = read(pair / "pair.json")
    manifest = read(pair / "cli-input.json")
    agent = read(pair / "agent.json")
    checked(not pair.is_symlink() and receipt["schema"] == "aster.k.tui-pair.v1"
            and manifest["schema"] == "aster.k.tui-input.v1" and receipt["release_eligible"] is False
            and receipt["target"] == manifest["target"] == target, "Expected a native K/KTUI candidate")
    pin = hashlib.sha256(json.dumps(manifest, sort_keys=True).encode()).hexdigest()[:40]
    stamp = f"aster-cli-pair-v1:{pin}:{archive.TARGETS[target]}"
    checked(receipt["build_id"] == agent["build_id"] == stamp
            and receipt["input_sha256"] == sha(pair / "cli-input.json"), "Mismatched K pair identity")
    checked(manifest["k_digest"] == digest and agent["sources"] == sources and manifest["ktui_sha256"] == SHA256
            and agent["bundled_embedding"] is False and manifest["bundled_embedding"] is False,
            "Stale K sources, KTUI or embedding mode")
    expected = dict(sources)
    for path in (*PAGER_ASSETS, "k/packages/aster_js/.gitignore", "apps/aster/Cargo.toml", "scripts/kact/tui_pair.py",
                 "scripts/kact/ktui_source.py", "scripts/kact/candidate.py", "scripts/kact/toolchain.py",
                 "scripts/kact/cli_archive.py", "scripts/kact/cli_pair.py", "scripts/kact/quickjs_source.py",
                 "scripts/kact/pair_runtime.py", "scripts/kact/static_tls.py", "scripts/kact/cross.py"):
        expected[path] = sha(ROOT / path)
    checked(manifest["sources"] == expected and not (pair / "client.lock").is_symlink()
            and sha(pair / "client.lock") == manifest["client_lock_sha256"], "Changed KTUI inputs or lock")
    checked(re.fullmatch(re.escape(VERSION) + r" \([0-9a-fA-F]{12}\)", manifest["version"]),
            "Unexpected CLI version")
    folder = pair / "bin"
    hashes = receipt["binaries"]
    meta = archive.metadata(target, stamp, hashes)
    members = set(meta) | set(hashes) | set(archive.EMBEDDING) | {"embedding"}
    checked(not folder.is_symlink() and not (folder / "embedding").is_symlink()
            and {f.relative_to(folder).as_posix() for f in folder.rglob("*")} == members, "Unexpected pair inventory")
    for name, data in meta.items():
        file = folder / name
        checked(not file.is_symlink() and file.is_file() and file.stat().st_size == len(data)
                and file.read_bytes() == data, "Changed " + name)
    for name, pin in (hashes | archive.EMBEDDING).items():
        file = folder / name
        limit = archive.MAX_EXECUTABLE if name in hashes else archive.MAX_ASSET
        checked(not file.is_symlink() and file.is_file() and 0 < file.stat().st_size <= limit and sha(file) == pin,
                "Changed pair member " + name)
        if name in hashes:
            checked(stamp.encode("ascii") in file.read_bytes(), "Missing embedded identity " + name)
    checked_notice(folder / archive.binaries(target)[1])
    return receipt, manifest["version"]


def validate_runtime(target, receipt, version):
    runner = receipt["runtime"]["runner"]
    checked(runner["native"] is True and runner["host"] == target.removesuffix("-musl")
            and runner["script"] == sha(PROBE) and "mode" not in runner, "Missing matching native probe")
    probes = receipt["runtime"]["probes"]
    client, agent = archive.binaries(target)
    checked(set(probes) == {client, agent} and probes[client]["version"] == "aster " + version
            and probes[agent]["version"] == ENGINE and all(p["build-id"] == receipt["build_id"]
                and re.fullmatch("[0-9a-f]{64}", p["help"]) for p in probes.values()),
            "Mismatched native probe outputs")


def installed(target, folder, receipt):
    actual = runtime(target, folder, receipt["build_id"], distribution=True)
    checked(actual == receipt["runtime"], "Installed native pair differs from candidate probe")
    with Peer(folder / archive.binaries(target)[1], folder.parent) as peer:
        reply = peer.rpc("session/new", dict(cwd=str(peer.workspace), mcpServers=[]))
        checked(bool(reply.get("result", {}).get("sessionId")), "Installed ACP failed to open a session")


def assess(target, pair, package, evidence, out, sources, digest, build_archive):
    local = TARGET == target.removesuffix("-musl")
    row = dict(target=target, pair="missing", archive="missing" if package is None else "blocked",
               native="missing" if evidence is None else "blocked", ok=False)
    if pair is None:
        return row
    stage = "pair"
    try:
        receipt, version = validate_pair(target, pair, sources, digest)
        stamp, hashes = receipt["build_id"], receipt["binaries"]
        row.update(pair="verified", build_id=stamp, binaries=hashes, version=version,
                   pair_sha256=sha(pair / "pair.json"), input_sha256=receipt["input_sha256"])
        stage = "archive"
        if package is None and not build_archive:
            return row
        directory = out / target
        directory.mkdir()
        if package is None:
            package = directory / name_for(target)
            archive.write(package, target, pair / "bin", stamp, hashes)
        checked(package.name == name_for(target), "Unexpected CLI archive name")
        with tempfile.TemporaryDirectory(dir=directory) as temp:
            folder = Path(temp) / "installed"
            contents = archive.inspect(package, target, stamp, hashes, folder)
            row.update(archive="verified", contents=contents)
            stage = "native"
            if not local and evidence is None:
                return row
            validate_runtime(target, receipt, version)
            record = dict(schema="aster.k.tui-native.v1", target=target, k_digest=digest,
                          pair_sha256=row["pair_sha256"], archive_sha256=contents["sha256"], build_id=stamp,
                          runtime=receipt["runtime"], session_new=True, runner_sha256=sha(Path(__file__)),
                          release_eligible=False)
            if evidence is not None:
                saved = read(evidence)
                checked(saved == record and saved["session_new"] is True and saved["release_eligible"] is False,
                        "Native receipt does not match pair and archive")
            if local:
                installed(target, folder, receipt)
                checked(all(sha(folder / name) == data["sha256"] for name, data in contents["members"].items()),
                        "Archive members changed after execution")
            checked(sha(package) == record["archive_sha256"] and sha(pair / "pair.json") == row["pair_sha256"],
                    "Pair or archive changed during verification")
            dump(directory / "native.json", record)
            row.update(native="verified", evidence="executed" if local else "recorded",
                       native_sha256=sha(directory / "native.json"), ok=True)
    except Exception as error:
        row[stage] = "failed"
        row["error"] = f"{type(error).__name__}: {error}"
    return row


def matrix(out, pairs, archives, native, build_archive):
    out.mkdir(parents=True)
    sources, digest = source_identity()
    rows = [assess(target, pairs.get(target), archives.get(target), native.get(target), out,
                   sources, digest, build_archive) for target in REQUIRED]
    passed = sum(row["ok"] for row in rows)
    unchanged = source_identity()[1] == digest
    consistent = len({r["version"] for r in rows if r["ok"]}) == 1
    report = dict(schema="aster.k.tui-matrix.v1", host=TARGET, k_digest=digest, ktui_sha256=SHA256,
                  required=list(REQUIRED), rows=rows, passed=passed, total=len(rows), unchanged=unchanged,
                  same_version=consistent, ok=bool(rows) and passed == len(rows) and unchanged and consistent,
                  runner_sha256=sha(Path(__file__)), release_eligible=False)
    dump(out / "report.json", report)
    return report


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--package", action="store_true", help="Write missing candidate archives under --out")
    for kind in ("pair", "archive", "native"):
        parser.add_argument("--" + kind, nargs=2, action="append", default=[], metavar=("TARGET", "PATH"))
    args = parser.parse_args()
    report = matrix(args.out.resolve(), inputs(args.pair), inputs(args.archive), inputs(args.native), args.package)
    for row in report["rows"]:
        print(row["target"], "pair", row["pair"], "archive", row["archive"], "native", row["native"],
              row.get("error", ""))
    sys.exit(0 if report["ok"] else 1)
