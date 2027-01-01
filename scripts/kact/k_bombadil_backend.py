"""Run and reproduce all offline Bombadil external checks against a pure K pair."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor
from contextlib import chdir
from http.server import ThreadingHTTPServer
from threading import Thread

import bombadil
import cli_archive
import quality
import quality_external as driver
import sdk_checks
import sdk_scenarios
import tool_contracts
import toolchain
from candidate import dump
from quality_external import ACTIONS, effect_driver, require
from toolchain import ROOT, TARGET, VERSION, sha

BASE = ROOT / "target/k-bombadil-pure"
HERE = Path(__file__).resolve()


def read(path):
    return json.loads(path.read_bytes())


def pair_identity(pair, sources):
    report = read(pair / "pair.json")
    source = pair / "cli-input.json"
    manifest = read(source)
    require(report["schema"] == "aster.k.tui-pair.v1" and manifest["schema"] == "aster.k.tui-input.v1"
            and report["target"] == manifest["target"] == TARGET
            and report["input_sha256"] == sha(source), "expected native K TUI pair")
    pin = hashlib.sha256(json.dumps(manifest, sort_keys=True).encode()).hexdigest()
    stamp = f"aster-cli-pair-v1:{pin[:40]}:{cli_archive.TARGETS[TARGET]}"
    folder = pair / "bin"
    hashes = {name: sha(folder / name) for name in cli_archive.binaries(TARGET)}
    require(report["build_id"] == stamp and report["binaries"] == hashes, "pair identity mismatch")
    for name in hashes:
        actual = subprocess.check_output([folder / name, "--build-id"], text=True, timeout=15).strip()
        require(actual == stamp, "unmatched executable " + name)
    for name, data in cli_archive.metadata(TARGET, stamp, hashes).items():
        require((folder / name).read_bytes() == data, "changed " + name)
    for name, digest in cli_archive.EMBEDDING.items():
        require(sha(folder / name) == digest, "changed " + name)
    require(all(sha(sources / name) == digest for name, digest in manifest["sources"].items()), "source drift")
    return dict(stamp=stamp, compiler=manifest["compiler"], binaries=hashes, manifest=sha(source))


def isolate_compiler(root):
    # toolchain.install checks this archive against the release pin before extracting.
    os_name = {"darwin": "macos", "linux": "linux"}[toolchain.SYSTEM]
    suffix = "-cloud" if TARGET == "linux-arm64" else ""
    archive = f"klang-v{VERSION}-{os_name}-{toolchain.ARCH}{suffix}.tar.gz"
    store = root / "toolchain"
    store.mkdir()
    shutil.copyfile(toolchain.STORE / archive, store / archive)
    toolchain.STORE = store


def inventory(acp, sdk):
    data = quality.catalog(acp)
    data["profiles"] = {p: driver.profile_catalog(acp, p) for p in driver.PROFILES}
    rows = json.loads(subprocess.check_output([sdk, "inventory"], timeout=20))
    require(driver.declarations(rows) == driver.SDK_SCHEMA.read_text(), "SDK schema drift")
    data["sdk"] = {c["id"]: c["operations"] for c in rows["capabilities"]}
    return data


def current_effect_driver(root):
    probes = effect_driver(root)
    previous = probes.verify_case

    def verify(server, sid, events, facts, file, work, results):
        if server.case != "background":
            return previous(server, sid, events, facts, file, work, results)
        # The historical probe predates the start binding. verify_calls has already
        # checked the entire journal, including its digest and byte offset.
        rows = [f for f in facts if f["type"] == "background.output"]
        start, output, end = [row["payload"] for row in rows]
        task, run = start["task_id"], start["source_run"]
        require(task and run and start["event"] == "started" and end["event"] == "exited"
                and [r["key"] for r in rows] == [f"bg:{task}:{suffix}" for suffix in ("start", "0", "1")]
                and all(p["task_id"] == task and p["name"] == "tiny" and p["source_run"] == p["run"] == run
                        for p in (output, end))
                and end["disposition"] == "completed" and end["output_observed_bytes"] == len("job_536")
                and not end["timed_out"] and not end["cancelled"], "invalid background binding or settlement")
        observed = previous(server, sid, events, [r for r in facts if r is not rows[0]], file, work, results)
        return observed + " with a matching start binding, stdout and exit"

    probes.verify_case = verify
    return probes


def effects(acp):
    # Retain detailed observations independently of Bombadil's per-action receipts.
    rows = {}
    with tempfile.TemporaryDirectory() as tmp, ThreadingHTTPServer(("127.0.0.1", 0), driver.Playback) as server:
        probes = current_effect_driver(Path(tmp).resolve())
        server.debug = False
        Thread(target=server.serve_forever, daemon=True).start()
        try:
            for name in driver.PROBES:
                rows[name] = probes.execute(name, acp)
            for tool in driver.FILE_TOOLS:
                spec = next(s for s in tool_contracts.scenarios(17) if s.tool == tool and s.success and not s.decline)
                row, = tool_contracts.run_group(acp, server, [spec], "B", False)
                require(row["ok"] and row["status"] == ["completed"], "file effect mismatch " + tool)
                rows["file-" + tool] = row
        finally:
            server.shutdown()
    require(set(rows) == set(ACTIONS["effects"]), "missing effect receipts")
    return rows


def trial(engine, folder, binary, domain, n, audit, original=None):
    if not audit:
        folder.mkdir(parents=True, exist_ok=True)
        command = [engine, "external", "test", "--specification", driver.SPEC, "--exit-on-violation",
                   "--time-limit", "420s", "--output-path", folder / f"{n}.trace"]
        if original:
            command.extend(["--reproduce", original / f"{n}.trace"])
        entry = HERE if domain == "effects" else quality.DRIVER
        command.extend(["--", sys.executable, "-B", entry, domain, binary, folder / f"{n}.json"])
        log_path = folder / f"{n}.log"
        with log_path.open("xb") as log:
            try:
                subprocess.run(command, stdout=log, stderr=subprocess.STDOUT, timeout=500, check=True)
            except subprocess.CalledProcessError:
                tail = log_path.read_bytes()[-8192:].decode("utf-8", errors="replace")
                print(f"=== Bombadil {domain} run {n} log tail ===\n{tail}", file=sys.stderr, flush=True)
                raise
    checked = quality.check_run(folder, domain, binary, n, engine)
    if original:
        require(read(folder / f"{n}.json") == read(original / f"{n}.json"), "reproduction order mismatch")
    return checked


def check_domain(engine, out, binary, domain, audit):
    folder = out / domain
    audit = audit or (folder / "report.json").is_file()
    inputs = quality.inputs(domain, binary)
    runs = []
    for n in range(quality.RUNS):
        first = trial(engine, folder, binary, domain, n, audit)
        second = trial(engine, folder / "reproduced", binary, domain, n, audit, folder)
        runs.append(dict(test=first, reproduce=second))
    require(len({r["test"]["trace"] for r in runs}) == quality.RUNS, "reused test trace")
    require(quality.inputs(domain, binary) == inputs, "input drift")
    print("audit" if audit else "test", domain, len(ACTIONS[domain]), "actions x", len(runs),
          "runs plus reproductions", flush=True)
    report = dict(inputs=inputs, actions=list(ACTIONS[domain]), runs=runs)
    if audit:
        require(read(folder / "report.json") == report, "changed domain " + domain)
    else:
        dump(folder / "report.json", report)
    return report


def sdk_matrix(engine, sdk, folder, audit):
    original = sdk_checks.run(sdk, folder, audit or (folder / "report.json").is_file())
    replay = folder / "reproduced"
    if not audit:
        replay.mkdir()
        compiler = toolchain.install()
    runs = []
    for n in range(quality.RUNS):
        if not audit:
            command = [engine, "external", "test", "--specification", driver.SPEC, "--exit-on-violation",
                       "--time-limit", "420s", "--output-path", replay / f"{n}.trace",
                       "--reproduce", folder / f"{n}.trace", "--", sys.executable, "-B", sdk_checks.__file__,
                       "--probe", sdk, "--out", folder, "--drive", replay / f"{n}.json", "--compiler", compiler]
            log_path = replay / f"{n}.log"
            with log_path.open("xb") as log:
                try:
                    subprocess.run(command, stdout=log, stderr=subprocess.STDOUT, timeout=500, check=True)
                except subprocess.CalledProcessError:
                    tail = log_path.read_bytes()[-8192:].decode("utf-8", errors="replace")
                    print(f"=== Bombadil sdk-checks replay {n} log tail ===\n{tail}", file=sys.stderr, flush=True)
                    raise
        runs.append(sdk_checks.inspect(engine, replay, n, original))
        # Fresh SDK challenges have different payload digests. Match the exact action order.
        require(read(replay / f"{n}.json")["passed"] == read(folder / f"{n}.json")["passed"],
                "SDK reproduction order mismatch")
    return dict(test=original, reproduced=runs)


def exercise(pair, sources, out, audit):
    fixture = sdk_scenarios.ASSET
    copy = sources / fixture.relative_to(ROOT)
    require(fixture.is_file() and not fixture.is_symlink() and copy.is_file() and not copy.is_symlink()
            and sha(copy) == sha(fixture), "missing or changed agent_release asset.acl in SDK sources")
    identity = pair_identity(pair, sources)
    acp = pair / "bin/aster-acp"
    engine = bombadil.install()
    sdk_dir = out / "sdk"
    with ThreadPoolExecutor(max_workers=1) as pool:
        build = None
        if not audit and not (sdk_dir / "build.json").is_file():
            sdk_dir.mkdir()
            build = pool.submit(driver.build_sdk, sdk_dir)
        domains = {d: check_domain(engine, out, acp, d, audit) for d in ACTIONS if d != "sdk"}
        if build:
            build.result()
    sdk = sdk_dir / "sdk-probe"
    build = read(sdk_dir / "build.json")
    require(build["compiler"] == identity["compiler"], "different SDK compiler")
    quality.inputs("sdk", sdk)
    report = dict(pair=identity, bombadil=sha(engine), version=bombadil.VERSION, entry=sha(HERE),
                  sdk_build=sha(sdk_dir / "build.json"), inventory=inventory(acp, sdk), release_eligible=False)
    domains["sdk"] = check_domain(engine, out, sdk, "sdk", audit)
    report["domains"] = domains
    if not audit:
        dump(out / "effects.json", effects(acp))
    report["effects"] = sha(out / "effects.json")
    report["sdk-checks"] = sdk_matrix(engine, sdk, out / "sdk-checks", audit)
    require(identity == pair_identity(pair, sources) and sha(engine) == report["bombadil"], "changed pair or engine")
    if audit:
        require(report == read(out / "report.json"), "changed backend report")
    else:
        dump(out / "report.json", report)


def main():
    if len(sys.argv) == 4 and sys.argv[1] == "effects":
        driver.effect_driver = current_effect_driver
        return driver.drive("effects", Path(sys.argv[2]).resolve(strict=True), Path(sys.argv[3]))
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pair", type=Path, default=BASE / "candidate", help="directory containing pair.json")
    parser.add_argument("--sources", type=Path, default=ROOT, help="source tree used to build the pair")
    parser.add_argument("--out", type=Path, default=BASE / "backend")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--audit", action="store_true", help="verify saved traces and recompute the live inventory")
    mode.add_argument("--resume", action="store_true",
                      help="audit completed domains before continuing. Move incomplete traces aside first")
    args = parser.parse_args()
    out = args.out.resolve()
    pair = args.pair.resolve(strict=True)
    sources = args.sources.resolve(strict=True)
    if pair.name == "bin":
        pair = pair.parent
    require(out.is_relative_to(ROOT / "target"), "output must be under target")
    if args.resume:
        require(out.is_dir() and not (out / "report.json").exists(), "expected an incomplete run")
    elif not args.audit:
        out.mkdir(parents=True, mode=0o700)
    with tempfile.TemporaryDirectory(dir=out) as tmp:
        root = Path(tmp)
        (root / ".orchestra/tmp").mkdir(parents=True)
        os.environ.clear()
        os.environ.update(HOME=tmp, USERPROFILE=tmp, TMPDIR=tmp, LANG="en_US.UTF-8",
                          PATH="/usr/bin:/bin", PYTHONDONTWRITEBYTECODE="1", GIT_CEILING_DIRECTORIES=tmp)
        tempfile.tempdir = tmp
        (root / ".aster").mkdir()
        (root / ".aster/config.acl").write_bytes(b"")
        isolate_compiler(root)
        with chdir(root):
            if not args.audit:
                exercise(pair, sources, out, False)
            exercise(pair, sources, out, True)
    print("PASS K backend", out)


if __name__ == "__main__":
    main()
