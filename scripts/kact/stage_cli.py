"""Stage verified K CLI pairs and reconstruct an isolated, unpublished update feed."""
import argparse
import json
import os
from pathlib import Path
import shutil
import tempfile

import cli_archive as archive
from candidate import checked_notice, dump, output, source_identity
from cli_pair import client_inputs, fingerprint
from pair_runtime import PROBE, VERSION, checked, runtime
from release import compare, SUFFIX
from toolchain import ROOT, SPEC, TARGET, sha


PRODUCT = "aster-cli"
SPECIFICATION = SPEC["products"][PRODUCT]
TAG = SPECIFICATION["tag"] + VERSION
EXTRA = {"darwin-x64":"macos-x64", "win32-arm64":"windows-arm64"}


def name_for(target):
    suffix = (SUFFIX | EXTRA)[target]
    return f"{TAG}-{suffix}" + (".zip" if target.startswith("win32-") else ".tar.gz")


def read(path):
    checked(not path.is_symlink() and path.is_file() and path.stat().st_size <= 2*1024*1024, "Missing or unsafe input")
    def unique(items):
        checked(len(items) == len(dict(items)), "Duplicate manifest key")
        return dict(items)
    return json.loads(path.read_bytes(), object_pairs_hook=unique)


def target_of(stamp):
    reverse = {v:k for k,v in archive.TARGETS.items()}
    value = stamp.split(":")[-1]
    checked(value in reverse, "Unknown CLI target")
    return reverse[value]


def verify_source(pair, target, stamp):
    # Reconstruct the exact Cargo file set before reading any path named by
    # the build. Includes the TUI dependency graph and the pinned K sources.
    selected, roots = client_inputs(archive.TARGETS[target])
    manifest = pair / "cli-input.json"
    inputs = read(manifest)
    sources, digest = source_identity()
    checked(inputs["target"] == target and inputs["k_digest"] == digest and inputs["k_sources"] == sources
            and inputs["client_graph"] == roots, "Source closure mismatch")
    manifest_sha = sha(manifest)
    pin = ROOT / "target/k-cli-input" / (manifest_sha+".json")
    checked(not pin.is_symlink() and pin.is_file() and pin.read_bytes() == manifest.read_bytes(), "Missing input pin")
    selected.add(pin.relative_to(ROOT).as_posix())
    listing = pair / "sources.bin"
    checked(not listing.is_symlink() and listing.read_bytes() ==
            b"".join(x.encode()+b"\0" for x in sorted(selected)), "Changed TUI graph")
    checked(stamp == f"aster-cli-pair-v1:{fingerprint(selected)}:{archive.TARGETS[target]}", "Changed pair inputs")
    return digest, manifest_sha


def validate_pair(pair):
    receipt = read(pair / "pair.json")
    stamp = receipt["build_id"]
    target = target_of(stamp)
    checked(receipt["schema"] == "aster.k.cli-pair.v1" and receipt["agent"] == "K" and receipt["target"] == target
            and receipt["profile"] in ("release", "release-dist") and receipt["release_eligible"] is False,
            "Expected a built release-profile K pair")
    digest, pin = verify_source(pair, target, stamp)
    checked(receipt["input_manifest_sha256"] == pin, "Input manifest changed")
    return receipt, digest, verified_binaries(pair, receipt, target)


def verified_binaries(pair, receipt, target):
    names = archive.binaries(target)
    hashes = {name:receipt[key]["sha256"] for name,key in zip(names, ("aster","acp"), strict=True)}
    binary = pair / "bin"
    checked(not binary.is_symlink(), "Linked pair")
    for name in names:
        path = binary / name
        checked(not path.is_symlink() and path.is_file() and sha(path) == hashes[name], "Changed CLI executable")
    checked_notice(binary / names[1])
    return hashes


def package(pair, out):
    receipt, digest, hashes = validate_pair(pair)
    target = receipt["target"]
    stamp = receipt["build_id"]
    pin = receipt["input_manifest_sha256"]
    binary = pair / "bin"
    out.mkdir(mode=0o700, parents=True)
    path = out / name_for(target)
    archive.write(path, target, binary, stamp, hashes)
    with tempfile.TemporaryDirectory(dir=out) as temp:
        installed = Path(temp) / "installed"
        contents = archive.inspect(path, target, stamp, hashes, installed)
        if target != TARGET:
            installed.chmod(0o755)
            (installed / "embedding").chmod(0o755)
        check = runtime(target, installed, stamp, distribution=not read(pair / "cli-input.json")["bundled_embedding"])
        checked(all(sha(installed/name) == record["sha256"] for name,record in contents["members"].items()),
                "Package contents changed at runtime")
    checked(verify_source(pair, target, stamp) == (digest, pin) and contents["sha256"] == sha(path), "Changed package inputs")
    record = dict(schema="aster.k.cli-archive.v1", target=target, tag=TAG, source_head=output("git", "rev-parse", "HEAD"),
                  build_id=stamp, k_digest=digest, profile=receipt["profile"], cli_manifest_sha256=pin,
                  archive=contents, runtime=check, release_eligible=False)
    dump(out / "receipt.json", record)
    print("CLI archive verified", path, contents["sha256"], check["runner"]["native"])
    return record


def readback(folder, records):
    for target, data in records.items():
        members = data["archive"]["members"]
        hashes = {name:members[name]["sha256"] for name in archive.binaries(target)}
        found = archive.inspect(folder / name_for(target), target, data["build_id"], hashes)
        checked(found == data["archive"], "Package readback differs")


def stage(paths, out, kylin=True):
    builds = {}
    head = output("git", "rev-parse", "HEAD")
    _, digest = source_identity()
    required = set(SPECIFICATION["targets"])
    for folder in paths:
        data = read(folder / "receipt.json")
        target = data["target"]
        checked(target in required and target not in builds, "Unexpected or duplicate CLI target")
        checked(data["schema"] == "aster.k.cli-archive.v1" and data["source_head"] == head
                and data["profile"] == "release-dist" and data["k_digest"] == digest and data["tag"] == TAG
                and target_of(data["build_id"]) == target and data["release_eligible"] is False,
                "Invalid CLI archive provenance")
        checked(data["archive"]["name"] == name_for(target) and data["runtime"]["runner"]["script"] == sha(PROBE),
                "Wrong artifact or probe version")
        checks = data["runtime"]["probes"]
        checked(set(checks) == set(archive.binaries(target)) and
                all(p["build-id"] == data["build_id"] for p in checks.values()), "Unmatched runtime evidence")
        readback(folder, {target:data})
        builds[target] = (folder, data)
    checked(set(builds) == required, "Missing CLI packages: " + ", ".join(sorted(required-set(builds))))
    out.mkdir(mode=0o700, parents=True)
    folder = out / "stage"
    folder.mkdir()
    assets = {}
    for target in SPECIFICATION["targets"]:
        file = name_for(target)
        source, data = builds[target]
        shutil.copyfile(source / file, folder / file)
        assets[SUFFIX[target]] = dict(name=file, sha256=data["archive"]["sha256"])
    if kylin:
        file = name_for("kylin-x64")
        shutil.copyfile(folder/name_for("linux-x64"), folder/file)
        assets[SUFFIX["kylin-x64"]] = dict(name=file, sha256=sha(folder/file))
    feed = dict(version=VERSION, tag=TAG, assets=assets)
    (folder / "latest.json").write_bytes(json.dumps(feed, separators=(",",":")).encode()+b"\n")
    mirror = out / "local-copy"
    shutil.copytree(folder, mirror)
    products = {k:v[1] for k,v in builds.items()}
    for location in (folder, mirror):
        readback(location, products)
    result = compare(PRODUCT, VERSION, folder, mirror)
    result.update(builds=products, source_head=head, scope="local rehearsal", remote_readback=False)
    dump(out/"receipt.json", result)
    print("Local CLI matrix checked", out)
    return result


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--out", type=Path, required=True)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--pair", type=Path)
    mode.add_argument("--packages")
    args = parser.parse_args()
    if args.pair:
        package(args.pair.resolve(), args.out.resolve())
    else:
        stage([Path(p).resolve() for p in args.packages.split(os.pathsep)], args.out.resolve())
