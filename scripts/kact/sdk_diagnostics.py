"""Explain SDK mismatches and bound observed request cost without imputing cache hits."""
import argparse
from contextlib import redirect_stdout
import json
from pathlib import Path
import sys

import sdk_report
from toolchain import sha


def usage(calls):
    known = dict(uncached_input=0, cached_input=0, output=0)
    incomplete = []
    unsplit = 0
    for i, call in enumerate(calls):
        total, cached, output = (call.get(k) for k in ("input_tokens", "cached_tokens", "output_tokens"))
        if not all(type(x) is int and x >= 0 for x in (total, output)) or (
                cached is not None and (type(cached) is not int or not 0 <= cached <= total)):
            incomplete.append(i)
            continue
        known["output"] += output
        if cached is None:
            unsplit += total
        else:
            known["uncached_input"] += total-cached
            known["cached_input"] += cached
    return dict(requests=len(calls), known=known, unsplit_input=unsplit,
                missing_split=sum(c.get("cached_tokens") is None for c in calls),
                invalid_or_missing_totals=incomplete)


def upper(a, b):
    # Maximize each class separately over unknown splits and shared nonnegative prices.
    if any(x["invalid_or_missing_totals"] or not x["requests"] for x in (a, b)):
        return None
    ratios = []
    for key, floor in a["known"].items():
        ceiling = b["known"][key] + (0 if key == "output" else b["unsplit_input"])
        if floor:
            ratios.append(ceiling/floor)
        elif ceiling:
            return None
    return max(ratios, default=None)


def reply_evidence(row):
    if row["case"] != "context":
        return None
    replies = [c.get("visible_sha256") for c in row["requests"]
               if c.get("stream") and c.get("finish") == "stop" and c.get("status") == 200]
    if len(replies) != 2 or not all(replies):
        return None
    return dict(first_matches_wire=replies[0] == row.get("first_raw_sha256") == row.get("streamed_raw_sha256"),
                resumed_matches_wire=replies[1] == row.get("second_raw_sha256"),
                first_exact=row.get("first_sha256") == row["expected_sha256"],
                resumed_exact=row.get("second_sha256") == row["expected_sha256"])


def diagnostics(root):
    with redirect_stdout(sys.stderr):
        sdk_report.audit(root)
    rows = sdk_report.rows(root/"trials.jsonl")
    arms = {}
    for arm in "AB":
        trials = [r for r in rows if r["arm"] == arm]
        calls = [c for r in trials for c in r["requests"]]
        arms[arm] = dict(trials=len(trials), passed=sum(r["ok"] for r in trials),
                         functional=sum(r.get("functional_ok") is True for r in trials),
                         usage=usage(calls),
                         failures=[dict(case=r["case"], repeat=r["repeat"], failed=r["failed"],
                                        context=reply_evidence(r), usage=usage(r["requests"]))
                                   for r in trials if r["failed"]])
    bound = upper(arms["A"]["usage"], arms["B"]["usage"])
    reported = sdk_report.read(root/"metrics.json")["results"]["cost"]
    if reported["status"] == "finite" and bound != reported["upper_B_over_A"]:
        raise ValueError("SDK cost recomputation disagrees")
    return dict(schema="aster.k.sdk-diagnostics.v1", release_eligible=False,
                metrics_sha256=sha(root/"metrics.json"), arms=arms,
                observed_requests_upper_B_over_A=bound)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path)
    print(json.dumps(diagnostics(parser.parse_args().root), indent=2, allow_nan=False))
