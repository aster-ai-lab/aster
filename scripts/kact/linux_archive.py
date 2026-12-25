"""Use an ELF-capable archiver for Linux native dependencies built on macOS."""
from contextlib import contextmanager
import os
import shutil
import sys

from toolchain import TARGET


@contextmanager
def archive_tools(platform, host=TARGET):
    if not (host.startswith("darwin-") and platform.startswith("linux-")):
        yield
        return
    # cargo-zigbuild selects the C compiler. Autoconf in tikv-jemalloc-sys
    # separately probes AR and otherwise picks Apple's Mach-O-only /usr/bin/ar.
    path = os.pathsep.join([os.environ.get("PATH") or os.defpath, "/opt/homebrew/opt/llvm/bin", "/usr/local/opt/llvm/bin"])
    # K also needs llvm-readelf to check ELF symbols after linking.
    tools = {"PATH": path}
    for key, name in (("AR", "llvm-ar"), ("RANLIB", "llvm-ranlib")):
        executable = shutil.which(name, path=path)
        if not executable:
            raise RuntimeError(f"Linux cross-builds on macOS require {name} in PATH or Homebrew LLVM")
        tools[key] = executable
    if platform in ("linux-x64-musl", "linux-arm64-musl"):
        # Mirror the sqlite-vec compatibility flags in release-aster-cli.yml.
        from cli_archive import TARGETS
        triple = TARGETS[platform].replace("-", "_")
        aliases = " ".join(f"-Du_int{bits}_t=uint{bits}_t" for bits in (8, 16, 64))
        for kind in ("CFLAGS", "CXXFLAGS"):
            key = f"{kind}_{triple}"
            tools[key] = (os.environ.get(key, "") + " " + aliases).strip()
    old = {key:os.environ.get(key) for key in tools}
    try:
        os.environ.update(tools)
        yield
    finally:
        for key, value in old.items():
            if value is None:
                os.environ.pop(key, None)
            else:
                os.environ[key] = value


if __name__ == "__main__":
    import cli_pair
    import argparse
    parser = argparse.ArgumentParser(add_help=False, allow_abbrev=False)
    parser.add_argument("--target", default=TARGET)
    args, _ = parser.parse_known_args(sys.argv[1:])
    with archive_tools(args.target):
        cli_pair.main()
