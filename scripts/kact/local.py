"""Build and run the local clients against one source-verified native K pair."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

# macOS may still point python3 at Xcode's Python 3.9.
if __name__ == "__main__" and sys.version_info < (3, 11):
    if not shutil.which("uv"):
        sys.exit("K builds require Python 3.11 or newer on PATH")
    python = subprocess.check_output(["uv", "python", "find", "--offline", ">=3.11"], text=True).strip()
    if os.name == "nt":
        sys.exit(subprocess.call([python, *sys.argv]))
    os.execv(python, [python, *sys.argv])

from candidate import ASSET_PINS, checked_assets, dump, output
from cli_archive import binaries, metadata
from cli_pair import build_pair, prepare
from stage_cli import read, verified_binaries
from toolchain import ROOT, TARGET, sha


def local_pair():
    cache = ROOT / "target/k-local" / TARGET
    cache.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=cache) as tmp:
        staging = Path(tmp)
        inputs = prepare(staging)
        pair = cache / inputs.digest
        pin = sha(staging / "cli-input.json")
        if not pair.exists():
            build_pair(staging, ROOT / "target/k-cli-cargo", "release-dist", prepared=inputs)
            validate_local(staging, inputs, pin)
            receipt = read(staging / "pair.json")
            for key, name in zip(("aster", "acp"), binaries(TARGET), strict=True):
                receipt[key]["path"] = str(pair / "bin" / name)
            dump(staging / "pair.json", receipt)
            try:
                staging.rename(pair)
                return pair / "bin"
            except OSError:
                # A concurrent publisher can win. Verify its bytes before reuse.
                if not pair.is_dir():
                    raise
        return validate_local(pair, inputs, pin)


def validate_local(pair, inputs, pin):
    receipt = read(pair / "pair.json")
    if (pair.is_symlink() or receipt["schema"] != "aster.k.cli-pair.v1" or receipt["agent"] != "K"
            or receipt["target"] != TARGET or receipt["build_id"] != inputs.stamp()
            or receipt["input_manifest_sha256"] != pin or sha(pair / "cli-input.json") != pin):
        raise ValueError("Local K pair input mismatch")
    hashes = verified_binaries(pair, receipt, TARGET)
    folder = pair / "bin"
    if any(output(folder / name, "--build-id") != inputs.stamp() for name in hashes):
        raise ValueError("Local K pair identity mismatch")
    assets = folder / "embedding"
    assets.mkdir(exist_ok=True)
    for source in checked_assets():
        dest = assets / source.name
        if not dest.exists():
            shutil.copy2(source, dest)
        if dest.is_symlink() or sha(dest) != ASSET_PINS[source.name]:
            raise ValueError("Local embedding asset mismatch")
    for name, data in metadata(TARGET, inputs.stamp(), hashes).items():
        dest = folder / name
        if not dest.exists():
            dest.write_bytes(data)
        if dest.is_symlink() or dest.read_bytes() != data:
            raise ValueError("Local K pair metadata mismatch")
    return folder


def desktop(app, agent, build_only):
    subprocess.run(
        [sys.executable, str(ROOT / "scripts/kact/desktop_rpc_matrix.py")],
        cwd=ROOT,
        check=True,
    )
    root = ROOT / "apps" / app
    towork = app == "work"
    for command in (["install", "--frozen-lockfile"], ["build"]):
        subprocess.run(["pnpm.cmd" if os.name == "nt" else "pnpm", "--dir", "apps/web", *command],
                       cwd=root, check=True)
    if sys.platform == "darwin":
        env = os.environ.copy()
        env["TOWORK_ACP" if towork else "ASTER_LOCAL_ACP"] = str(agent)
        args = ["sh", "scripts/dev-macos.sh"]
        if build_only:
            args.append("--build-only")
        sys.exit(subprocess.call(args, cwd=root, env=env))

    subprocess.run(["cargo", "build", "--locked", "-p", "aster-desktop", "--features", "tauri/custom-protocol"],
                   cwd=root, check=True)
    host = Path(subprocess.check_output(
        [sys.executable, str(ROOT / "scripts/build-desktop-host.py"), TARGET],
        cwd=ROOT, text=True,
    ).strip())
    info = subprocess.check_output(["cargo", "metadata", "--locked", "--no-deps", "--format-version=1"], cwd=root)
    debug = Path(json.loads(info)["target_directory"]) / "debug"
    name = ("ToWork" if towork else "Aster") + (".exe" if os.name == "nt" else "")
    bundle = debug / "local-k"
    bundle.mkdir(exist_ok=True)
    for src in [debug / name, agent, host, host.with_name("kasr-desktop" + host.suffix)]:
        shutil.copy2(src, bundle / src.name)
    if towork:
        shutil.copy2(root / "apps/desktop/src-tauri/towork.acl", bundle / "towork.acl")
    web_dist = root / "apps/web/dist"
    if (web_dist / "index.html").is_file():
        bundled_web = bundle / "web"
        if bundled_web.exists():
            shutil.rmtree(bundled_web)
        shutil.copytree(web_dist, bundled_web)
    if not build_only:
        sys.exit(subprocess.call([bundle / name], cwd=root))


def main():
    action, *args = sys.argv[1:]
    os.chdir(ROOT)
    if action in ("tui-inventory", "tui-formal", "tui-e2e", "tui-diff", "tui-perf", "tui-matrix",
                  "tui-qualify", "tui-live"):
        script = "tui_qualify" if action == "tui-live" else action.replace("-", "_")
        if action == "tui-live":
            args.insert(0, "--live")
        sys.exit(subprocess.call([sys.executable, "-B", Path(__file__).with_name(script + ".py"), *args]))
    if action in ("tui-build", "tui-test"):
        if len(args) != 1 and not (action == "tui-test" and len(args) == 2):
            sys.exit(f"{action} requires a candidate directory")
        directory = Path(args[0]).resolve()
        if action == "tui-build":
            from tui_pair import candidate
            print(candidate(directory))
        else:
            from tui_test import verify
            verify(directory, Path(args[1]).resolve() if len(args) == 2 and args[1] else None)
        return
    # Compiler subprocesses inherit the file descriptor. Keep their diagnostics
    # out of the CLI's JSON and --build-id output.
    saved = os.dup(1)
    try:
        os.dup2(2, 1)
        folder = local_pair()
    finally:
        sys.stdout.flush()
        os.dup2(saved, 1)
        os.close(saved)
    client, agent = (folder / name for name in binaries(TARGET))
    if action == "build":
        print(folder)
    elif action in ("desktop", "work"):
        desktop(action, agent, args == ["--build-only"])
    elif action == "code":
        acl = ROOT / ".aster/config.acl"
        if not os.environ.get("ASTER_CONFIG") and acl.is_file():
            os.environ["ASTER_CONFIG"] = str(acl.resolve())
        if os.name == "nt":
            sys.exit(subprocess.call([client, *args]))
        os.execv(client, [str(client), *args])
    else:
        sys.exit("Expected build, desktop, work or code")


if __name__ == "__main__":
    main()
