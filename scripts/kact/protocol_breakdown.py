"""Separate missing cache splits from other failures without regrading trials."""
import argparse
from collections import Counter
import json
from pathlib import Path

from live_cli import require
from paired_report import price_envelope, token_ledger
from protocol_audit import audit
from qualification import unique
from toolchain import sha


def category(row, paged):
    # The caller has already verified the original strict verdict. A failed
    # receipt must satisfy every non-usage check to be isolated here.
    if row["ok"]:
        return "strict_pass"
    case = row["case"]
    required = ["wire_valid", "replay", "complete", "provider", "executing" if case=="cancel" else "answer"]
    if paged and case in ("collision", "write"):
        required.append("cursor_valid")
    required.extend({"write": ["patch"], "collision": ["conflict_rejected"],
                     "render": ["render_verified", "read_once"],
                     "moli": ["cache_verified", "read_once"]}.get(case, []))
    if (row.get("exit") != 0 or row.get("invalid_output") or row.get("events", 0) < 1
            or (case == "cancel" and "cancel_ms" not in row)
            or any(row.get(k) is not True for k in required)):
        return "other_failure"
    usage = token_ledger(row["requests"])
    if row.get("usage") is False and usage["complete_totals"] and usage["missing_split"]:
        return "cache_split_only"
    return "other_failure"


def breakdown(root):
    digest = sha(root/"report.json")
    report, rows = audit(root, verbose=False)
    require(digest == sha(root/"report.json"), "changed_protocol_report")
    paged = report["schema"].endswith(".v2")
    cases = {}
    for case in sorted({row["case"] for row in rows}):
        selected = [r for r in rows if r["case"] == case]
        pairs = Counter()
        arms = {}
        for arm in "AB":
            batch = [r for r in selected if r["arm"] == arm]
            counts = Counter(category(r, paged) for r in batch)
            arms[arm] = dict(n=len(batch), strict_pass=counts["strict_pass"],
                             cache_split_only=counts["cache_split_only"], other_failure=counts["other_failure"],
                             usage=token_ledger(c for r in batch for c in r["requests"]))
        for i in range(0, len(selected), 2):
            a,b = sorted(selected[i:i+2], key=lambda r:r["arm"])
            require(a["arm"]=="A" and b["arm"]=="B" and a["repeat"]==b["repeat"], "bad_pair")
            pairs[category(a, paged)+"/"+category(b, paged)] += 1
        cases[case] = dict(arms=arms, pairs_A_B=dict(pairs),
                           price_envelope=price_envelope(arms["A"]["usage"], arms["B"]["usage"]))
    return dict(schema="aster.k.protocol-breakdown.v1", model=report["model"], report_sha256=digest,
                trials_sha256=report["trials_sha256"], cases=cases, release_eligible=False)


if __name__=="__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("root", type=Path)
    parser.add_argument("--check", type=Path)
    args = parser.parse_args()
    expected = breakdown(args.root)
    if args.check:
        require(json.loads(args.check.read_bytes(), object_pairs_hook=unique) == expected, "changed_breakdown")
        print("Verified", ", ".join(expected["cases"]))
    else:
        print(json.dumps(expected, sort_keys=True, indent=2, allow_nan=False))
