"""Exercise the installed agent's public CLI without a network or the user's ACL."""
import argparse
import hashlib
import os
from pathlib import Path
import subprocess
import tempfile
import time
import tomllib

from candidate import dump
from paired_report import distribution
from toolchain import ROOT, engine_version, sha


def cases():
    for flag in ("--help", "-h", "--version", "-V", "--build-id"):
        yield (flag,), 0
    values = ("--unavailable-provider", "--provider-file", "--trust-workspace-mcp", "--max-execution-ms",
              "--reasoning-effort", "--engineering-policy", "--result-file", "--plugin-store", "--cwd",
              "--config", "--config-overlay", "--import-accounts", "--model", "-m")
    for arg in values:
        yield (arg,), 1
    for arg in ("--unknown", "-v", "--no-match", "--agent-version", "--model-id"):
        yield (arg,), 1
    for arg in (("--result-file","result.json"), ("--max-execution-ms", "1500"),
                ("--engineering-policy","engineering-v3"), ("--goal-continuation",), ("--no-goal-continuation",),
                ("--unattended","--studio-documents"), ("--unattended","--plugin-store","test"),
                ("--provider-file","{}","--provider-file","{}"), ("--cwd",".","--build-id")):
        yield arg, 1


def probe(arm, binary, cwd, version):
    home = cwd / "home"
    home.mkdir()
    env = {key:os.environ[key] for key in ("PATH", "SystemRoot", "WINDIR", "COMSPEC") if key in os.environ}
    env.update(HOME=str(home), USERPROFILE=str(home), ASTER_HOME=str(home/".aster"), ASTER_LOG_FILE="0",
               ASTER_DISABLE_CURSOR_ACCOUNT="1", ASTER_DISABLE_CODEX_ACCOUNT="1", ASTER_DISABLE_GROK_ACCOUNT="1")
    for flags, status in cases():
        start = time.monotonic_ns()
        result = subprocess.run([binary,*flags], env=env, cwd=cwd, timeout=20, input=b"", capture_output=True)
        duration = (time.monotonic_ns()-start)/1e6
        out, err = result.stdout.replace(b"\r\n", b"\n"), result.stderr.replace(b"\r\n", b"\n")
        ok = result.returncode == status
        if status != 0:
            ok &= not out and err.startswith(b"Error: ")
        elif flags[0] in ("--help", "-h"):
            ok &= not out and err.startswith(b"Usage: aster-acp ") and version in err
        elif flags == ("--build-id",):
            ok &= bool(out.strip()) and not err
        else:
            ok &= out == version + b"\n" and not err
        yield dict(arm=arm, flags=flags, ms=duration, exit=result.returncode, ok=ok,
                   out_sha256=hashlib.sha256(out).hexdigest(), err_sha256=hashlib.sha256(err).hexdigest())


def check(arms, dest):
    dest.mkdir(parents=True)
    version = engine_version()
    if tomllib.loads((ROOT / "crates/code/acp/Cargo.toml").read_text())["package"]["version"] != version:
        raise ValueError("ACP reference and locked K engine versions differ")
    rows = {}
    inputs = {arm:sha(p) for arm,p in arms.items()}
    for arm, binary in arms.items():
        with tempfile.TemporaryDirectory() as temp:
            rows[arm] = list(probe(arm, binary, Path(temp), version.encode()))
    mismatch = []
    for a,b in zip(rows["A"], rows["B"], strict=True):
        if not a["ok"] or not b["ok"] or a["flags"] != b["flags"] or a["exit"] != b["exit"] or (
                a["flags"] != ("--build-id",) and (a["out_sha256"] != b["out_sha256"] or a["err_sha256"] != b["err_sha256"])):
            mismatch.append(a["flags"])
    if inputs != {arm:sha(p) for arm,p in arms.items()}:
        raise ValueError("Changed inputs")
    dump(dest / "trials.json", rows)
    report = dict(schema="aster.k.entrypoints.v1", version=version, arms=inputs, live=False, release_eligible=False,
                  runner=sha(Path(__file__)), trials=sha(dest / "trials.json"), pairs=len(rows["A"]),
                  failures=mismatch, elapsed_ms={arm:distribution(t["ms"] for t in seq) for arm,seq in rows.items()})
    dump(dest / "report.json", report)
    print("Entrypoint pairs", report["pairs"], "failures", mismatch)
    return not mismatch


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--baseline", type=Path, required=True)
    parser.add_argument("--candidate", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    raise SystemExit(int(not check(dict(A=args.baseline.resolve(), B=args.candidate.resolve()), args.out)))
