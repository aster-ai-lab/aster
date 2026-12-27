"""Build a K/KTUI pair for the host, Linux ABIs or Windows x64. Never install it."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

from candidate import build, dump, output, select_modules, source_identity
from cli_archive import TARGETS, binaries, metadata
from cli_pair import PairInputs
from cross import KTUI_TARGETS, LINUX, compile_for
from ktui_source import SHA256, stage_ktui
from pair_runtime import VERSION, runtime
from static_tls import compiler_for
from toolchain import ROOT, TARGET, install, sha

LOGOS = tuple(f"crates/terminal/crates/codegen/aster-pager/assets/logo/{name}.txt"
              for name in ("aster", "aster-small"))
GUIDE_DIR = ROOT / "crates/terminal/crates/codegen/aster-pager/docs/user-guide"
GUIDES = tuple(p.relative_to(ROOT).as_posix() for p in sorted(GUIDE_DIR.glob("*.md")) if p.name != "README.md")
NODE_KEYS = "crates/use/tool-acquire/src/http/node/node.asc"
PAGER_ASSETS = (*LOGOS, *GUIDES, NODE_KEYS)


def prepare(project, compiler, sources, cross=None):
    target = cross or TARGET
    for source, pin in sources.items():
        if source.startswith("k/") or source in PAGER_ASSETS:
            dest = project.parent / source
            dest.parent.mkdir(exist_ok=True, parents=True)
            shutil.copyfile(ROOT / source, dest)
            if sha(dest) != pin:
                raise ValueError(f"Changed K source: {source}")
    stage_ktui(project / "packages/ktui")
    # The pinned VT decoder aliases LF to Enter before the application can
    # distinguish CRLF from two CRs. Let LF reach its Ctrl+J decoder instead.
    # Only this isolated copy changes, before K locks the client graph.
    decoder = project / "packages/ktui/src/infrastructure/posix_input.k"
    data = decoder.read_bytes()
    guard = rb"if byte == '\r' || byte == '\n' { return posix_emit_key(1, 0, extra_mods, 0); }"
    if data.count(guard) != 1:
        raise ValueError("Unexpected KTUI plain-byte decoder")
    decoder.write_bytes(data.replace(guard, guard.replace(rb" || byte == '\n'", b"")))
    manifest = project / "k.kcl"
    text = manifest.read_text("utf-8")
    if text.count("dependencies {") != 1:
        raise ValueError("Missing or ambiguous K dependencies")
    deps = "".join(f'\n    {p} = {{ path = "packages/{p}" }}'
                   for p in ("aster_cli", "aster_acp_client", "aster_tui", "ktui"))
    deps += '\n    aster_server = { path = "apps/aster-acp" }'
    manifest.write_text(text.replace("dependencies {", "dependencies {" + deps), encoding="utf-8", newline="\n")
    cli = project / "packages/aster_cli"
    if target.startswith("darwin"):
        # K's dynamic library resolver adds lib*.dylib to unextended names.
        # Use a Mach-O linker directive for the system framework instead.
        (cli / "aster_cli.build").write_text('c_headers_macos = ["audio_link.h"];\n', encoding="utf-8")
        (cli / "audio_link.h").write_text('__asm__(".linker_option \\"-framework\\", \\"AudioToolbox\\"");\n',
                                          encoding="utf-8")
    else:
        capture = cli / "capture.k"
        source = capture.read_text("utf-8")
        if source.count("import .capture_macos;") != 1:
            raise ValueError("Missing audio platform binding")
        platform = "windows" if target.startswith("win32") else "linux"
        capture.write_text(source.replace(".capture_macos;", f".capture_{platform};"), encoding="utf-8", newline="\n")
    if target.startswith("win32"):
        terminal = project / "packages/aster_tui/terminal.k"
        src = terminal.read_text("utf-8")
        if src.count("import .terminal_posix;") != 1:
            raise ValueError("Missing terminal platform binding")
        terminal.write_text(src.replace(".terminal_posix;", ".terminal_windows;"), encoding="utf-8", newline="\n")
    subprocess.run([compiler, "lock", "--offline"], cwd=project, check=True)
    return select_modules(compiler, project, target, False, cross_link=cross is not None)


def compile_client(project, compiler, binary, stamp, version, cross=None):
    main = project / "apps/aster/main.k"
    text = main.read_text("utf-8")
    for marker, value in (("unpaired-k-development", stamp), ("unversioned-k-development", version)):
        if text.count(json.dumps(marker)) != 1:
            raise ValueError("Missing or ambiguous CLI stamp")
        text = text.replace(json.dumps(marker), json.dumps(value))
    main.write_text(text, encoding="utf-8", newline="\n")
    if cross:
        compile_for(compiler, main.parent, cross, binary, ktui=True)
        return
    subprocess.run([compiler, "build", main, "-o", binary, "--offline"], cwd=project, check=True)
    if output(binary, "--build-id") != stamp:
        raise ValueError("Unexpected CLI build ID")


def candidate(directory, target=None):
    if target not in (None, TARGET, *KTUI_TARGETS):
        raise ValueError("Expected the host target or a supported cross target")
    # Explicit Linux builds pin the libc baseline even on a matching host.
    # Keep the no-argument developer build on the host K toolchain.
    cross = target if target in LINUX or (target == "win32-x64" and target != TARGET) else None
    target = target or TARGET
    directory.mkdir(parents=True)
    compiler = compiler_for(install(), target)
    bundle = directory / "bin"
    bundle.mkdir()
    sources, digest = source_identity()
    for path in (*PAGER_ASSETS, "k/packages/aster_js/.gitignore", "apps/aster/Cargo.toml", "scripts/kact/tui_pair.py",
                 "scripts/kact/ktui_source.py", "scripts/kact/candidate.py", "scripts/kact/toolchain.py",
                 "scripts/kact/cli_archive.py", "scripts/kact/cli_pair.py", "scripts/kact/quickjs_source.py",
                 "scripts/kact/pair_runtime.py", "scripts/kact/static_tls.py", "scripts/kact/cross.py"):
        sources[path] = sha(ROOT / path)
    revision = os.environ.get("GROK_COMMIT") or output("git", "rev-parse", "HEAD")
    if not re.fullmatch("[0-9a-fA-F]{12,40}", revision):
        raise ValueError("Invalid CLI revision")
    version = f"{VERSION} ({revision[:12]})"
    with tempfile.TemporaryDirectory(dir=directory) as tmp:
        project = Path(tmp) / "k"
        lock = prepare(project, compiler, sources, cross)
        manifest = dict(schema="aster.k.tui-input.v1", target=target, compiler=sha(compiler),
                        version=version, ktui_sha256=SHA256, k_digest=digest, sources=sources,
                        client_lock_sha256=lock, bundled_embedding=False)
        pin = hashlib.sha256(json.dumps(manifest, sort_keys=True).encode()).hexdigest()
        dump(directory / "cli-input.json", manifest)
        inputs = PairInputs(target, TARGETS[target], digest, tuple(sorted(sources)), pin[:40], False)
        client = bundle / binaries(target)[0]
        compile_client(project, compiler, client, inputs.stamp(), version, cross)
        shutil.copyfile(project / "k.lock", directory / "client.lock")
    _, agent = build(bundle, cross, bundled=False, pair_inputs=inputs)
    dump(directory / "agent.json", agent)
    check = runtime(target, bundle, inputs.stamp(), distribution=True)
    hashes = {name: sha(bundle / name) for name in binaries(target)}
    for name, data in metadata(target, inputs.stamp(), hashes).items():
        (bundle / name).write_bytes(data)
    if any(sha(ROOT / name) != expected for name, expected in sources.items()) or source_identity()[1] != digest:
        raise ValueError("Build inputs changed during candidate compilation")
    dump(directory / "pair.json", dict(schema="aster.k.tui-pair.v1", build_id=inputs.stamp(),
         target=target, runtime=check, binaries=hashes, input_sha256=sha(directory / "cli-input.json"),
         release_eligible=False))
    return bundle


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    parser.add_argument("--target", choices=sorted({TARGET, *KTUI_TARGETS}),
                        help="Pin a Linux ABI, cross-compile for Windows x64 or build for the host")
    args = parser.parse_args()
    print(candidate(args.directory.resolve(), args.target))
