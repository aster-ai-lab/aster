"""Drive fresh macOS app bundles with Bombadil external actions and the native AX suite."""
import argparse
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

import bombadil
from candidate import dump
from quality import check_trace
from quality_external import SPEC, emit, require
from stage_cli import validate_pair
from toolchain import ROOT, TARGET, sha

DRIVER = Path(__file__).resolve()
FIXTURES = ROOT / "docs/evidence/desktop/2026-12-23-e2e-local"
INPUT = SPEC.with_name("input_source.swift")
HOSTS = {
    "desktop": ROOT / "apps/desktop/target/debug/Aster Dev.app/Contents/MacOS/Aster",
    "work": ROOT / "apps/work/target/debug/ToWork.app/Contents/MacOS/ToWork",
}
# The waiting scenario must actually advertise ask_user to the relay.
EXPECTED = ["idle passed", "ask399 0 ask_user advertised True", "waiting passed", "running passed"]


def inputs(pair, engine):
    receipt, digest, hashes = validate_pair(pair.parent)
    require(pair.name == "bin" and TARGET == receipt["target"] and sys.platform == "darwin",
            "a native Mac pair is required")
    for host in HOSTS.values():
        require(sha(host.with_name("aster-acp")) == hashes["aster-acp"], "rebuild " + host.name)
    files = [DRIVER, SPEC, INPUT, FIXTURES / "ax.swift", FIXTURES / "native.py",
             FIXTURES.parent / "2026-12-23-e2e-interaction/run.py"]
    return dict(release_eligible=False, k_digest=digest, pair=hashes, bombadil=sha(engine),
                hosts={app: sha(host) for app, host in HOSTS.items()},
                inputs={f.relative_to(ROOT).as_posix(): sha(f) for f in files})


def drive(out, ax):
    todo, passed = list(HOSTS), []
    emit(type="initialized", name="aster-native", protocol=0, stall_timeout_ms=300000)
    with (out / "native.tsv").open("x", encoding="utf-8") as summary:
        while True:
            emit(type="state", state=dict(remaining=todo, passed=passed, total=len(HOSTS)))
            event = json.loads(input())
            if event["type"] == "terminate":
                break
            app = event["action"]
            require(event["type"] == "apply_action" and app in todo, "invalid native action")
            path = out / f"native-{app}.log"
            with path.open("xb") as log:
                run = subprocess.run([sys.executable, "-Bu", FIXTURES / "native.py", HOSTS[app], ax],
                                     stdout=log, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL,
                                     timeout=260, env=dict(os.environ, PYTHONOPTIMIZE="0"))
            print(app, run.returncode, file=summary, flush=True)
            run.check_returncode()
            require(path.read_text(encoding="utf-8").splitlines() == EXPECTED, "partial native suite")
            todo.remove(app)
            passed.append(app)


def exercise(out, engine):
    out.mkdir(mode=0o700, parents=True, exist_ok=True)
    require(not any(out.glob("native.*")) and not any(out.glob("native-*.log")), "use a fresh output")
    with tempfile.TemporaryDirectory() as tmp:
        ax, source = Path(tmp) / "ax", Path(tmp) / "source"
        for file, tool in [(FIXTURES / "ax.swift", ax), (INPUT, source)]:
            subprocess.run(["swiftc", file, "-o", tool], check=True, timeout=120)

        def keyboard(*args):
            return subprocess.check_output([source, *args], text=True, timeout=10).strip()

        original = keyboard()
        pinyin = "com.apple.inputmethod.SCIM.ITABC"
        try:
            require(original == pinyin or keyboard(pinyin) == pinyin, "select Simplified Pinyin")
            cmd = [engine, "external", "test", "--specification", SPEC, "--exit-on-violation",
                   "--time-limit", "10m", "--output-path", out / "native.trace",
                   "--", sys.executable, "-Bu", DRIVER, "--out", out, "--driver", ax]
            with (out / "native.log").open("xb") as log:
                subprocess.run(cmd, check=True, cwd=ROOT, stdout=log, stderr=subprocess.STDOUT, timeout=660)
        finally:
            require(keyboard() == original or keyboard(original) == original, "input source restore failed")


def audit(out, engine):
    trace = out / "native.trace"
    summary = out / "native.tsv"
    logs = [out / f"native-{app}.log" for app in HOSTS]
    for path in (trace, summary, *logs):
        require(path.is_file() and not path.is_symlink() and 0 < path.stat().st_size <= 1024 * 1024,
                "bad native evidence")
    rows = summary.read_text(encoding="utf-8").splitlines()
    require(sorted(rows) == sorted(f"{app} 0" for app in HOSTS), "missing native action")
    order = [line.split()[0] for line in rows]
    for log in logs:
        require(log.read_text(encoding="utf-8").splitlines() == EXPECTED, "invalid native result")
    decoded = subprocess.run([engine, "trace", "--json", trace], capture_output=True, timeout=30,
                             env=dict(os.environ, RUST_LOG="warn"), check=True)
    require(not decoded.stderr, "incomplete native trace")
    records = [json.loads(line) for line in decoded.stdout.splitlines()]
    check_trace(records, list(HOSTS), order)
    for row in records:
        meta = row["metadata"]
        require([(s["name"], s["value"]) for s in meta["snapshots"]] == [("state", meta["state"])],
                "native snapshot mismatch")
    return dict(actions=order, cases=len(order) * sum(line.endswith(" passed") for line in EXPECTED),
                evidence={f.name: sha(f) for f in (trace, summary, *logs, out / "native.log")})


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", required=True, type=Path)
    parser.add_argument("--pair", type=Path)
    parser.add_argument("--audit", action="store_true")
    parser.add_argument("--driver", type=Path, help=argparse.SUPPRESS)
    args = parser.parse_args()
    out = args.out.resolve()
    if args.driver:
        return drive(out, args.driver)
    if not args.pair:
        parser.error("--pair required")
    pair = args.pair.resolve(strict=True)
    engine = bombadil.install()
    report = inputs(pair, engine)
    if not args.audit:
        exercise(out, engine)
        require(report == inputs(pair, engine), "native input drift")
    report.update(audit(out, engine))
    receipt = out / "native.report.json"
    if args.audit:
        require(report == json.loads(receipt.read_bytes()), "native receipt mismatch")
    else:
        dump(receipt, report)
    print("native", len(report["actions"]), "actions", report["cases"], "passed")


if __name__ == "__main__":
    main()
