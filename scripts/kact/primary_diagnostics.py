"""Read a fixed paired prefix offline and separate answer errors from incomplete trials."""
import argparse
from collections import Counter
from hashlib import sha256
import json
from pathlib import Path

import paired_report as metrics
from paired_run import matrix
from paired_tasks import tasks, fingerprint
from kimi import SELECTED, MODEL


def classify(row):
    if row["passed"]:
        outcome = "passed"
    elif row["completed"]:
        outcome = "wrong_completed"
    else:
        outcome = "correct_incomplete" if row["correct"] else "incorrect_incomplete"
    return dict(outcome=outcome, missing_usage=metrics.units(row["requests"])["missing_requests"],
                errors=[r["error"] for r in row["requests"] if r.get("error")])


def pair_rows(rows, schedule):
    if not rows or len(rows) % 2 or len(rows) > len(schedule) * 2:
        raise ValueError("Invalid pair count")
    pairs = []
    for i, (task, repeat, order, key) in enumerate(schedule[:len(rows)//2]):
        pair = {}
        for pos, arm in enumerate(order):
            row = rows[2*i+pos]
            if (row["task"], row["repeat"], row["arm"]) != (task["id"], repeat, arm):
                raise ValueError("Wrong trial allocation")
            metrics.check_row(row, task, arm, key, pos)
            pair[arm] = row
        pairs.append((pair["A"], pair["B"]))
    return pairs


def diagnose(root, count):
    if count < 1:
        raise ValueError("Invalid pair count")
    manifest = (root / "manifest.json").read_bytes()
    spec = json.loads(manifest)
    model = spec["model"]
    selected = tasks()
    if (spec["dataset"] != fingerprint() or spec["selected"] != [t["id"] for t in selected]
            or selected != json.loads((root / "tasks.json").read_bytes())
            or spec["repeats"] != 3 or spec["expected_rows"] != 1200 or count > 600
            or model["identifier"] != SELECTED or model["id"] != MODEL
            or model["provider"] != SELECTED.split("/")[0] or model["source"] != "~/.aster/config.acl"
            or model["tls_verification"] is not True or model["request_body"] != "unaltered"
            or model["mechanism"] != "live_https_streaming_meter"
            or spec["arms"]["A"]["binary_sha256"] == spec["arms"]["B"]["binary_sha256"]):
        raise ValueError("Unexpected primary experiment")
    with (root / "trials.jsonl").open("rb") as file:
        lines = [file.readline() for _ in range(count * 2)]
    if not lines[-1].endswith(b"\n"):
        raise ValueError("Incomplete prefix")
    pairs = pair_rows([json.loads(line) for line in lines], list(matrix(selected, 3, spec["seed"])))
    if count == 600 and metrics.verify(root) != (spec, pairs):
        raise ValueError("Full run verification mismatch")
    arms = {}
    for arm, rows in zip("AB", zip(*pairs), strict=True):
        stats = metrics.aggregate(rows)
        details = [classify(r) for r in rows]
        arms[arm] = dict(binary=spec["arms"][arm]["binary_sha256"],
                         outcomes=Counter(d["outcome"] for d in details),
                         failures=[dict(task=r["task"], repeat=r["repeat"], **d)
                                   for r, d in zip(rows, details) if not r["passed"]],
                         ledger=stats["token_ledger"], receipts=stats["receipt_checks"],
                         confirmed=stats["confirmed_trials"],
                         metrics={k: stats["metrics"][k] for k in
                                  ("wall_ms", "e2e_ms", "ttft_ms", "cpu_ms", "peak_rss_bytes")})
    return dict(release_eligible=False, pairs=count, model=SELECTED, sealed=count == 600,
                manifest_sha256=sha256(manifest).hexdigest(), prefix_sha256=sha256(b"".join(lines)).hexdigest(),
                outcomes=Counter(f'{int(a["passed"])}{int(b["passed"])}' for a,b in pairs),
                arms=arms, price=metrics.price_envelope(arms["A"]["ledger"], arms["B"]["ledger"]))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("primary", type=Path)
    parser.add_argument("pairs", type=int)
    args = parser.parse_args()
    print(json.dumps(diagnose(args.primary, args.pairs), sort_keys=True, indent=2, allow_nan=False))
