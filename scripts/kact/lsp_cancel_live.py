"""Cancel a real Kimi code_diagnostics turn as TS2304 is ready to publish."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import tempfile
import threading
import time

import kimi
from candidate import dump
import live_features
from live_features import SCENARIOS, launch, output, require
import lsp_cancel_fixture
import lsp_revision_fixture
from paired_report import cost_bound, token_ledger, units
from paired_run import ms, now, utc
from qualification import unique
from toolchain import sha

PROMPT, _, _ = SCENARIOS["code_ts_diagnostics"]
FORBIDDEN_ANSWER = "sunlitValley"


def setup_workspace(work, ts_dir):
    (work / "node_modules").mkdir()
    (work / "node_modules/typescript").symlink_to(ts_dir, target_is_directory=True)
    (work / "package.json").write_text('{"private":true}')
    (work / "tsconfig.json").write_text('{"compilerOptions":{"noEmit":true,"allowJs":true},"include":["data"]}')
    (work / "data").mkdir()
    (work / "data/diagnose.ts").write_text(f"export const x = {FORBIDDEN_ANSWER};\n")


def run_trial(arm, binary, pair, order, lsp_bin):
    started = now()
    row = dict(arm=arm, pair=pair, order=order, binary=sha(binary), utc=utc(), processes=[], ok=False)
    with tempfile.TemporaryDirectory(prefix="lsp-cancel-") as tmp, kimi.Meter(request_limit=6) as meter:
        root = Path(tmp).resolve()
        work, env = kimi.isolated(root)
        env["ASTER_CONFIG"] = str(meter.overlay(root))
        profile = root / "lsp-profile.json"
        dump(profile, dict(lsp=str(lsp_bin)))
        fixture_dir = root / "fixture"
        lsp_cancel_fixture.setup(profile, fixture_dir)
        fixture_bin = fixture_dir / "node_modules/.bin"
        env["PATH"] = f"{fixture_bin}{os.pathsep}{env.get('PATH', '')}"
        ts_dir = (fixture_dir / "node_modules/typescript").resolve(strict=True)
        setup_workspace(work, ts_dir)
        ready_file = fixture_dir / "ready"
        release_file = fixture_dir / "release"
        trace_file = fixture_dir / "trace.jsonl"
        meta = json.loads((fixture_dir / "fixture.json").read_bytes())
        row["fixture"] = {k: meta[k] for k in ("server", "tsserver", "wrapper", "script", "template", "wait_ms")}

        stop_watch = threading.Event()
        gate = dict(ready_seen=False, cancel_sent=False, cancel_at=None, release_at=None)

        def watch(wire):
            deadline = time.monotonic() + 30.0
            while not stop_watch.is_set() and time.monotonic() < deadline:
                if ready_file.exists():
                    gate["ready_seen"] = True
                    gate["cancel_at"] = now()
                    wire.sent_cancel = True
                    wire.send(dict(method="session/cancel",
                                   params=dict(sessionId=wire.session, _meta={"promptId": "code_ts_diagnostics"})))
                    gate["cancel_sent"] = True
                    time.sleep(0.02)
                    release_file.write_text("go\n")
                    gate["release_at"] = now()
                    return
                time.sleep(0.005)

        meter.start(dict(prompt=PROMPT))
        try:
            with launch(binary, env, work, [], "code_ts_diagnostics", row) as wire:
                watcher = threading.Thread(target=watch, args=(wire,), daemon=True)
                watcher.start()
                try:
                    answer = wire.prompt(PROMPT, "code_ts_diagnostics", expected_stop="cancelled")
                finally:
                    stop_watch.set()
                    if not release_file.exists():
                        release_file.write_text("cleanup\n")
                    watcher.join(timeout=5.0)
                stopped_at = now()
                row["answer_bytes"] = len(answer.encode())
                row["leaked_answer"] = FORBIDDEN_ANSWER in answer
                if gate["cancel_at"] is not None:
                    row["cancel_to_stop_ms"] = ms(gate["cancel_at"], stopped_at)
        except Exception as exc:
            label = str(exc)
            row["failure"] = label if type(exc) is ValueError and label.replace("_", "").isalnum() else type(exc).__name__
        finally:
            calls = meter.stop()
            row["requests"] = calls
            row["cost_classes"] = units(calls)

        trace = []
        if trace_file.exists():
            trace = [json.loads(line) for line in trace_file.read_text().splitlines() if line.strip()]
        row["trace"] = trace
        row["ready_seen"] = gate["ready_seen"]
        row["cancel_sent"] = gate["cancel_sent"]
        row["ms"] = ms(started)

        proc = row["processes"][0] if row["processes"] else {}
        turns = proc.get("turns") or []
        tools = proc.get("tools") or []
        row["exit"] = proc.get("exit")
        row["stop"] = turns[-1].get("stop") if turns else None
        row["tools"] = tools
        row["cpu_ms"] = proc.get("cpu_ms")
        row["peak_rss_bytes"] = proc.get("peak_rss_bytes")
        row.pop("processes", None)
        row["ok"] = passed(row)
    return row


def passed(row):
    if "failure" in row:
        return False
    calls = row.get("requests") or []
    trace = row.get("trace") or []
    tools = row.get("tools") or []
    cancel_ms = row.get("cancel_to_stop_ms")
    return (row.get("ready_seen") is True
            and row.get("cancel_sent") is True
            and row.get("stop") == "cancelled"
            and row.get("exit") == 0
            and row.get("leaked_answer") is False
            and isinstance(cancel_ms, (int, float)) and 0 <= cancel_ms < 5000
            and len(trace) >= 1 and all(t.get("released") is True for t in trace)
            and any(t.get("name") == "code_diagnostics" for t in tools)
            and not any(t.get("name") == "code_diagnostics" and t.get("status") == "completed" for t in tools)
            and len(calls) == 1
            and [c.get("finish") for c in calls if c.get("stream")] == ["tool_calls"]
            and all(c.get("model") == kimi.MODEL == c.get("returned_model")
                    and c.get("status") == 200
                    and c.get("sent_finish") and c.get("sent_usage") and not c.get("error")
                    and c.get("request_sha256") and c.get("response_sha256") for c in calls))


def summarize(manifest, rows):
    require(len(rows) == 2 * manifest["pairs"], "trial_count")
    expected_wrapper = hashlib.sha256(lsp_cancel_fixture.launcher().encode()).hexdigest()
    expected_script = sha(Path(lsp_cancel_fixture.__file__))
    expected_template = sha(Path(lsp_revision_fixture.__file__))
    for row in rows:
        arm = row["arm"]
        require(row["binary"] == manifest["arms"][arm]["sha256"], "arm_binary")
        fx = row["fixture"]
        require(fx["wrapper"] == expected_wrapper and fx["script"] == expected_script
                and fx["template"] == expected_template and fx["wait_ms"] == 5000, "fixture_mismatch")
        require(row["ok"] == passed(row), "status_mismatch")

    by_arm = {a: [r for r in rows if r["arm"] == a] for a in "AB"}
    counts = dict(both_pass=0, A_only=0, B_only=0, both_fail=0)
    for pair in range(manifest["pairs"]):
        a_ok = next(r["ok"] for r in by_arm["A"] if r["pair"] == pair)
        b_ok = next(r["ok"] for r in by_arm["B"] if r["pair"] == pair)
        key = "both_pass" if a_ok and b_ok else "A_only" if a_ok else "B_only" if b_ok else "both_fail"
        counts[key] += 1

    arms = {}
    for arm in "AB":
        selected = by_arm[arm]
        calls = [c for r in selected for c in r["requests"]]
        cancel_times = [r["cancel_to_stop_ms"] for r in selected if isinstance(r.get("cancel_to_stop_ms"), (int, float))]
        arms[arm] = dict(
            tested=len(selected),
            passed=sum(1 for r in selected if r["ok"]),
            usage=token_ledger(calls),
            cancel_to_stop_ms=cancel_times,
            total_ms=round(sum(r["ms"] for r in selected), 3),
            cpu_ms=round(sum(r.get("cpu_ms") or 0 for r in selected), 3),
            peak_rss_bytes=max((r.get("peak_rss_bytes") or 0 for r in selected), default=0),
        )
    all_units = {a: units([c for r in by_arm[a] for c in r["requests"]]) for a in "AB"}
    return dict(
        schema="aster.k.lsp-cancel.v1",
        model=manifest["model"]["identifier"],
        pairs=manifest["pairs"],
        counts=counts,
        arms=arms,
        cost=cost_bound(all_units["A"], all_units["B"]),
        runner=sha(Path(__file__)),
        meter=sha(Path(kimi.__file__)),
        fixture_script=expected_script,
        fixture_wrapper=expected_wrapper,
        release_eligible=False,
    )


def audit(root):
    manifest = json.loads((root / "manifest.json").read_bytes(), object_pairs_hook=unique)
    rows = [json.loads(line, object_pairs_hook=unique) for line in (root / "trials.jsonl").read_text().splitlines() if line.strip()]
    report = summarize(manifest, rows)
    archived = json.loads((root / "report.json").read_bytes(), object_pairs_hook=unique)
    require(report == archived, "report_mismatch")
    return report


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--live", type=Path, nargs=2, metavar=("ARM_A", "ARM_B"))
    parser.add_argument("--lsp", type=Path, help="Isolated TypeScript language server bin directory")
    parser.add_argument("--pairs", type=int, default=3)
    parser.add_argument("out", type=Path)
    args = parser.parse_args()
    if args.live:
        require(args.lsp is not None, "missing_lsp_dir")
        lsp_bin = args.lsp.resolve(strict=True)
        arms = {k: p.resolve(strict=True) for k, p in zip("AB", args.live)}
        require(sha(arms["A"]) != sha(arms["B"]), "identical_arms")
        args.out.mkdir(mode=0o700, parents=True)
        model = kimi.spec()
        manifest = dict(
            schema="aster.k.lsp-cancel-manifest.v1",
            model=model,
            pairs=args.pairs,
            arms={k: dict(sha256=sha(v), build=output(v, "--build-id")) for k, v in arms.items()},
            runner=sha(Path(__file__)),
            meter=sha(Path(kimi.__file__)),
            live_features=sha(Path(live_features.__file__)),
            fixture_script=sha(Path(lsp_cancel_fixture.__file__)),
            fixture_template=sha(Path(lsp_revision_fixture.__file__)),
            release_eligible=False,
        )
        dump(args.out / "manifest.json", manifest)
        rows = []
        with (args.out / "trials.jsonl").open("x") as ledger:
            for pair in range(args.pairs):
                order = "AB" if pair % 2 == 0 else "BA"
                for arm in order:
                    row = run_trial(arm, arms[arm], pair, order, lsp_bin)
                    rows.append(row)
                    ledger.write(json.dumps(row, sort_keys=True) + "\n")
                    ledger.flush()
                    print(f"pair={pair} {order} arm={arm} ok={row['ok']} stop={row.get('stop')} "
                          f"cancel_ms={row.get('cancel_to_stop_ms')} ready={row.get('ready_seen')} "
                          f"trace={row.get('trace')} fail={row.get('failure')}", flush=True)
        report = summarize(manifest, rows)
        dump(args.out / "report.json", report)
        print(json.dumps(report, indent=2), flush=True)
        if report["counts"]["both_pass"] != args.pairs:
            raise SystemExit(1)
    else:
        report = audit(args.out)
        print(json.dumps(report, indent=2))


if __name__ == "__main__":
    main()
