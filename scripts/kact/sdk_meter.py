"""Reconcile SDK middleware counters up to the first session close."""
import argparse
import json
from pathlib import Path
import secrets
import tempfile
from unittest.mock import patch

import kimi
import sdk_live as sdk
from candidate import dump
from qualification import unique
from toolchain import sha

COUNTERS = ("meter_input", "meter_output", "meter_cached", "meter_written", "meter_reads", "meter_writes")


def matches(row):
    # The first session includes retention. Its resumed successor has its own
    # stream plus one retention call and must not enter this observation.
    calls = row["requests"]
    seen = row.get("observations", {})
    first = calls[:-2]
    if len(first) < 3 or [c.get("stream") for c in calls[-3:]] != [False, True, False]:
        return False
    if not all(c.get("stream") is True for c in first[:-1]):
        return False
    if any(type(c.get(k)) is not int or c[k] < 0 for c in first for k in ("input_tokens", "output_tokens")):
        return False
    if any("cached_tokens" in c and (type(c["cached_tokens"]) is not int or
           not 0 <= c["cached_tokens"] <= c["input_tokens"]) for c in first):
        return False
    # Kimi Chat reports cache reads. Writes have no counter on this path.
    expected = (sum(c["input_tokens"] for c in first), sum(c["output_tokens"] for c in first),
                sum(c.get("cached_tokens", 0) for c in first), 0, sum("cached_tokens" in c for c in first), 0)
    return (all(type(seen.get(k)) is int and seen[k] == value for k, value in zip(COUNTERS, expected))
            and seen.get("provider_calls") == seen.get("usage_recorded") == len(first))


def audit(out):
    manifest = json.loads((out/"manifest.json").read_bytes(), object_pairs_hook=unique)
    rows = [json.loads(line, object_pairs_hook=unique) for line in (out/"trials.jsonl").read_bytes().splitlines()]
    if manifest["model"] != kimi.SELECTED or manifest["runner"] != sha(Path(__file__)):
        raise ValueError("Model or observer mismatch")
    with patch.object(sdk, "CASES", sdk.LANES):
        data = sdk.report(rows, manifest["repeat"], sdk.LANES)
    checks = [matches(r) for r in rows if r["arm"] == "B"]
    return dict(**data, manifest=sha(out/"manifest.json"), trials=sha(out/"trials.jsonl"),
                reconciled=sum(checks), expected=len(checks), passed=all(checks) and all(r["ok"] for r in rows))


def live(anchor, out, repeat):
    out.mkdir(mode=0o700, parents=True)
    with tempfile.TemporaryDirectory(dir=out) as temp:
        binaries, build = sdk.build(anchor.resolve(strict=True), out, Path(temp))
        dump(out/"manifest.json", dict(schema="aster.k.sdk-meter.v1", build=build, model=kimi.SELECTED,
             repeat=repeat, runner=sha(Path(__file__)), sdk=sha(Path(sdk.__file__)), release_eligible=False))
        with (out/"trials.jsonl").open("x") as log, patch.object(sdk, "OBSERVATIONS", sdk.OBSERVATIONS+COUNTERS):
            for i in range(repeat):
                for j, case in enumerate(sdk.LANES):
                    code = "Cedar"+secrets.token_hex(5)
                    for arm in ("AB" if (i+j)%2 == 0 else "BA"):
                        row = sdk.trial(arm, binaries[arm], case, code)
                        print(json.dumps(dict(row, repeat=i), allow_nan=False), file=log, flush=True)
                        print(case, i, arm, row["ok"], row.get("failed"), flush=True)
    dump(out/"report.json", audit(out))


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("out", type=Path)
    parser.add_argument("--live-anchor", type=Path)
    parser.add_argument("--repeat", type=int, choices=range(1,11), default=3)
    args = parser.parse_args()
    if args.live_anchor:
        live(args.live_anchor, args.out, args.repeat)
    report = audit(args.out)
    if report != json.loads((args.out/"report.json").read_bytes(), object_pairs_hook=unique):
        raise ValueError("Changed SDK meter report")
    print(report["reconciled"], "reconciled of", report["expected"], report["pairs"])
    raise SystemExit(0 if report["passed"] else 1)
