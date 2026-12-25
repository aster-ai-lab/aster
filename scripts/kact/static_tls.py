"""Build the locked K runtime and OpenSSL archives for targets without dlopen."""
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tarfile
import tempfile
import urllib.request

from toolchain import EXE, ROOT, SPEC, STORE, VERSION, sha


def pinned(file, expected):
    if file.is_symlink() or not file.is_file() or sha(file) != expected:
        raise ValueError("Unverified static TLS input " + file.name)
    return file


def sources(temp, spec, archive, folder):
    path = STORE / archive
    if not path.exists():
        local = temp / archive
        with urllib.request.urlopen(spec["url"], timeout=300) as response, local.open("xb") as out:
            shutil.copyfileobj(response, out)
        pinned(local, spec["sha256"]).replace(path)
    with tarfile.open(pinned(path, spec["sha256"]), "r:gz") as contents:
        contents.extractall(temp, filter="data")
    return temp / folder


def tree_digest(root):
    records = {}
    for path in sorted(root.rglob("*")):
        if path.is_symlink():
            raise ValueError("Symlink in static TLS cache")
        if path.is_file() and path != root/"build.json":
            records[path.relative_to(root).as_posix()] = sha(path)
    return records


def cached(name, inputs, build):
    STORE.mkdir(parents=True, exist_ok=True)
    key = hashlib.sha256(json.dumps(inputs, sort_keys=True).encode()).hexdigest()
    dest = STORE / (name + "-" + key)
    if not dest.exists():
        with tempfile.TemporaryDirectory(dir=STORE) as scratch:
            temp = Path(scratch)
            output = temp/"output"
            output.mkdir()
            build(temp, output)
            manifest = dict(inputs=inputs, files=tree_digest(output))
            (output/"build.json").write_text(json.dumps(manifest, sort_keys=True), encoding="utf8")
            try:
                output.rename(dest)
            except OSError:
                if not dest.is_dir():
                    raise
    if dest.is_symlink() or (dest/"build.json").is_symlink() or (
            json.loads((dest/"build.json").read_text()) != dict(inputs=inputs, files=tree_digest(dest))):
        raise ValueError("Static TLS cache differs from its build receipt")
    return dest


def compiler_for(bootstrap, target):
    if target not in SPEC["openssl"]["static"]:
        return bootstrap
    spec = SPEC["klang-runtime"]
    patch = pinned(ROOT / spec["patch"], spec["patch_sha256"])

    def bootstrap_runtime(temp, out):
        source = sources(temp, spec, f"klang-v{VERSION}.tar.gz", f"klang-{VERSION}")
        header = source/"src/runtime/runtime_os.h"
        pinned(header, spec["runtime_os_sha256"])
        with patch.open("rb") as stream:
            subprocess.run(["patch", "-p1", "-F", "0"], stdin=stream, cwd=source, check=True)
        pinned(header, spec["patched_os_sha256"])
        build = temp/"build"
        subprocess.run(["cmake", "-S", source, "-B", build, "-DCMAKE_BUILD_TYPE=Release",
                        "-DCMAKE_C_FLAGS_RELEASE=-O1 -DNDEBUG", "-DK_VERSION="+VERSION,
                        "-DK_BOOTSTRAP_EXE="+str(bootstrap), "-DK_STDLIB_PATH="+str(bootstrap.parent/"stdlib")],
                       check=True)
        subprocess.run(["cmake", "--build", build, "--parallel", "3", "--target", "k"], check=True)
        compiler = out/("k"+EXE)
        shutil.copy2(build/("k"+EXE), compiler)
        # Require the exact emitted runtime after rebuilding the compiler. Never
        # rewrite the C translation unit or change its versioned ABI symbol.
        subprocess.run([compiler, "--emit-runtime", temp/"runtime.c"], check=True)
        pinned(temp/"runtime.c", spec["emitted_sha256"])

    receipt = dict(bootstrap=sha(bootstrap), version=VERSION, inputs=spec)
    return cached("klang-static", receipt, bootstrap_runtime) / ("k"+EXE)


def libraries(target, triple):
    spec = SPEC["openssl"]
    if target not in spec["static"] or triple not in ("aarch64-linux-musl", "x86_64-linux-musl"):
        raise ValueError("Unexpected static TLS target")
    architecture = "aarch64" if target == "linux-arm64-musl" else "x86_64"
    if triple != architecture+"-linux-musl":
        raise ValueError("Mismatched static TLS architecture")
    options = ["linux-"+architecture, "--prefix=/usr", "--openssldir=/etc/ssl", "no-shared", "no-dso",
               "no-module", "no-tests", "no-docs", "no-apps", "no-asm", "no-legacy", "-O2"]
    if subprocess.check_output(["zig", "version"], text=True).strip() != SPEC["zig"]:
        raise ValueError("Wrong Zig version for OpenSSL")

    def build(temp, out):
        folder = "openssl-" + spec["version"]
        source = sources(temp, spec, folder+".tar.gz", folder)
        pinned(source/"LICENSE.txt", spec["notice_sha256"])
        env = {key:os.environ[key] for key in ("PATH","HOME","TMPDIR","ZIG_GLOBAL_CACHE_DIR") if key in os.environ}
        env.update(CC="zig cc -target " + triple, AR="zig ar", RANLIB="zig ranlib", SOURCE_DATE_EPOCH="1796083200")
        subprocess.run(["perl", "./Configure", *options], env=env, cwd=source, check=True)
        subprocess.run(["make", "-s", "-j", "4", "build_libs"], env=env, cwd=source, check=True)
        for name in ("libssl.a", "libcrypto.a"):
            shutil.copy2(source/name, out/name)
        shutil.copytree(source/"include/openssl", out/"include/openssl")

    receipt = dict(zig=SPEC["zig"], target=target, triple=triple, configure=options, openssl=spec)
    return cached("openssl-static-"+target, receipt, build)


def flags(target, triple, runtime):
    root = libraries(target, triple)
    pinned(runtime, SPEC["klang-runtime"]["emitted_sha256"])
    return ["-DK_TLS_STATIC_OPENSSL=1", "-I"+str(root/"include")], [root/"libssl.a", root/"libcrypto.a"]
