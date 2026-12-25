"""Fetch the pinned QuickJS-NG VM for static linking. Do not include qjs or its libc bindings."""
import hashlib
import io
import tempfile
import urllib.request
import zipfile
from pathlib import Path

from toolchain import ROOT, SPEC, STORE, sha


def verified_source(data, spec):
    if hashlib.sha256(data).hexdigest() != spec["sha256"]:
        raise ValueError("QuickJS archive checksum mismatch")
    with zipfile.ZipFile(io.BytesIO(data)) as archive:
        source = archive.read("quickjs-amalgam.c")
    if hashlib.sha256(source).hexdigest() != spec["source_sha256"]:
        raise ValueError("QuickJS source checksum mismatch")
    return source


def install_quickjs():
    spec = SPEC["quickjs-ng"]
    package = ROOT / "k" / "packages" / "aster_js"
    path = package / "quickjs-amalgam.c"
    if path.is_symlink() or package.is_symlink():
        raise ValueError("Unexpected QuickJS source symlink")
    if path.exists():
        if sha(path) != spec["source_sha256"]:
            raise ValueError("Unverified QuickJS source")
        return path
    STORE.mkdir(exist_ok=True, parents=True)
    cache = STORE / ("quickjs-ng-" + spec["version"] + ".zip")
    if cache.exists():
        data = cache.read_bytes()
    else:
        with urllib.request.urlopen(spec["url"], timeout=120) as response:
            if not response.url.startswith("https://"):
                raise ValueError("QuickJS requires HTTPS")
            data = response.read(5 * 1024 * 1024)
    source = verified_source(data, spec)
    with tempfile.TemporaryDirectory(dir=STORE) as temp:
        if not cache.exists():
            archive = Path(temp) / cache.name
            archive.write_bytes(data)
            archive.replace(cache)
        staged = Path(temp) / path.name
        staged.write_bytes(source)
        staged.replace(path)
    return path


if __name__ == "__main__":
    print(install_quickjs())
