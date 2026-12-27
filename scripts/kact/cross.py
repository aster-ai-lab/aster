"""Compile the K compiler's application and runtime with Zig for foreign targets."""
import hashlib
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tempfile
import urllib.request
import zipfile

from toolchain import ROOT, SPEC, STORE, VERSION, sha
import static_tls

TRIPLES = {
    "darwin-x64": "x86_64-apple-macos13",
    "linux-x64": "x86_64-linux-gnu.2.31",
    "linux-arm64": "aarch64-linux-gnu.2.31",
    "linux-x64-musl": "x86_64-linux-musl",
    "linux-arm64-musl": "aarch64-linux-musl",
    "win32-x64": "x86_64-windows-gnu",
    "win32-arm64": "aarch64-windows-gnu",
}
LINUX = tuple(t for t in TRIPLES if t.startswith("linux-"))
KTUI_TARGETS = (*LINUX, "win32-x64")


def sqlite_source(tree, target):
    """Verify both the official SQLite ZIP and the only member we compile."""
    spec = SPEC["sqlite"]
    if target not in spec["targets"]:
        raise ValueError(f"SQLite is not pinned for {target}")
    archive = STORE / spec["url"].rsplit("/", 1)[1]
    STORE.mkdir(exist_ok=True, parents=True)
    if archive.exists():
        data = archive.read_bytes()
    else:
        with urllib.request.urlopen(spec["url"], timeout=120) as response:
            if not response.url.startswith("https://"):
                raise ValueError("SQLite requires HTTPS")
            data = response.read(5 * 1024 * 1024)
    if hashlib.sha3_256(data).hexdigest() != spec["sha3_256"]:
        raise ValueError("SQLite archive checksum mismatch")
    if not archive.exists():
        temp = tree / archive.name
        temp.write_bytes(data)
        temp.replace(archive)
    with zipfile.ZipFile(archive) as package:
        path = tree / "sqlite3.c"
        path.write_bytes(package.read(f"{archive.stem}/sqlite3.c"))
    if sha(path) != spec["source_sha256"]:
        raise ValueError("SQLite source checksum mismatch")
    return path


def compile_for(compiler, tree, target, binary, *, ktui=False):
    # The CLI embeds the K server for `agent serve`. Both binaries link its JS runtime.
    quickjs = tree.parents[1] / "packages/aster_js/quickjs-amalgam.c"
    if quickjs.is_symlink() or sha(quickjs) != SPEC["quickjs-ng"]["source_sha256"]:
        raise ValueError("Unverified QuickJS cross build input")
    native = [quickjs]
    if ktui:
        if target not in KTUI_TARGETS:
            raise ValueError("Unsupported KTUI cross target")
        # k build emits klang.h for package C sources. k -o does not, so
        # take this header from the same pinned source used for the runtime.
        with tempfile.TemporaryDirectory(dir=tree) as temp:
            source = static_tls.sources(Path(temp), SPEC["klang-runtime"],
                                        f"klang-v{VERSION}.tar.gz", f"klang-{VERSION}")
            shutil.copyfile(source / "src/runtime/klang.h", tree / "klang.h")
        terminal = tree.parents[1] / "packages/ktui/src/infrastructure/native.c"
        native.append(terminal)
    generated = tree / ("client.c" if ktui else "agent.c")
    # Keep the K runtime in its own translation unit, as native k build
    # does. The runtime and direct system API bindings include OS headers
    # with platform-specific declarations.
    runtime = tree / "runtime.c"
    subprocess.run([compiler, "--emit-runtime", runtime], cwd=tree, check=True)
    subprocess.run([compiler, "-o", generated, tree / "main.k"], cwd=tree, check=True)
    if target == "darwin-x64":
        subprocess.run(["xcrun", "clang", "-target", TRIPLES[target], "-O2", generated, runtime, *native,
                        "-o", binary, "-lm", "-pthread", "-lsqlite3"], check=True)
        if subprocess.check_output(["lipo", "-archs", binary], text=True).strip() != "x86_64":
            raise ValueError("Incorrect macOS architecture")
        return
    version = subprocess.check_output(["zig", "version"], text=True).strip()
    if version != SPEC["zig"]:
        raise ValueError(f"Expected Zig {SPEC['zig']}, found {version}")
    flags = ["-static", "-Wl,-z,relro", "-Wl,-z,now"] if target.endswith("-musl") else []
    if ktui:
        flags.extend(["-I" + str(tree), "-I" + str(terminal.parent)])
    if target == "linux-x64-musl":
        flags.append("-fPIC")
    if target.startswith("linux"):
        flags.append("-D_GNU_SOURCE=1")
    libs = ["-lm", "-pthread"]
    if target.endswith("-musl"):
        macros, archives = static_tls.flags(target, TRIPLES[target], runtime)
        flags.extend(macros)
        libs = [*archives, *libs]
    if target.startswith("win32"):
        # Zig otherwise leaves .pdb files alongside the two distribution binaries.
        flags.append("-s")
        libs.extend(["-lws2_32", "-lwinhttp", "-lsecur32", "-lbcrypt", "-lcrypt32", "-ladvapi32", "-liphlpapi"])
    subprocess.run(["zig", "cc", "-target", TRIPLES[target], "-O2", "-fno-sanitize=undefined",
                    "-DSQLITE_OMIT_LOAD_EXTENSION", "-DSQLITE_THREADSAFE=1", "-DSQLITE_DQS=0",
                    *flags, generated, runtime, *native, sqlite_source(tree, target), "-o", binary, *libs], check=True)
    data = binary.read_bytes()
    arm = "arm64" in target
    if target.startswith("win32"):
        offset = struct.unpack_from("<I", data, 60)[0]
        if (data[:2] != b"MZ" or data[offset:offset+4] != b"PE\0\0"
                or struct.unpack_from("<H", data, offset+4)[0] != (0xaa64 if arm else 0x8664)):
            raise ValueError("Incorrect Windows PE architecture")
        return
    machine = 183 if arm else 62
    if data[:6] != b"\x7fELF\x02\x01" or struct.unpack_from("<H", data, 18)[0] != machine:
        raise ValueError("Incorrect Linux ELF architecture")
    readelf = shutil.which("readelf") or shutil.which("llvm-readelf")
    if not readelf:
        raise ValueError("Add readelf or llvm-readelf to PATH")
    if target.endswith("-musl"):
        sys.path.insert(0, str(ROOT / "tests"))
        from acp_musl import check_elf, check_no_glibc, check_no_ubsan
        check_elf(data, machine)
        check_no_ubsan(data)
        check_no_glibc(subprocess.check_output([readelf, "--version-info", binary], text=True))
        if ("OpenSSL " + SPEC["openssl"]["version"]).encode() not in data:
            raise ValueError("Static TLS version missing from musl executable")
    else:
        subprocess.run([sys.executable, ROOT / "scripts/check-glibc-symbols.py",
                        "--readelf", readelf, "--max", "2.31", binary], check=True)
