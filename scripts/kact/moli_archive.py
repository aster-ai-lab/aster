"""Compare a pinned local release against K's installer without running Moli."""
import argparse
import json
import os
from pathlib import Path, PurePosixPath
import shutil
import subprocess
import tarfile
import tempfile
import zipfile

from candidate import dump, source_identity
from toolchain import ARCH, EXE, ROOT, SYSTEM, install, sha


MANIFEST = ROOT/"crates/code/core/resources/moli-runtime-manifest.json"
ENTRY = ROOT/"k/verification/moli/archive.k"


def member_hash(path):
    archive = zipfile.ZipFile if EXE else tarfile.open
    with archive(path) as package:
        items = package.infolist() if EXE else package.getmembers()
        matches = [item for item in items if PurePosixPath(item.filename if EXE else item.name).name == "moli"+EXE]
        if len(matches) != 1 or (not EXE and not matches[0].isfile()):
            raise ValueError("Expected exactly one executable in the archive")
        member = matches[0]
        size = member.file_size if EXE else member.size
        if not 0 < size <= 256 * 1024 * 1024:
            raise ValueError("Unexpected executable size")
        with (package.open(member) if EXE else package.extractfile(member)) as stream:
            import hashlib
            digest = hashlib.sha256()
            while chunk := stream.read(1024 * 1024):
                digest.update(chunk)
            return digest.hexdigest(), size


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--archive", type=Path, required=True)
    ap.add_argument("--out", type=Path, required=True)
    args = ap.parse_args()
    target = {"arm64": "aarch64", "x64": "x86_64"}[ARCH] + "-" + {
        "darwin": "apple-darwin", "linux": "unknown-linux-gnu", "win32": "pc-windows-msvc"}[SYSTEM]
    manifest = json.loads(MANIFEST.read_bytes())
    asset = manifest["assets"][target]
    compiler = install()
    sources = source_identity()[1]
    files = {p: sha(p) for p in (ENTRY, MANIFEST, Path(__file__))}
    args.out.mkdir(parents=True)
    with tempfile.TemporaryDirectory(dir=args.out.resolve()) as temp:
        work = Path(temp)
        path = work/("release.zip" if EXE else "release.tar.gz")
        if not 0 < args.archive.stat().st_size <= 128 * 1024 * 1024:
            raise ValueError("Unexpected archive size")
        shutil.copyfile(args.archive, path)
        if sha(path) != asset["sha256"]:
            raise ValueError("Archive differs from the pinned manifest")
        digest, size = member_hash(path)
        probe = work/("verify-release"+EXE)
        subprocess.run([compiler, "build", ENTRY.relative_to(ROOT/"k"), "--debug", "-o", probe],
                       cwd=ROOT/"k", check=True, timeout=900)
        env = {key: os.environ[key] for key in ("SystemRoot", "WINDIR") if key in os.environ}
        env.update(PATH="", HOME=temp, TMPDIR=temp, USERPROFILE=temp, TEMP=temp, TMP=temp)
        output = subprocess.check_output([probe], cwd=work, env=env, timeout=300)
        receipt = dict(schema="aster/moli-runtime-receipt/v1", version=manifest["version"], target=target,
                       archive_sha256=asset["sha256"], binary_sha256=digest)
        if json.loads(output) != receipt or source_identity()[1] != sources or any(sha(p) != v for p, v in files.items()):
            raise ValueError("Moli receipt mismatch or changed inputs")
        dump(args.out/"archive.json", dict(schema="aster.k.moli-archive.v1", receipt=receipt, k_sources=sources,
             inputs={p.resolve().relative_to(ROOT).as_posix(): h for p, h in files.items()},
             compiler=sha(compiler), verifier=sha(probe), archive_bytes=path.stat().st_size,
             binary_bytes=size, executed=False, release_eligible=False))
        print("Verified", target, size, "bytes")


if __name__ == "__main__":
    main()
