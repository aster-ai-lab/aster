"""Verify a Windows NSIS payload against its built application, companions and brand."""

import hashlib
import json
import re
import struct
import sys
from pathlib import Path

MACHINES = {"x86_64-pc-windows-msvc": 0x8664, "aarch64-pc-windows-msvc": 0xAA64}


def executable(path, target):
    data = path.read_bytes()
    if data[:2] != b"MZ":
        raise SystemExit(f"{path.name}: missing DOS header")
    offset = struct.unpack_from("<I", data, 0x3C)[0]
    signature, machine = struct.unpack_from("<4sH", data, offset)
    if signature != b"PE\0\0" or machine != MACHINES[target]:
        raise SystemExit(f"{path.name}: invalid PE or wrong architecture for {target}")
    return data


def check(target, repo, unpack, acp, engine, app, host):
    native = repo / "apps/desktop/src-tauri"
    config = json.loads((native / "tauri.conf.json").read_text(encoding="utf-8"))
    name = config["productName"]
    if name not in ("Aster", "ToWork") or app.name != name + ".exe":
        raise SystemExit("Unexpected product identity")
    installed = executable(unpack / app.name, target)
    built = executable(app, target)
    # Tauri stamps the selected bundle type after linking, then restores the source.
    marker = b"__TAURI_BUNDLE_TYPE_VAR_UNK"
    if built.count(marker) != 1 or installed != built.replace(marker, b"__TAURI_BUNDLE_TYPE_VAR_NSS"):
        raise SystemExit(f"Installed {name} differs from the NSIS build")
    for field, value in [("ProductName", name), ("ProductVersion", config["version"])]:
        encoded = (field + "\0").encode("utf-16le")
        expected = (value + "\0").encode("utf-16le")
        if not any(encoded + padding + expected in installed for padding in (b"", b"\0\0")):
            raise SystemExit(f"Invalid Windows {field} for {name}")
    for member, source in [("aster-acp.exe", acp), ("asterdive.exe", engine),
                           ("aster-desktop-host.exe", host), ("kasr-desktop.exe", host.with_name("kasr-desktop.exe"))]:
        payload = executable(unpack / member, target)
        if payload != source.read_bytes():
            raise SystemExit(f"Installed {member} differs from source")
        print(member, hashlib.sha256(payload).hexdigest())
        if member == "aster-acp.exe":
            identity = re.search(rb"aster-cli-pair-v1:[0-9a-f]{40}:" + target.encode("ascii"), payload)
            if not identity:
                raise SystemExit("Missing ACP build identity")
            print(identity.group().decode("ascii"))
    # Cargo can reuse a sibling checkout's adapters when both package IDs match.
    if (b"You are ToWork," in installed) != (name == "ToWork"):
        raise SystemExit(f"Wrong model identity in {name}")
    acl = unpack / "towork.acl"
    if name == "ToWork":
        if acl.read_bytes() != (native / "towork.acl").read_bytes():
            raise SystemExit("Installed ToWork configuration differs")
        # ToWork embeds compressed assets with their URL and a CRC-based ETag.
        import zlib
        index = (repo / "apps/web/dist/index.html").read_bytes()
        etag = f'"{zlib.crc32(index):08x}-{len(index):x}"'.encode("ascii")
        if b"index.html" not in installed or etag not in installed:
            raise SystemExit("Stale ToWork renderer")
    elif acl.exists():
        raise SystemExit("ToWork configuration found in Aster")
    print("Verified", name, config["version"], target)


if __name__ == "__main__":
    check(sys.argv[1], *map(Path, sys.argv[2:]))
