"""Local CLI archive writer and independent, bounded member verification.

Only the approved seven regular files are legal. The member list is derived
from the shipping contract, never from names in the input or the checksum file.
"""
import gzip
import hashlib
import io
import os
from pathlib import Path
import re
import shutil
import stat
import tarfile
import zipfile

from candidate import ASSET_PINS, checked_assets
from toolchain import sha


TARGETS = {
    "darwin-arm64": "aarch64-apple-darwin",
    "darwin-x64": "x86_64-apple-darwin",
    "linux-x64": "x86_64-unknown-linux-gnu",
    "linux-arm64": "aarch64-unknown-linux-gnu",
    "linux-x64-musl": "x86_64-unknown-linux-musl",
    "linux-arm64-musl": "aarch64-unknown-linux-musl",
    "win32-x64": "x86_64-pc-windows-msvc",
    "win32-arm64": "aarch64-pc-windows-msvc",
}
EMBEDDING = {"embedding/" + name:pin for name,pin in ASSET_PINS.items()}
META = ("BUILD_ID", "SHA256SUMS")
MAX_EXECUTABLE = 512 * 1024 * 1024
MAX_ASSET = 64 * 1024 * 1024


def binaries(target):
    suffix = ".exe" if target.startswith("win32-") else ""
    return "aster"+suffix, "aster-acp"+suffix


def metadata(target, stamp, hashes):
    if re.fullmatch(r"aster-cli-pair-v1:[a-f0-9]{40}:" + re.escape(TARGETS[target]), stamp) is None:
        raise ValueError("Invalid pair identity for target")
    names = binaries(target)
    if set(hashes) != set(names) or any(not re.fullmatch(r"[a-f0-9]{64}", hashes[n]) for n in names):
        raise ValueError("Expected two pinned executable digests")
    return dict(BUILD_ID=(stamp+"\n").encode(), SHA256SUMS="".join(f"{hashes[n]}  {n}\n" for n in names).encode())


def write(path, target, folder, stamp, hashes):
    names = binaries(target)
    generated = metadata(target, stamp, hashes)
    inputs = {n:folder/n for n in names}
    inputs.update({"embedding/"+p.name:p for p in checked_assets()})
    for n, p in inputs.items():
        if p.is_symlink() or not p.is_file() or sha(p) != (hashes | EMBEDDING)[n]:
            raise ValueError("Invalid package input " + n)
    members = [*names, *META, *EMBEDDING]
    binary = target.startswith("win32-")
    if binary != (path.suffix == ".zip"):
        raise ValueError("Archive suffix does not match the target")
    if binary:
        with zipfile.ZipFile(path, "x", compression=zipfile.ZIP_DEFLATED) as dest:
            for name in members:
                row = zipfile.ZipInfo(name, date_time=(1980, 1, 1, 0, 0, 0))
                row.create_system = 3
                row.compress_type = zipfile.ZIP_DEFLATED
                row.external_attr = (stat.S_IFREG | (0o755 if name in names else 0o644)) << 16
                with dest.open(row, "w") as stream:
                    if name in generated:
                        stream.write(generated[name])
                    else:
                        with inputs[name].open("rb") as source:
                            shutil.copyfileobj(source, stream)
    else:
        with path.open("xb") as handle, gzip.GzipFile(filename="", mode="wb", fileobj=handle, mtime=0) as gz:
            with tarfile.open(fileobj=gz, mode="w|", format=tarfile.USTAR_FORMAT) as dest:
                for name in members:
                    row = tarfile.TarInfo(name)
                    row.mode = 0o755 if name in names else 0o644
                    if name in generated:
                        row.size = len(generated[name])
                        dest.addfile(row, io.BytesIO(generated[name]))
                    else:
                        row.size = inputs[name].stat().st_size
                        with inputs[name].open("rb") as stream:
                            dest.addfile(row, stream)


def inspect(path, target, stamp, hashes, extract_to=None):
    """Check a complete archive. If requested, copy only verified file names into a new directory."""
    expected = hashes | EMBEDDING
    generated = metadata(target, stamp, hashes)
    members = set(expected) | set(META)
    if path.is_symlink() or not path.is_file() or not 0 < path.stat().st_size <= 2*MAX_EXECUTABLE+4*MAX_ASSET:
        raise ValueError("Invalid archive")
    if extract_to is not None:
        extract_to.mkdir(mode=0o700)
        (extract_to / "embedding").mkdir(mode=0o700)
    checked = {}

    def accept(name, size, mode, stream):
        if name not in members or name in checked:
            raise ValueError("Unexpected or duplicate member " + name)
        binary = name in hashes
        limit = MAX_EXECUTABLE if binary else MAX_ASSET if name in EMBEDDING else len(generated[name])
        if not 0 < size <= limit or (mode & 0o7000) or (binary and not mode & 0o100):
            raise ValueError("Invalid member size or mode " + name)
        if name in generated:
            if stream.read(size + 1) != generated[name]:
                raise ValueError("Identity or checksum mismatch " + name)
            checked[name] = dict(sha256=hashlib.sha256(generated[name]).hexdigest(), bytes=size)
            return
        dst = (extract_to / name).open("xb") if extract_to else None
        count = 0
        digest = hashlib.sha256()
        try:
            while chunk := stream.read(1024*1024):
                count += len(chunk)
                if count > size:
                    raise ValueError("Member larger than declared")
                digest.update(chunk)
                if dst:
                    dst.write(chunk)
        finally:
            if dst:
                dst.close()
        if count != size or digest.hexdigest() != expected[name]:
            raise ValueError("Unexpected member bytes " + name)
        checked[name] = dict(sha256=digest.hexdigest(), bytes=count)

    if target.startswith("win32-"):
        with zipfile.ZipFile(path, "r") as package:
            if package.comment or len(package.infolist()) != len(members):
                raise ValueError("Invalid ZIP inventory")
            for info in package.infolist():
                mode = info.external_attr >> 16
                if (info.filename != info.orig_filename or info.flag_bits & 1 or info.is_dir()
                        or stat.S_IFMT(mode) not in (0,stat.S_IFREG) or info.external_attr & 0x10
                        or info.compress_type not in (zipfile.ZIP_DEFLATED, zipfile.ZIP_STORED)):
                    raise ValueError("Invalid ZIP member")
                with package.open(info) as stream:
                    accept(info.filename, info.file_size, mode | 0o100, stream)
    else:
        with tarfile.open(path, "r|gz") as package:
            for info in package:
                if (info.type not in (tarfile.REGTYPE, tarfile.AREGTYPE) or info.issparse()
                        or info.linkname or info.pax_headers):
                    raise ValueError("Invalid tar member")
                stream = package.extractfile(info)
                if stream is None:
                    raise ValueError("Unreadable member")
                with stream:
                    accept(info.name, info.size, info.mode, stream)
    if set(checked) != members:
        raise ValueError("Incomplete package")
    if extract_to is not None:
        for name in binaries(target):
            os.chmod(extract_to / name, 0o755)
        for name, data in generated.items():
            with (extract_to / name).open("xb") as file:
                file.write(data)
    return dict(name=path.name, sha256=sha(path), bytes=path.stat().st_size, members=checked)
