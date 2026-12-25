"""Audit an archived ACP without executing it. Dynamic loading and stripped static code need separate checks."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import subprocess
import tempfile

from cli_archive import TARGETS, binaries, inspect
from qualification import require, unique
from toolchain import ROOT, SPEC, sha


def check_imports(target, text):
    arm = TARGETS[target].startswith("aarch64")
    os = target.split("-")[0]
    if os == "darwin":
        fmt = "Mach-O arm64" if arm else "Mach-O 64-bit x86-64"
        required = "/usr/lib/libSystem.B.dylib"
        allowed = {required, "/usr/lib/libsqlite3.dylib"}
    elif os == "linux":
        fmt = "elf64-littleaarch64" if arm else "elf64-x86-64"
        required = "libc.so.6"
        allowed = {required, "libdl.so.2", "libm.so.6", "libpthread.so.0",
                   "ld-linux-aarch64.so.1" if arm else "ld-linux-x86-64.so.2"}
        if target.endswith("-musl"):
            required, allowed = None, set()
    else:
        fmt = "COFF-ARM64" if arm else "COFF-x86-64"
        required = "kernel32.dll"
        allowed = {required} | {"api-ms-win-crt-"+s+"-l1-1-0.dll" for s in
            "convert environment filesystem heap locale math private runtime stdio string time utility".split()}
    for field, expected in [("Format",fmt), ("Arch","aarch64" if arm else "x86_64"), ("AddressSize","64bit")]:
        require(re.findall("^"+field+r": (.+)$", text, re.M) == [expected], "wrong_"+field)
    blocks = re.findall(r"^NeededLibraries \[\n((?:  [^\n]+\n)*)\]$", text, re.M)
    require(len(blocks) == 1, "missing_or_ambiguous_library_list")
    names = [s[2:] for s in blocks[0].splitlines()]
    actual = {n.lower() if os == "win32" else n for n in names}
    require(actual <= allowed and (not required or required in actual), "unexpected_ACP_dependencies")
    return sorted(names)


def check_symbols(symbols):
    require(not re.search(r"\b_*rust_(?:eh_personality|alloc|dealloc|start|panic)|"
                          r"\b_*(?:ZN|R)\w*\d+aster_(?:core|acp)", symbols), "Rust_backend_symbol")


def audit(folder, pair):
    def read(path):
        return json.loads(path.read_bytes(), object_pairs_hook=unique)
    receipt = read(folder/"receipt.json")
    inputs = read(pair/"cli-input.json")
    target = receipt["target"]
    require(target == inputs["target"] and receipt["profile"] == "release-dist"
            and sha(pair/"cli-input.json") == receipt["cli_manifest_sha256"], "input_identity")
    sources = inputs["k_sources"]
    digest = hashlib.sha256(json.dumps(sources, sort_keys=True).encode()).hexdigest()
    require(digest == inputs["k_digest"] == receipt["k_digest"], "wrong_k_sources")
    require("apps/aster" in inputs["client_graph"] and
            not {"crates/code/core", "apps/aster-acp", "crates/code/acp",
                 "crates/rust-reference/core", "crates/rust-reference/acp"}.intersection(inputs["client_graph"]),
            "unexpected_client_graph")
    require("k/apps/aster-acp/main.k" in sources and "k/packages/aster_core/agent.k" in sources,
            "missing_K_entrypoints")
    quickjs = "k/packages/aster_js/quickjs-amalgam.c"
    require(sources.get(quickjs) == SPEC["quickjs-ng"]["source_sha256"], "quickjs_source")
    builds = {
        "k/packages/aster_js/aster_js.build": "0655ac5eafa0c6ee76630230aaf994d34fd203a70be07024b9501aaebe90748a",
        "k/packages/aster_sqlite/aster_sqlite.build": "cfb3178828584032a0abc309ee167a2b6f2744dc7bfde5b77fb43849604acdd2",
    }
    for name, pin in builds.items():
        require(sources.get(name) == sha(ROOT/name) == pin, "changed_native_build")
    require(all(n.endswith(".k") or n in {quickjs,"k/packages/aster_js/aster_js.build",
                "k/packages/aster_sqlite/aster_sqlite.build"}
                for n in sources if n.startswith(("k/apps/", "k/packages/"))), "foreign_backend_source")
    archive = receipt["archive"]
    require(Path(archive["name"]).name == archive["name"], "invalid_archive_name")
    names = binaries(target)
    hashes = {n:archive["members"][n]["sha256"] for n in names}
    with tempfile.TemporaryDirectory() as tmp:
        dest = Path(tmp)/"bin"
        require(inspect(folder/archive["name"],target,receipt["build_id"],hashes,dest) == archive, "archive_changed")
        agent = dest/names[1]
        output = subprocess.check_output(["llvm-readobj","--needed-libs",agent],text=True,timeout=60)
        libraries = check_imports(target,output)
        symbols = subprocess.check_output(["llvm-nm",agent],text=True,timeout=60,stderr=subprocess.PIPE)
        check_symbols(symbols)
        require(sha(agent) == hashes[names[1]], "changed_agent")
    return dict(target=target, k_digest=digest, agent=hashes[names[1]], receipt=sha(folder/"receipt.json"),
                libraries=libraries, symbol_lines=len(symbols.splitlines()), runner=sha(Path(__file__)),
                scope="Declared sources, direct imports and available symbols only", release_eligible=False)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path)
    parser.add_argument("pair", type=Path)
    parser.add_argument("out", type=Path)
    args = parser.parse_args()
    result = audit(args.archive,args.pair)
    args.out.parent.mkdir(exist_ok=True,parents=True)
    with args.out.open("x") as f:
        json.dump(result,f,indent=2)
        f.write("\n")
    print(result["target"],result["libraries"],result["symbol_lines"])
