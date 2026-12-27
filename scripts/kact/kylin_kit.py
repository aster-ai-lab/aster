"""Assemble the offline K-only Kylin build kit from local, pinned downloads."""
import argparse
import gzip
import shutil
import subprocess
import sys
import tarfile
import tempfile
from pathlib import Path

import ktui_source
from candidate import checked_assets, notice_inputs, output
from static_tls import pinned
from toolchain import CONFIG, ROOT, SPEC, VERSION, sha
from tui_pair import PAGER_ASSETS

GUEST = {
    # CPython 3.12.16+20261110 x86_64 GNU and Debian libc6 2.36-9+deb12u15 amd64.
    "python.tgz": "6a9e62dad033790aef722dbd370e0ce76ce17b73627ba3ae679f537049350b39",
    "compiler-libc.deb": "292f3899f35d62b04d97a519d099ed474bcf8208b4c2a367a80ed577810c2064",
}
SCRIPTS = ("build.py", "start.sh", "verify.py", "verify.sh", "k_pty.py")
MODULES = ("candidate", "cli_archive", "cli_pair", "cross", "ktui_source", "pair_probe",
           "pair_runtime", "quickjs_source", "replay", "static_tls", "toolchain", "tui_pair")


def source_archive(project, deps, path):
    lock = CONFIG / f"klang-v{VERSION}.sha256"
    pins = {name: digest for digest, name in (line.split() for line in lock.read_text().splitlines())}
    compiler = f"klang-v{VERSION}-linux-x64.tar.gz"
    quickjs = SPEC["quickjs-ng"]
    downloads = {compiler: pins[compiler], ktui_source.ARCHIVE: ktui_source.SHA256,
                 f"quickjs-ng-{quickjs['version']}.zip": quickjs["sha256"]}
    store = project / "target/k-toolchain"
    store.mkdir(parents=True)
    for name, digest in downloads.items():
        shutil.copyfile(pinned(deps / name, digest), store / name)
    ktui_source.verified_source((store / ktui_source.ARCHIVE).read_bytes())

    # Run the native builder's input checks in a private tree. On a fresh
    # checkout source_identity() extracts the pinned QuickJS C source here.
    paths = [*PAGER_ASSETS, "LICENSE", "apps/aster/Cargo.toml", "scripts/check-glibc-symbols.py",
             "k/k.kcl", "k/k.lock", "k/packages/aster_js/.gitignore", *notice_inputs(),
             SPEC["klang-runtime"]["patch"], ".kact/products.json", lock.relative_to(ROOT)]
    paths.extend(f"scripts/kact/{name}.py" for name in MODULES)
    paths.extend(asset.relative_to(ROOT) for asset in checked_assets())
    for folder in ("k/apps", "k/packages"):
        paths.extend(f.relative_to(ROOT) for f in (ROOT / folder).rglob("*") if f.suffix in (".k", ".build"))
    for name in paths:
        (project / name).parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(ROOT / name, project / name)
    subprocess.run([sys.executable, "-EsB", "-c", "from tui_pair import source_identity; source_identity()"],
                   cwd=project / "scripts/kact", check=True)

    with (path.open("wb") as sink,
          gzip.GzipFile(filename="", fileobj=sink, mode="wb", mtime=0, compresslevel=2) as gz,
          tarfile.open(fileobj=gz, mode="w|") as archive):
        for file in sorted(project.rglob("*")):
            if file.is_file():
                info = tarfile.TarInfo(file.relative_to(project).as_posix())
                info.size = file.stat().st_size
                with file.open("rb") as stream:
                    archive.addfile(info, stream)


def create(destination, deps):
    if destination.exists():
        raise FileExistsError(destination)
    revision = output("git", "rev-parse", "HEAD")
    destination.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=destination.parent) as temp:
        kit = Path(temp) / "kit"
        kit.mkdir()
        for name, digest in GUEST.items():
            shutil.copyfile(pinned(deps / name, digest), kit / name)
        for name in SCRIPTS:
            shutil.copyfile(Path(__file__).with_name("kylin") / name, kit / name)
        source_archive(Path(temp) / "src", deps, kit / "source.tgz")
        (kit / "revision").write_text(revision + "\n")
        sums = "".join(f"{sha(file)}  {file.name}\n" for file in sorted(kit.iterdir()))
        (kit / "SHA256SUMS").write_text(sums)
        for file in kit.iterdir():
            file.chmod(0o644)
        kit.chmod(0o755)
        kit.rename(destination)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("destination", type=Path)
    parser.add_argument("dependencies", type=Path)
    args = parser.parse_args()
    create(args.destination, args.dependencies)
