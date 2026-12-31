"""Build isolated internal Desktop packages with an already qualified K companion."""
import argparse
from contextlib import contextmanager
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile

from candidate import dump, output
from cli_archive import binaries
from pair_runtime import checked, runtime
from stage_cli import validate_pair
from toolchain import ROOT, SPEC, TARGET, sha


DESKTOP = ROOT / "apps/desktop"
CONFIG = Path("apps/desktop/src-tauri/tauri.conf.json")
PRODUCT = SPEC["products"]["aster-desktop"]
TARGETS = PRODUCT["targets"] + PRODUCT["candidate_only"]


def desktop_digest(root):
    """Bind the local Desktop tree, including pending source edits, without following links."""
    paths = subprocess.check_output(["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard"],
                                    cwd=root).split(b"\0")
    return digest_files(root, paths)


def digest_files(root, paths):
    digest = hashlib.sha256()
    for name in sorted(set(paths) - {b""}):
        path = root / os.fsdecode(name)
        if path.is_symlink():
            value = b"link:" + os.fsencode(os.readlink(path))
        elif path.is_file():
            value = b"file:" + sha(path).encode()
        else:
            value = b"absent"
        digest.update(name + b"\0" + value + b"\0")
    return digest.hexdigest()


def companion(pair, target):
    receipt, digest, hashes = validate_pair(pair)
    checked(target in TARGETS and target == receipt["target"], "Wrong Desktop companion target")
    name = binaries(target)[1]
    path = pair / "bin" / name
    checked(receipt["runtime"]["probes"][name]["build-id"] == receipt["build_id"],
            "Missing matched companion probe")
    return path, dict(target=target, sha256=hashes[name], build_id=receipt["build_id"], k_digest=digest)


def check_macos(app, version, source, web_dist):
    contents = app / "Contents"
    data = plistlib.loads((contents/"Info.plist").read_bytes())
    checked(data["CFBundleShortVersionString"] == version, "Wrong Desktop bundle version")
    checked(data["CFBundleExecutable"] == "Aster", "Wrong bundle entry point")
    found = {}
    for name in ["Aster", "asterdive", "aster-acp", "aster-desktop-host", "kasr-desktop"]:
        path = contents / "MacOS" / name
        checked(not path.is_symlink() and path.is_file() and os.access(path, os.X_OK)
                and output("lipo", "-archs", path) == "arm64", "Missing or invalid Desktop executable")
        found[name] = sha(path)
    checked(found["aster-acp"] == source["sha256"], "Desktop companion changed")
    checked(output(contents/"MacOS/aster-acp", "--build-id") == source["build_id"], "Unexpected ACP stamp")
    for name in ["Assets.car", "icon.icns"]:
        path = contents / "Resources" / name
        checked(path.is_file() and path.stat().st_size and not path.is_symlink(), "Missing Desktop icon")
        found[name] = sha(path)
    subprocess.run([sys.executable, ROOT/"scripts/check_desktop_office.py", contents/"MacOS/Aster", web_dist], check=True)
    subprocess.run(["codesign", "--verify", "--deep", "--strict", app], check=True)
    return found


def mac_archive(app, version, source, out, web_dist):
    # Only the copy receives an ad hoc signature. This path has no access
    # to the signing, notarization or feed publication steps.
    with tempfile.TemporaryDirectory(dir=out) as tmp:
        copy = Path(tmp)/"Aster.app"
        subprocess.run(["ditto", app, copy], check=True)
        subprocess.run(["codesign", "--force", "--sign", "-", copy], check=True)
        files = check_macos(copy, version, source, web_dist)
        archive = out / f"Aster-darwin-aarch64-v{version}.zip"
        subprocess.run(["ditto", "-c", "-k", "--keepParent", copy, archive], check=True)
        dest = Path(tmp)/"readback"
        subprocess.run(["ditto", "-x", "-k", archive, dest], check=True)
        checked(files == check_macos(dest/"Aster.app", version, source, web_dist), "Changed archived Desktop application")
        return archive, files


@contextmanager
def pinned_desktop():
    """Use the parent gitlink without touching the developer's Desktop checkout."""
    head = output("git", "-C", ROOT, "rev-parse", "HEAD:apps/desktop")
    checked(re.fullmatch(r"[0-9a-f]{40}", head), "Invalid Desktop pin")
    paths = subprocess.check_output(["git", "ls-tree", "-r", "-z", "--name-only", head],
                                    cwd=DESKTOP).split(b"\0")
    with tempfile.TemporaryDirectory(prefix="desktop-src-", dir=ROOT/"target") as tmp:
        base = Path(tmp)
        root = base/"apps/desktop"
        root.mkdir(parents=True)
        with subprocess.Popen(["git", "archive", head], cwd=DESKTOP, stdout=subprocess.PIPE) as archive:
            subprocess.run(["tar", "xf", "-", "-C", root], stdin=archive.stdout, check=True)
            checked(archive.wait() == 0, "Desktop snapshot failed")
        checked(all((root/os.fsdecode(f)).exists() or (root/os.fsdecode(f)).is_symlink()
                    for f in paths if f), "Incomplete Desktop snapshot")
        tree = digest_files(root, paths)
        (base/"packages").symlink_to(ROOT/"packages", target_is_directory=True)
        modules = Path("apps/web/node_modules")
        # Keep package-manager writes out of the active client checkout.
        source = (DESKTOP/modules).resolve(strict=True)
        if sys.platform == "darwin":
            subprocess.run(["cp", "-Rc", source, root/modules], check=True)
        else:
            shutil.copytree(source, root/modules, symlinks=True)
        installed = root/modules/".pnpm/lock.yaml"
        checked(installed.is_file() and not installed.is_symlink()
                and sha(installed) == sha(root/modules.parent/"pnpm-lock.yaml"),
                "Desktop dependency lock does not match pinned source")
        yield root, head, tree
        checked(output("git", "-C", ROOT, "rev-parse", "HEAD:apps/desktop") == head
                and digest_files(root, paths) == tree, "Desktop pin or source changed during build")


def build(target, pair, out):
    with pinned_desktop() as (root, head, tree):
        receipt = build_snapshot(target, pair, out, root, head, tree)
    dump(out/"receipt.json", receipt)
    print("Verified internal Desktop package", out/receipt["artifact"])


def build_snapshot(target, pair, out, root, head, tree):
    path, source = companion(pair, target)
    checked(TARGET == "darwin-arm64", "Use the macOS Desktop build host")
    policy = (ROOT/".kact/build.kcl").read_text()
    minimum = int(re.search(r"(?m)^\s*min_free_disk_gb\s*=\s*(\d+)\s*$", policy)[1])
    checked(shutil.disk_usage(ROOT).free >= minimum * 1024**3, f"Desktop build requires {minimum} GiB free")
    checks = runtime(target, path.parent, source["build_id"])
    version = json.loads((root/CONFIG).read_text())["version"]
    checked(re.fullmatch(r"\d+\.\d+\.\d+", version), "Invalid Desktop version")
    out.mkdir(mode=0o700, parents=True)
    cargo = ROOT / "target/k-desktop-cargo" / target
    env = dict(os.environ, CARGO_TARGET_DIR=str(cargo), ASTER_K_DESKTOP_SOURCE=str(root))
    options = ["--k-pair", pair]
    if target == "darwin-arm64":
        subprocess.run(["bash", "scripts/build-desktop-macos.sh", *options], check=True, cwd=ROOT, env=env)
        artifact, files = mac_archive(cargo/"release/bundle/macos/Aster.app", version, source, out, root/"apps/web/dist")
    else:
        env["K_DESKTOP_DIST"] = str(out)
        subprocess.run(["bash", "scripts/build-desktop-windows-cross.sh", "all", *options], cwd=ROOT, env=env, check=True)
        artifact = out / f"Aster-{version}-windows-x64-setup.exe"
        with tempfile.TemporaryDirectory(dir=out) as temp:
            subprocess.run(["7zz", "x", "-y", "-o"+temp, artifact], check=True, stdout=subprocess.DEVNULL)
            files = {name:sha(Path(temp)/name) for name in ["Aster.exe", "aster-acp.exe", "asterdive.exe", "aster-desktop-host.exe", "kasr-desktop.exe"]}
            checked(files["aster-acp.exe"] == source["sha256"], "Changed installed Windows companion")
    checked(companion(pair, target) == (path, source), "Pair changed during Desktop build")
    receipt = dict(schema="aster.k.desktop.v1", version=version, companion=source, probes=checks,
                   artifact=artifact.name, sha256=sha(artifact), size=artifact.stat().st_size, files=files,
                   desktop_head=head, desktop_tree_sha256=tree,
                   public_signature=False, release_eligible=False)
    (out/(artifact.name+".sha256")).write_text(receipt["sha256"]+"  "+artifact.name+"\n")
    return receipt


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--target", choices=TARGETS, required=True)
    parser.add_argument("--pair", required=True, type=Path)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--companion", action="store_true")
    mode.add_argument("--out", type=Path)
    args = parser.parse_args()
    if args.companion:
        print(companion(args.pair.resolve(), args.target)[0])
    else:
        build(args.target, args.pair.resolve(), args.out.resolve())
