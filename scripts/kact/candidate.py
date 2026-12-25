"""Build an isolated native K candidate and run the ACP text transport probe."""
import argparse
import hashlib
import json
import os
import shutil
import subprocess
import tempfile
from pathlib import Path

from cross import TRIPLES, compile_for
from quickjs_source import install_quickjs
from replay import cli_probe, interactive_probe, probe
import static_tls
from toolchain import CONFIG, EXE, ROOT, SPEC, TARGET, VERSION, install, sha


def output(*args):
    return subprocess.check_output(args, cwd=ROOT, text=True, timeout=90).strip()


def dump(path, value):
    path.write_text(json.dumps(value, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")


ASSETS = ROOT / "crates/embedding/assets"
ASSET_PINS = {
    "potion-code-16M-v2.config.json": "148e5691a6fcc553437156859701fba017a1ba5d340b170f17e0f3668fb861a7",
    "potion-code-16M-v2.tokenizer.json": "107bbdcbad4bff1d299b7a4c3a2fb17c52890688b7dd0e4c9deab79d3c4f3d45",
    "potion-code-16M-v2.safetensors": "75cf7a6c2171b230ad19b1e7d8e0b1aee86da5a02af8e7cacedd9921d227623c",
}


def checked_assets():
    for name, expected in sorted(ASSET_PINS.items()):
        path = ASSETS / name
        if path.is_symlink() or sha(path) != expected:
            raise ValueError(f"Unverified offline asset {name}")
        yield path


def link_sqlite(isolated):
    # Foreign targets are linked by cross.py. Keep one set of K declarations
    # so that the statically linked and OS-loaded APIs cannot drift.
    package = isolated / "packages" / "aster_sqlite"
    file = package / "aster_sqlite.k"
    before, marker, tail = file.read_text("utf-8").partition('extern "sqlite3" {\n')
    rows, closing, after = tail.partition("\n}\n")
    if not marker or not closing or not rows or any(
            not row.startswith("    fn ") or ' = "sqlite3_' not in row or not row.endswith('";')
            for row in rows.splitlines()):
        raise ValueError("Unexpected K SQLite binding declarations")
    file.write_text(before + rows.replace("    fn ", "extern fn ") + "\n" + after, encoding="utf-8")
    (package / "aster_sqlite.build").unlink()


def select_modules(compiler, isolated, target, bundled, *, cross_link=False):
    changes = []
    if target == "darwin-x64":
        # On Intel the unsuffixed Darwin symbols use the old 32-bit inode layout.
        changes.append(("aster_os/posix.k", '= "fstat";', '= "fstat64";'))
        changes.append(("aster_os/posix.k", '= "lstat";', '= "lstat64";'))
        changes.append(("aster_os/volumes_macos.k", '= "statfs";', '= "statfs64";'))
        changes.append(("aster_os/volumes_macos.k", '= "getfsstat";', '= "getfsstat64";'))
    if target.endswith("-musl"):
        changes.append(("aster_moli/manifest.k", "const MUSL = false;", "const MUSL = true;"))
    if target.startswith("linux"):
        changes.append(("aster_os/aster_os.k", "import .volumes_macos;", "import .volumes_linux;"))
        changes.append(("aster_os/aster_os.k", "import .self_macos;", "import .self_linux;"))
    if target.startswith("win32"):
        changes.append(("aster_os/aster_os.k", "import .directory_posix;", "import .directory_windows;"))
        changes.append(("aster_os/aster_os.k", "import .posix;", "import .windows;"))
        changes.append(("aster_os/aster_os.k", "import .duplex_posix;", "import .duplex_windows;"))
        changes.append(("aster_os/aster_os.k", "import .child_posix;", "import .child_windows;"))
        changes.append(("aster_http/aster_http.k", "import .client_posix;", "import .client_windows;"))
        changes.append(("aster_http/aster_http.k", "import .flow_posix;", "import .flow_windows;"))
        changes.append(("aster_web/resolve.k", "import .pinned_posix;", "import .pinned_windows;"))
        changes.append(("aster_core/goal.k", "import .planning_http;", "import .planning_windows;"))
        changes.append(("aster_os/aster_os.k", "import .volumes_macos;", "import .volumes_windows;"))
        changes.append(("aster_os/aster_os.k", "import .self_macos;", "import .self_windows;"))
    if bundled:
        changes.append(("aster_embedding/aster_embedding.k", "import .directory;", "import .bundled;"))
    for name, old, new in changes:
        file = isolated / "packages" / name
        source = file.read_text("utf-8")
        if source.count(old) != 1:
            raise ValueError(f"Missing or ambiguous target switch {old}")
        file.write_text(source.replace(old, new), encoding="utf-8")
    if cross_link:
        link_sqlite(isolated)
    if changes or cross_link:
        subprocess.run([compiler, "lock", "--offline"], cwd=isolated, check=True)
    subprocess.run([compiler, "lock", "--offline", "--locked"], cwd=isolated, check=True)
    return sha(isolated / "k.lock")


def checked_notice(binary=None):
    spec = SPEC["quickjs-ng"]
    embedded = binary.read_bytes() if binary is not None else None
    for name, digest in notice_inputs().items():
        notice = static_tls.pinned(ROOT/name, digest)
        if embedded is not None and notice.read_bytes() not in embedded:
            raise ValueError("Missing third-party notice " + name)
    return ROOT/spec["notice"]


def notice_inputs():
    return {**SPEC["klang-runtime"]["notices"],
            **{spec["notice"]:spec["notice_sha256"] for spec in (SPEC["quickjs-ng"], SPEC["openssl"])}}


def source_identity():
    project = ROOT / "k"
    runtime = SPEC["klang-runtime"]
    patch = static_tls.pinned(ROOT/runtime["patch"], runtime["patch_sha256"])
    notices = [static_tls.pinned(ROOT/name, digest) for name, digest in notice_inputs().items()]
    files = [install_quickjs(), *notices, patch, CONFIG / "products.json", project / "k.kcl", project / "k.lock", CONFIG / f"klang-v{VERSION}.sha256",
             *checked_assets(), *(path for folder in ("apps", "packages")
                                  for ext in ("*.k", "*.build")
                                  for path in sorted((project / folder).rglob(ext)))]
    sources = {p.relative_to(ROOT).as_posix(): sha(p) for p in files}
    digest = hashlib.sha256(json.dumps(sources, sort_keys=True).encode()).hexdigest()
    return sources, digest


def build(directory, cross, *, bundled=True, pair_inputs=None, standalone=False):
    target = cross or TARGET
    compiler = static_tls.compiler_for(install(), target)
    project = ROOT / "k"
    subprocess.run([compiler, "lock", "--locked", "--offline"], cwd=project, check=True)
    sources, digest = source_identity()
    if standalone:
        if not bundled or pair_inputs is not None:
            raise ValueError("Standalone ACP requires bundled assets and no CLI identity")
        identity = f"aster-k-acp-v1:{digest}:{target}"
    elif pair_inputs is not None:
        if pair_inputs.platform != target or pair_inputs.bundled != bundled or pair_inputs.k_digest != digest:
            raise ValueError("Pair inputs must match the candidate, embedding mode and target")
        identity = pair_inputs.stamp()
    else:
        identity = f"aster-k-candidate-v1:{digest}:{target}"
    binary = directory / ("aster-acp.exe" if target.startswith("win32") else "aster-acp")
    with tempfile.TemporaryDirectory(dir=directory) as temp:
        isolated = Path(temp) / "k"
        for source in sources:
            if source.startswith(("k/", "crates/embedding/assets/")):
                destination = Path(temp) / source
                destination.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(ROOT / source, destination)
                if sha(destination) != sources[source]:
                    raise ValueError(f"Candidate source changed: {source}")
        # The JS package ignore file participates in the verified package lock.
        # Preserve it even when the target needs no module substitutions.
        ignore = Path("packages/aster_js/.gitignore")
        shutil.copyfile(project / ignore, isolated / ignore)
        target_lock = select_modules(compiler, isolated, target, bundled, cross_link=bool(cross))
        if not bundled:
            (directory / "embedding").mkdir()
            for asset in checked_assets():
                shutil.copyfile(asset, directory / "embedding" / asset.name)
        tree = isolated / "apps/aster-acp"
        main = tree / "main.k"
        code = main.read_text(encoding="utf-8")
        if code.count('"unpaired-k-development"') != 1:
            raise ValueError("Missing or ambiguous K build stamp")
        code = code.replace('"unpaired-k-development"', json.dumps(identity))
        main.write_text(code, encoding="utf-8")
        if cross:
            compile_for(compiler, tree, target, binary)
        else:
            subprocess.run([compiler, "build", main, "-o", binary, "--offline"], cwd=isolated, check=True)
    if not cross and output(binary, "--build-id") != identity:
        raise ValueError("K candidate identity mismatch")
    checked_notice(binary)
    if any(sha(ROOT / path) != pin for path, pin in sources.items()):
        raise ValueError("Sources changed during build")
    return binary, dict(compiler=sha(compiler), build_id=identity, sources=sources,
                        target_lock_sha256=target_lock, bundled_embedding=bundled)


def pair(directory, base=None):
    base = base or Path(os.environ.get("CARGO_TARGET_DIR", ROOT / "target")) / "debug"
    aster, acp = [base / (name + EXE) for name in ("aster", "aster-acp")]
    identity = output(aster, "--build-id")
    if not identity.startswith("aster-cli-pair-v1:") or output(acp, "--build-id") != identity:
        raise ValueError("Rust TUI and ACP are not a matched pair")
    manifest = dict(schema="aster.code.lh.candidate.v1", build_id=identity)
    for name, path in [("aster", aster), ("acp", acp)]:
        path = path.resolve(strict=True)
        manifest[name] = dict(path=str(path), bytes=path.stat().st_size, sha256=sha(path))
    dump(directory / "rust-candidate.json", manifest)
    return acp, manifest


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("action", choices=["doctor", "smoke", "ab", "build"])
    parser.add_argument("--existing-pair", action="store_true",
                        help="Local comparison only. Use the already built debug pair.")
    parser.add_argument("--cross", choices=TRIPLES)
    parser.add_argument("--baseline-dir", type=Path, help="Frozen directory containing the matched Rust pair")
    args = parser.parse_args()
    if args.cross and args.action != "build":
        parser.error("--cross supports compile-only builds")
    target = args.cross or TARGET
    if args.action == "doctor":
        if output("kact", "--version") != "kact " + SPEC["kact"]:
            raise SystemExit("Unexpected kact version")
        for workflow in (CONFIG / "compare.yml", ROOT / ".github/workflows/k-candidate.yml"):
            subprocess.run(["kact", "--validate", "-W", workflow], check=True, cwd=ROOT)
        for name, product in SPEC["products"].items():
            print(name, *product["targets"])
            subprocess.run(["kact", "--validate", "-W", ROOT / ".github/workflows" / product["workflow"]],
                           check=True, cwd=ROOT)
        install()
        return
    if args.baseline_dir and not (args.action == "ab" and args.existing_pair):
        parser.error("--baseline-dir requires ab --existing-pair")
    if args.action == "ab" and not args.existing_pair:
        subprocess.run(["cargo", "build", "--locked", "-p", "aster", "-p", "aster-acp",
                        "--bin", "aster", "--bin", "aster-acp"], check=True, cwd=ROOT)
    base = ROOT / "target" / "k-candidates" / target
    base.mkdir(exist_ok=True, parents=True)
    run = Path(tempfile.mkdtemp(dir=base, prefix="run-"))
    print("Candidate directory", run, flush=True)
    binary, info = build(run, args.cross)
    report = dict(schema="aster.k.transport.v1", target=target, source_head=output("git", "rev-parse", "HEAD"),
                  product="aster-acp", release_eligible=False, scope="development", k=info)
    info.update(path=str(binary), sha256=sha(binary), version=None if args.cross else output(binary, "--version"))
    if args.cross:
        report.update(compiler_target=TRIPLES[target], runtime_tested=False)
        report["cc"] = (output("xcrun", "clang", "--version").splitlines()[0]
                        if target == "darwin-x64" else "zig " + SPEC["zig"])
    dump(run / "build.json", report)
    if args.action == "build":
        return
    results = {}
    if args.action == "ab":
        rust, manifest = pair(run, args.baseline_dir.resolve() if args.baseline_dir else None)
        report["baseline"] = "existing" if args.existing_pair else "rebuilt"
        if manifest["acp"]["sha256"] == info["sha256"]:
            raise ValueError("Both arms use the same executable")
        arms = [("A", rust), ("B", binary), ("B", binary), ("A", rust)]
    else:
        arms = [("B", binary)]
    for arm, exe in arms:
        result = probe(exe, arm == "B")
        expected = info if arm == "B" else manifest["acp"]
        if result["sha256"] != expected["sha256"]:
            raise ValueError("Tested file differs from build manifest")
        results.setdefault(arm, []).append(result)
        dump(run / "observations.json", results)
    reference = results["B"][0]
    if any(item["contract"] != reference["contract"] for group in results.values() for item in group):
        raise ValueError("Transport contract differs")
    if "A" in results:
        client = Path(manifest["aster"]["path"])
        if sha(client) != manifest["aster"]["sha256"] or sha(binary) != info["sha256"]:
            raise ValueError("TUI changed during comparison")
        report["headless_override"] = cli_probe(client, binary)
        if os.name == "posix":
            report["interactive_override"] = {
                "A": interactive_probe(client, rust, False),
                "B": interactive_probe(client, binary, True),
            }
        if sha(binary) != info["sha256"] or sha(rust) != manifest["acp"]["sha256"] or sha(client) != manifest["aster"]["sha256"]:
            raise ValueError("Client or companion changed during UI tests")
        report["observed_differences"] = [
            key for key in ("updates", "extensions", "capabilities", "request_fields", "extra_requests")
            if results["A"][0][key] != reference[key]]
    report.update(transport="passed", observations=results)
    dump(run / "report.json", report)
    print("Text transport passed. Release blocked. Report", run / "report.json")


if __name__ == "__main__":
    main()
