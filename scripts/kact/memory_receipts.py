"""Recompute balanced memory benchmark receipts from raw or gzipped trials."""
import argparse
import gzip
import hashlib
import json
from pathlib import Path
import re
import statistics

import memory_benchmark as bench
import memory_contracts as memory
from toolchain import sha


def require(value, label):
    if not value:
        raise ValueError(label)


def summary(rows):
    times = sorted(r["ns"] for r in rows)
    require(len(times) == 1000, "sample count")
    for r, expected in zip(rows, memory.queries(100), strict=True):
        require((r["query"], r["expected"], r["limit"]) == expected, "fixture mismatch")
        ids = r["ids"]
        require(isinstance(ids, list) and len(set(ids)) == len(ids) <= expected[2]
                and all(key in DOCUMENTS for key in ids), "invalid results")
        require(type(r["ns"]) is int and r["ns"] > 0, "elapsed")
        rank = ids.index(expected[1]) + 1 if expected[1] in ids else None
        require((r["rank"] is None or type(r["rank"]) is int) and r["rank"] == rank, "rank")
    return dict(queries=1000, documents=100,
                recall_at_requested_k=statistics.mean(bool(r["rank"]) for r in rows),
                mrr=statistics.mean(1/r["rank"] if r["rank"] else 0 for r in rows),
                throughput_per_s=1e12/sum(times),
                **{f"p{p}_ms": times[p*10-1]/1e6 for p in (50, 95, 99)})


DOCUMENTS = frozenset(f"record-{i}" for i in range(100))


def audit(root, binaries=None):
    report = json.loads((root/"report.json").read_bytes())
    require(report["schema"] == "aster.k.memory-benchmark.v1" and report["offline"] is True
            and report["release_eligible"] is False and report["order"] == list(bench.ORDER)
            and report["distinct_query_cases"] == 1000, "benchmark metadata")
    pins = report["pins"]
    require(set(pins) == {"A", "B", "fixture", "runner", "replay"} and pins["A"] != pins["B"]
            and all(re.fullmatch("[a-f0-9]{64}", h) for h in pins.values()), "pins")
    for name, path in dict(runner=Path(bench.__file__), replay=Path(memory.__file__),
                           **(binaries or {})).items():
        require(pins[name] == sha(path), name)
    hashes = {}
    rounds = []

    def read(name):
        path = root/name
        gz = root/(name+".gz")
        require(path.is_file() != gz.is_file(), name)
        raw = path.read_bytes() if path.is_file() else gzip.decompress(gz.read_bytes())
        hashes[name] = hashlib.sha256(raw).hexdigest()
        return json.loads(raw)

    for i, order in enumerate(bench.ORDER):
        prefix = f"{i}-{order}/"
        rows = {a: read(prefix+f"ranking-{a}.json") for a in order}
        expected = dict(arms={a: summary(rows[a]) for a in order},
                        identical=1000, queries=1000, different=[])
        require(read(prefix+"summary.json") == expected, prefix+"summary")
        rounds.append(rows)
    require(hashes == report["evidence"], "evidence digest")
    require(bench.aggregate(rounds) == report["metrics"], "aggregate")
    return report["metrics"]


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path)
    parser.add_argument("--inputs", nargs=3, type=Path, metavar=("A", "B", "fixture"))
    args = parser.parse_args()
    print(json.dumps(audit(args.root, dict(zip(("A", "B", "fixture"), args.inputs))
                           if args.inputs else None), indent=2))
