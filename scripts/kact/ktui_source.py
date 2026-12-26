"""Stage the platform-independent sources in the pinned KTUI release."""
import hashlib
import io
import tarfile
import tempfile
import urllib.request
from pathlib import Path, PurePosixPath

from toolchain import STORE


VERSION = "v1.0.0"
NAME = f"ktui-{VERSION}-linux-x64"
ARCHIVE = NAME + ".tar.gz"
URL = f"https://github.com/kense-labs/ktui/releases/download/{VERSION}/{ARCHIVE}"
# https://github.com/kense-labs/ktui/releases/expanded_assets/v1.0.0
SHA256 = "df908598e64399f4f25c3145c6063e6f0e9376753da9631102bd71df23ba63a4"
LIMIT = 4 * 1024 * 1024
REQUIRED = {
    "ktui.k", "ktui.build", "k.kcl", "k.lock", "LICENSE", "PALETTE-LICENSE.txt",
    "RATATUI-LICENSE.txt", "UNICODE-LICENSE.txt", "src/infrastructure/native.c",
    "src/infrastructure/posix_input.k", "src/infrastructure/windows_input.k",
}


def verified_source(data):
    if hashlib.sha256(data).hexdigest() != SHA256:
        raise ValueError("KTUI release checksum mismatch")
    files = {}
    with tarfile.open(fileobj=io.BytesIO(data), mode="r:gz") as archive:
        for member in archive:
            path = PurePosixPath(member.name).relative_to(NAME)
            if not member.isdir() and (path.as_posix() in REQUIRED or path.is_relative_to("src")):
                if (not member.isfile() or ".." in path.parts or "\\" in member.name
                        or ":" in member.name or path in files):
                    raise ValueError("Unexpected KTUI source member")
                files[path] = archive.extractfile(member).read()
    missing = REQUIRED.difference(path.as_posix() for path in files)
    if missing:
        raise ValueError(f"Missing KTUI sources: {sorted(missing)}")
    return files


def stage_ktui(destination: Path) -> Path:
    """Extract verified sources only. Never copy or execute the bundled demos."""
    STORE.mkdir(exist_ok=True, parents=True)
    archive = STORE / ARCHIVE
    if archive.is_symlink():
        raise ValueError("Unexpected KTUI archive symlink")
    cached = archive.exists()
    if cached:
        with archive.open("rb") as stream:
            data = stream.read(LIMIT + 1)
    else:
        with urllib.request.urlopen(URL, timeout=120) as stream:
            if not stream.url.startswith("https://"):
                raise ValueError("KTUI requires HTTPS")
            data = stream.read(LIMIT + 1)
    files = verified_source(data)
    if not cached:
        with tempfile.TemporaryDirectory(dir=STORE) as temp:
            downloaded = Path(temp) / ARCHIVE
            downloaded.write_bytes(data)
            downloaded.replace(archive)
    if destination.is_symlink():
        raise ValueError("Unexpected KTUI destination symlink")
    if destination.exists():
        found = set()
        for file in destination.rglob("*"):
            if file.is_symlink():
                raise ValueError("Unexpected KTUI source symlink")
            if not file.is_dir():
                path = PurePosixPath(file.relative_to(destination).as_posix())
                if path not in files or file.read_bytes() != files[path]:
                    raise ValueError(f"Unexpected KTUI source content: {path}")
                found.add(path)
        if found != files.keys():
            raise ValueError("Incomplete KTUI sources")
    else:
        destination.parent.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=destination.parent) as temp:
            source = Path(temp) / "ktui"
            for path, content in files.items():
                output = source / path
                output.parent.mkdir(parents=True, exist_ok=True)
                output.write_bytes(content)
            source.rename(destination)
    return destination


def install_ktui() -> Path:
    return stage_ktui(STORE / f"ktui-{VERSION}")


if __name__ == "__main__":
    print(install_ktui())
