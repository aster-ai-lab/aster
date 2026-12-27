"""Execute existing live TUI tests singly, with disposable ACL credentials.

Only the local relay sees the upstream connection. The test runner receives
the credential for a single loopback listener, never the user's ACL.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import signal
import subprocess
import tempfile
import time

from candidate import dump
import kimi
from live_cli import identity
from paired_report import units, cost_bound
from toolchain import ROOT, sha
from tui_e2e_inventory import KIMI


def run_test(test, helper, client, name, arm, lsp, timeout):
    # A multi-turn exercise can legitimately make several model requests
    # per turn, including title generation and memory extraction.
    limit = 96 if any(k in name for k in ("ten_turn", "long_task", "turns_fix", "tl01_04")) else 32
    with tempfile.TemporaryDirectory(prefix="tui-gates-") as tmp, kimi.Meter(request_limit=limit) as meter:
        root = Path(tmp).resolve()
        _, env = kimi.isolated(root)
        env.pop("ASTER_CONFIG")
        env.update(ASTER_TUI_BIN=str(client), ASTER_ACP_BIN=str(client.with_name("aster-acp")),
                   ASTER_PINNED_MODEL=kimi.SELECTED, TERM="xterm-256color")
        if lsp is not None:
            env["ASTER_TUI_TEST_LSP_DIR"] = str(lsp)
        cfg = meter.overlay(root)
        with cfg.open("a", encoding="utf-8") as f:
            f.write(f'default_model = "{kimi.SELECTED}"\n')
            if name.endswith("outranks_workspace_default_model"):
                # A second selectable label exercises the original conflict
                # assertion. It has no usable key or upstream connection.
                f.write('providers "glm-01" { base_url="http://127.0.0.1:9/v1" models "glm-5.3" {} }\n')
        # The live test generates random challenges. No argument text or TUI
        # screen is persisted. The original Rust oracle checks prompt binding.
        meter.start(dict(prompt=""))
        started = time.monotonic_ns()
        proc = subprocess.Popen([helper, "run", cfg, test, "--ignored", "--exact", name, "--test-threads=1"],
                                cwd=ROOT, env=env, start_new_session=True, stdin=subprocess.DEVNULL,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        timeout_hit = False
        try:
            raw, _ = proc.communicate(timeout=timeout)
        except subprocess.TimeoutExpired:
            timeout_hit = True
            os.killpg(proc.pid, signal.SIGKILL)
            raw, _ = proc.communicate(timeout=20)
        finally:
            elapsed = round((time.monotonic_ns() - started) / 1e6, 3)
            calls = meter.stop()
        for call in calls:
            call.pop("has_prompt", None)
        test_passed = proc.returncode == 0 and b"test result: ok. 1 passed; 0 failed; 0 ignored;" in raw
        live = (any(r.get("status") == 200 and r.get("stream") and r.get("returned_model") == kimi.MODEL
                    for r in calls) and all(r.get("model") == kimi.MODEL and not r.get("model_changed")
                                            for r in calls))
        failure_at = re.findall(rb'((?:tui_913_real_llm/)?[a-zA-Z_0-9/]+\.rs:\d+:\d+)', raw)
        return dict(arm=arm, test=name, request_limit=limit, passed=test_passed and live and not timeout_hit,
                    test_passed=test_passed, live=live, timeout=timeout_hit, exit=proc.returncode,
                    elapsed_ms=elapsed, requests=calls, cost_classes=units(calls),
                    output_sha256=hashlib.sha256(raw).hexdigest(),
                    failed_locations=sorted(set(m.decode() for m in failure_at)),
                    failure_types=[word for word in ("credential", "did not", "timeout", "timed out", "assertion",
                                                     "transport", "deadline", "unavailable", "permission")
                                   if word.encode() in raw.lower()] if not test_passed else [])


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--live", action="store_true", required=True)
    parser.add_argument("--test", type=Path, required=True)
    parser.add_argument("--helper", type=Path, required=True)
    parser.add_argument("--lsp", type=Path)
    parser.add_argument("--arm", nargs=2, action="append", required=True)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--case", action="append", help="Substring selecting an existing live test")
    parser.add_argument("--timeout", type=int, default=2400)
    args = parser.parse_args()
    arms = {k: Path(p).resolve(strict=True) for k, p in args.arm}
    test, helper = [p.resolve(strict=True) for p in (args.test, args.helper)]
    lsp = args.lsp.resolve(strict=True) if args.lsp else None
    listing = subprocess.check_output([test, "--ignored", "--list"], text=True).splitlines()
    names = [line.removesuffix(": test") for line in listing if line.endswith(": test")]
    if len(names) != len(KIMI) or set(names) != KIMI:
        parser.error("Live test inventory differs from the pinned Kimi cases")
    if args.case:
        if any(not any(pattern in name for name in names) for pattern in args.case):
            parser.error("Unknown test selector")
        names = [name for name in names if any(p in name for p in args.case)]
    if not names or not set(arms) <= {"A", "B"} or len(arms) != len(args.arm):
        parser.error("Invalid tests or arms")
    labels = {k: identity(v) for k, v in arms.items()}
    args.out.mkdir(parents=True)
    dump(args.out / "manifest.json", dict(schema="aster.k.live-tui-gates.v1", arms=labels, model=kimi.spec(),
                                        tests=names, binary=sha(test), helper=sha(helper), script=sha(Path(__file__)),
                                        meter=sha(Path(kimi.__file__)), timeout=args.timeout, release_eligible=False))
    results = {arm: [] for arm in arms}
    with (args.out / "trials.jsonl").open("x", encoding="utf-8") as stream:
        for index, name in enumerate(names):
            for arm in ("AB" if index % 2 == 0 else "BA"):
                if arm not in arms:
                    continue
                row = run_test(test, helper, arms[arm], name, arm, lsp, args.timeout)
                stream.write(json.dumps(row, allow_nan=False) + "\n")
                stream.flush()
                results[arm].append(row)
                print(arm, name, row["passed"], len(row["requests"]), row["elapsed_ms"], row["failed_locations"], flush=True)
                if any(r.get("status") in (401, 402, 403) for r in row["requests"]):
                    raise RuntimeError("Authorization or quota failure")
    manifest = json.loads((args.out / "manifest.json").read_text())
    if any(sha(p) != manifest[key] for p, key in ((test, "binary"), (helper, "helper"),
            (Path(__file__), "script"), (Path(kimi.__file__), "meter"))):
        raise RuntimeError("Live test inputs changed")
    if any(identity(client) != labels[k] for k, client in arms.items()):
        raise RuntimeError("Pair changed")
    summary = {arm: dict(total=len(rows), passed=sum(row["passed"] for row in rows),
                         failed=[r["test"] for r in rows if not r["passed"]],
                         cost_classes=units([c for row in rows for c in row["requests"]]))
               for arm, rows in results.items()}
    bound = (cost_bound(summary["A"]["cost_classes"], summary["B"]["cost_classes"])
             if set(arms) == {"A", "B"} else None)
    dump(args.out / "report.json", dict(arms=summary, manifest=sha(args.out / "manifest.json"),
                                        trials=sha(args.out / "trials.jsonl"), relative_cost=bound,
                                        release_eligible=False))
    if any(s["failed"] for s in summary.values()):
        raise SystemExit(1)


if __name__ == "__main__":
    main()
