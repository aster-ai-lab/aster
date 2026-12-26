"""Read-only product inventory and post-upload byte comparison. Never changes a feed."""
import argparse
import json
import re
import subprocess
import sys
from pathlib import Path

from toolchain import ROOT, SPEC, sha

SUFFIX = {"darwin-x64": "macos-x64", "win32-arm64": "windows-arm64",
          "darwin-arm64": "macos", "win32-x64": "windows", "linux-x64": "linux",
          "linux-arm64": "linux-arm64", "linux-x64-musl": "linux-musl",
          "linux-arm64-musl": "linux-musl-arm64", "kylin-x64": "kylin-x86_64"}


def inventory(product, version, folder):
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version):
        raise ValueError("Version must have three decimal components")
    spec = SPEC["products"][product]
    tag = spec["tag"] + version
    files = {}

    def record(name):
        path = folder / name
        if path.is_symlink() or not path.is_file() or not path.stat().st_size:
            raise ValueError(f"Missing, empty or linked asset: {name}")
        files[name] = sha(path)
        return path

    if product == "aster-desktop":
        dmg = f"Aster-{version}-macos-arm64.dmg"
        archive = f"Aster-darwin-aarch64-{tag}.zip"
        record(dmg)
        record(archive)
        if record(dmg + ".sha256").read_text().split() != [files[dmg], dmg]:
            raise ValueError("Desktop installer checksum mismatch")
        feed = record("desktop-latest.json")
        subprocess.run([sys.executable, ROOT / "scripts/desktop_release_manifest.py",
                        "check", "--manifest", feed], check=True, stdout=sys.stderr)
        data = json.loads(feed.read_text("utf-8"))
        entry = data["platforms"]["darwin-aarch64"]
        url = f"https://github.com/{SPEC['repository']}/releases/download/desktop-stable/{archive}"
        if (data["version"] != version or entry["url"] != url or entry["sha256"] != files[archive]
                or entry["size"] != (folder / archive).stat().st_size):
            raise ValueError("Desktop feed does not identify this archive")
    else:
        entries = {}
        for target in spec["targets"] + spec.get("optional", []):
            suffix = SUFFIX[target]
            extension = "zip" if target.startswith("win32") else "tar.gz"
            name = f"{tag}-{suffix}.{extension}"
            if target in spec.get("optional", []) and not (folder / name).exists():
                continue
            record(name)
            entries[suffix] = {"name": name, "sha256": files[name]}
        if product == "aster-cli":
            if "kylin-x86_64" in entries and entries["linux"]["sha256"] != entries["kylin-x86_64"]["sha256"]:
                raise ValueError("Kylin must match the Linux x64 archive")
            feed = record("latest.json").read_text("utf-8").rstrip("\n")
            expected = dict(version=version, tag=tag, assets=entries)
            if json.loads(feed) != expected or "\n" in feed:
                raise ValueError("CLI feed does not match versioned assets")
        else:
            expected = files.copy()
            lines = record("SHA256SUMS").read_text().splitlines()
            sums = {}
            for line in lines:
                digest, filename = line.split()
                name = filename.removeprefix("./")
                if name in sums:
                    raise ValueError("Duplicate checksum")
                sums[name] = digest
            if sums != expected:
                raise ValueError("ACP checksum matrix mismatch")
    if set(p.name for p in folder.iterdir()) != set(files):
        raise ValueError("Unexpected asset in dedicated inventory directory")
    return dict(repository=SPEC["repository"], product=product, tag=tag,
                channel=spec.get("channel"), files=files)


def compare(product, version, source, readback):
    local = inventory(product, version, source)
    if readback is not None:
        if source.samefile(readback) or any((source / n).samefile(readback / n) for n in local["files"]):
            raise ValueError("Readback must be an independent copy")
        if inventory(product, version, readback) != local:
            raise ValueError("Readback differs from staged product")
    return dict(**local, readback_checked=readback is not None, release_eligible=False)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("product", choices=SPEC["products"])
    parser.add_argument("version")
    parser.add_argument("source", type=Path)
    parser.add_argument("--readback", type=Path)
    args = parser.parse_args()
    print(json.dumps(compare(**vars(args)), indent=2))
