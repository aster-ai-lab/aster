"""Balanced process order on identical synthetic memory queries. No model access."""
import argparse
import json
from pathlib import Path
import tempfile

from candidate import dump
import memory_contracts as memory
from paired_report import distribution
from toolchain import sha

ORDER = ("AB", "BA", "BA", "AB")


def aggregate(rounds):
    if len(rounds) != len(ORDER) or not rounds[0]["A"]:
        raise ValueError("incomplete rounds")
    reference = rounds[0]["A"]
    report = {}
    for arm in "AB":
        times, hits, reciprocal = [], 0, 0
        for rows in rounds:
            for expected, observed in zip(reference, rows[arm], strict=True):
                if any(expected[key] != observed[key] for key in ("query","expected","limit","ids","rank")):
                    raise ValueError("changed query, ranking or outcome")
                ids, key, ns = observed["ids"], observed["expected"], observed["ns"]
                rank = ids.index(key)+1 if key in ids else None
                if observed["rank"] != rank or type(ns) is not int or ns <= 0:
                    raise ValueError("invalid rank or elapsed time")
                times.append(ns)
                if rank:
                    hits += 1
                    reciprocal += 1 / rank
        report[arm] = dict(queries=len(times), hits=hits, recall=hits/len(times), mrr=reciprocal/len(times),
                           elapsed_ns=sum(times), throughput_per_s=len(times)*1e9/sum(times),
                           latency_ms=distribution(t/1e6 for t in times))
    ratio = report["A"]["elapsed_ns"] / report["B"]["elapsed_ns"]
    return dict(**report, throughput_B_over_A=ratio, throughput_pass=ratio >= .95)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for key in ("baseline", "candidate", "fixture", "out"):
        parser.add_argument("--"+key, type=Path, required=True)
    args = parser.parse_args()
    arms = dict(A=args.baseline.resolve(strict=True), B=args.candidate.resolve(strict=True))
    fixture = args.fixture.resolve(strict=True)
    inputs = dict(**arms, fixture=fixture, replay=Path(memory.__file__), runner=Path(__file__))
    pins = {k:sha(v) for k,v in inputs.items()}
    if pins["A"] == pins["B"] or not __debug__:
        raise ValueError("distinct arms and active checks required")
    args.out.mkdir(parents=True)
    rounds, files = [], {}
    for i, order in enumerate(ORDER):
        folder = args.out / f"{i}-{order}"
        folder.mkdir()
        with tempfile.TemporaryDirectory() as root:
            result = memory.rankings({a:arms[a] for a in order}, fixture, Path(root).resolve(), 100, folder)
        dump(folder / "summary.json", result)
        if result["queries"] != 1000 or result["identical"] != 1000:
            raise ValueError("ranking mismatch")
        rounds.append({a:json.loads((folder / f"ranking-{a}.json").read_bytes()) for a in "AB"})
        files.update({str(p.relative_to(args.out)):sha(p) for p in folder.glob("*.json")})
    if pins != {k:sha(v) for k,v in inputs.items()}:
        raise ValueError("input changed")
    metrics = aggregate(rounds)
    dump(args.out/"report.json",dict(schema="aster.k.memory-benchmark.v1", offline=True, release_eligible=False,
          order=ORDER, distinct_query_cases=1000, pins=pins, evidence=files, metrics=metrics))
    if not metrics["throughput_pass"]:
        raise SystemExit(1)


if __name__ == "__main__":
    main()
