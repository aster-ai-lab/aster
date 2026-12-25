"""Build a matched TUI/K agent pair without a Rust backend dependency.

Cargo and K identify the same sorted set of TUI inputs and a content-addressed
manifest of K inputs. Compiled files stay in the build tree until both identities
and both executable hashes have been checked. No updater is invoked.
"""
import argparse
import hashlib
import json
import os
import re
import shutil
import subprocess
import tempfile
from dataclasses import dataclass
from pathlib import Path

from candidate import build, dump, output, source_identity
from cli_archive import TARGETS, binaries
from cross import TRIPLES
from pair_runtime import runtime
from static_tls import compiler_for
from toolchain import ROOT, TARGET, install, sha


def client_inputs(target):
    tree = output("cargo", "tree", "--locked", "--edges", "normal,build", "--target", target,
                  "-p", "aster", "--prefix", "none", "--format", "{p}")
    if re.search(r"^aster-(core|acp) v", tree, re.M):
        raise ValueError("The TUI production graph pulls in a Rust backend")
    roots = set()
    for directory in re.findall(r"^.+? v\S+ \((.+?)\)(?: \(\*\))?$", tree, re.M):
        path = Path(directory)
        if path.is_absolute():
            roots.add(path.resolve().relative_to(ROOT).as_posix())
    if "apps/aster" not in roots or not any("/aster-pager" in p for p in roots):
        raise ValueError("Incomplete TUI graph")
    paths = subprocess.check_output(["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard",
        "--", *sorted(roots), "Cargo.toml", "Cargo.lock", ".cargo/config.toml", "rust-toolchain.toml",
        "scripts/cli_pair_build.rs", "crates/code/CODE_REVISION"], cwd=ROOT)
    selected = {s.decode() for s in paths.split(b"\0") if s}
    selected.update("scripts/kact/"+module+".py" for module in
                    ("cli_pair", "candidate", "toolchain", "cross", "static_tls", "quickjs_source", "cli_archive"))
    return selected, sorted(roots)


def fingerprint(paths):
    """Use git's blob hash and exactly the framing of scripts/cli_pair_build.rs."""
    # Feed Git directly so each launch avoids a full temporary copy of the source tree.
    with subprocess.Popen(["git", "hash-object", "--stdin"], cwd=ROOT,
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE) as child:
        with child.stdin as data:
            for name in sorted(set(paths)):
                source = ROOT / name
                if source.is_symlink():
                    buf = os.readlink(source).encode()
                elif source.is_file():
                    buf = source.read_bytes()
                else:
                    continue
                data.write(name.encode() + b"\0" + len(buf).to_bytes(8, "little"))
                data.write(buf)
        digest = child.stdout.read().decode("ascii").strip()
        if child.wait() or not re.fullmatch(r"[0-9a-f]{40}", digest):
            raise ValueError("Unsupported CLI pair digest")
        return digest


@dataclass(frozen=True)
class PairInputs:
    platform: str
    target: str
    k_digest: str
    paths: tuple[str, ...]
    digest: str
    bundled: bool = True

    def stamp(self):
        return f"aster-cli-pair-v1:{self.digest}:{self.target}"


def prepare(out, platform=TARGET, *, bundled=True):
    detail = output("rustc", "-vV")
    host = re.search(r"^host: (.+)$", detail, re.M)[1]
    target = TARGETS[platform]
    if platform == TARGET:
        if target != host or os.environ.get("CARGO_BUILD_TARGET", target) != target:
            raise ValueError("The native CLI recipe requires the matching host Rust target")
    elif platform not in TRIPLES:
        raise ValueError("Missing K cross compiler target")
    sources, k_digest = source_identity()
    selected, roots = client_inputs(target)
    manifest = json.dumps(dict(schema="aster.k.cli-input.v1", target=platform,
        compiler=sha(compiler_for(install(), platform)), k_sources=sources, k_digest=k_digest, bundled_embedding=bundled,
        client_graph=roots), ensure_ascii=False, sort_keys=True, separators=(",", ":")).encode()
    # Independent of the random output path. The manifest is frozen before either build.
    pin = ROOT / "target/k-cli-input" / (hashlib.sha256(manifest).hexdigest() + ".json")
    pin.parent.mkdir(parents=True, exist_ok=True)
    if not pin.exists():
        try:
            with pin.open("xb") as handle:
                handle.write(manifest)
        except FileExistsError:
            pass
    if pin.is_symlink() or pin.read_bytes() != manifest:
        raise ValueError("CLI pair input manifest mismatch")
    (out / "cli-input.json").write_bytes(manifest)
    selected.add(pin.relative_to(ROOT).as_posix())
    paths = tuple(sorted(selected))
    (out / "sources.bin").write_bytes(b"".join(s.encode() + b"\0" for s in paths))
    return PairInputs(platform, target, k_digest, paths, fingerprint(paths), bundled)


def cargo_command(platform, profile, host=TARGET):
    target = TARGETS[platform]
    tail = ["--locked", "-p", "aster", "--bin", "aster", "--profile", profile,
            "--message-format=json-render-diagnostics"]
    if platform == host:
        return ["cargo", "build", *tail]
    if platform.startswith("linux-"):
        # Use the same glibc baseline as the generated K executable.
        return ["cargo", "zigbuild", "--target", target+(".2.31" if target.endswith("-gnu") else ""), *tail]
    if platform.startswith("win32-") and not host.startswith("win32-"):
        return ["cargo", "xwin", "build", "--xwin-arch", target.split("-")[0], "--target", target, *tail]
    if platform.split("-")[0] == host.split("-")[0]:
        return ["cargo", "build", "--target", target, *tail]
    raise ValueError("A macOS runner is required for the Apple SDK")


def build_pair(directory, cargo_target, profile, platform=TARGET, *, distribution=False, prepared=None):
    out = directory.resolve()
    bundle = out / "bin"
    bundle.mkdir()
    command = cargo_command(platform, profile)
    if distribution and platform == TARGET + "-musl":
        # The release host already exports the pinned static musl linker.
        command = ["cargo", "build", "--target", TARGETS[platform], *command[4:]]
    inputs = prepared or prepare(out, platform, bundled=not distribution)
    if inputs.platform != platform or inputs.bundled == distribution:
        raise ValueError("Prepared CLI inputs do not match the requested target or embedding mode")
    binary, agent = build(bundle, platform if platform != TARGET else None,
                          bundled=inputs.bundled, pair_inputs=inputs)
    dump(out / "agent.json", agent)
    print("K backend frozen", binary, inputs.stamp(), flush=True)
    env = os.environ.copy()
    env.update(ASTER_CLI_PAIR_SOURCES=str(out / "sources.bin"), CARGO_TARGET_DIR=str(cargo_target.resolve()))
    result = subprocess.run(command, env=env, cwd=ROOT, text=True, check=True, stdout=subprocess.PIPE)
    paths = [r["executable"] for r in map(json.loads, result.stdout.splitlines())
             if r.get("executable") and r["target"]["name"] == "aster" and "bin" in r["target"]["kind"]]
    if len(paths) != 1:
        raise ValueError("Expected exactly one TUI executable")
    client = bundle / binaries(platform)[0]
    shutil.copy2(paths[0], client)
    if fingerprint(inputs.paths) != inputs.digest:
        raise ValueError("CLI build input changed while compiling")
    check = runtime(platform, bundle, inputs.stamp(), distribution=distribution)
    details = dict(schema="aster.k.cli-pair.v1", build_id=inputs.stamp(), profile=profile,
        agent="K", target=platform, runtime=check, cargo=command,
        input_manifest_sha256=sha(out / "cli-input.json"), release_eligible=False)
    for label, path in [("aster", client), ("acp", binary)]:
        details[label] = dict(path=str(path), sha256=sha(path), bytes=path.stat().st_size)
    dump(out / "pair.json", details)
    return bundle


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--output", type=Path)
    parser.add_argument("--target", choices=TARGETS, default=TARGET)
    parser.add_argument("--cargo-target", type=Path, default=ROOT / "target/k-cli-cargo")
    parser.add_argument("--profile", choices=["dev", "release", "release-dist"], default="release")
    parser.add_argument("--distribution", action="store_true")
    args = parser.parse_args()
    parent = ROOT / "target/k-cli" / args.target
    parent.mkdir(parents=True, exist_ok=True)
    if args.output:
        out = args.output.resolve()
        out.mkdir(parents=True)
    else:
        out = Path(tempfile.mkdtemp(prefix="run-", dir=parent))
    print("CLI candidates", out, flush=True)
    print("Verified matched CLI", build_pair(out, args.cargo_target, args.profile, args.target, distribution=args.distribution))


if __name__ == "__main__":
    main()
