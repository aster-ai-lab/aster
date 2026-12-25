"""Recompute paired cancellation measurements, resampling whole process batches."""
import argparse
import gzip
import json
import math
from pathlib import Path
import random

from agent_contracts import BATCH, INTERRUPT
from paired_report import distribution, percentile
from replay_audit import audit
from toolchain import sha


def collect(rows, batch):
    pairs = {}
    for row in rows:
        i, arm, ms = row["case"], row["arm"], row["cancel_ms"]
        pair = pairs.setdefault(i, {})
        if type(i) is not int or arm not in ("A","B") or arm in pair:
            raise ValueError("invalid pair key")
        if row["action"] in INTERRUPT:
            if type(ms) not in (int,float) or not math.isfinite(ms) or ms < 0:
                raise ValueError("invalid cancellation time")
        elif ms is not None:
            raise ValueError("unexpected cancellation time")
        pair[arm] = row
    if not pairs or set(pairs) != set(range(len(pairs))) or len(pairs) % batch:
        raise ValueError("incomplete batches")
    blocks = [[] for _ in range(len(pairs)//batch)]
    for i, pair in sorted(pairs.items()):
        if set(pair) != {"A","B"} or pair["A"]["action"] != pair["B"]["action"]:
            raise ValueError("unmatched observations")
        if pair["A"]["action"] in INTERRUPT:
            blocks[i//batch].append((pair["A"]["action"], pair["A"]["cancel_ms"], pair["B"]["cancel_ms"]))
    return blocks


def compare(samples):
    _, a, b = zip(*samples)
    delta = [right-left for left,right in zip(a,b)]
    return dict(A=distribution(a), B=distribution(b), paired_delta_ms=distribution(delta),
                B_slower=sum(v>0 for v in delta), equal=delta.count(0), B_faster=sum(v<0 for v in delta))


def interval(blocks, seed, draws):
    rng = random.Random(seed)
    shifts = {p:[] for p in (.5,.95)}
    for _ in range(draws):
        picks = rng.choices(blocks, k=len(blocks))
        _, a, b = zip(*(row for block in picks for row in block))
        left, right = sorted(a), sorted(b)
        for p, values in shifts.items():
            values.append(percentile(right,p)-percentile(left,p))
    return {str(p):[percentile(sorted(values),q) for q in (.025,.975)] for p,values in shifts.items()}


def analyze(folder):
    info = audit(folder)
    report = json.loads((folder/"report.json").read_bytes())
    if info["schema"] != "aster.k.agent-scheduling.v2" or report["batch"] != BATCH:
        raise ValueError("unexpected batch or schema")
    path = folder/"trials.jsonl.gz"
    raw = gzip.decompress(path.read_bytes()) if path.exists() else (folder/"trials.jsonl").read_bytes()
    import hashlib
    if hashlib.sha256(raw).hexdigest() != report["trials"]:
        raise ValueError("ledger changed")
    blocks = collect(map(json.loads,raw.splitlines()),BATCH)
    samples = sum(blocks, [])
    if len(samples) < 200 or any(not block for block in blocks):
        raise ValueError("insufficient observations")
    return dict(schema="aster.k.cancellation-latency.v1", arms=info["arms"], release_eligible=False,
                analyzer=sha(Path(__file__)), trials=report["trials"], batch=BATCH, blocks=len(blocks),
                overall=compare(samples), by_action={k:compare([r for r in samples if r[0]==k]) for k in INTERRUPT},
                by_order={arm:compare(sum(blocks[i::2],[])) for i,arm in enumerate(("AB","BA"))},
                bootstrap=dict(seed=951029, draws=10000, difference_of_quantiles_B_minus_A_ms_95pct=interval(blocks,951029,10000)))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("agent",type=Path)
    print(json.dumps(analyze(parser.parse_args().agent),indent=2,allow_nan=False))
