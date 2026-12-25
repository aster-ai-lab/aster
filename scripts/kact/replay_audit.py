"""Recalculate the complete local ACP replay suites without model access."""
import argparse
from collections import Counter
import gzip
import hashlib
import json
import math
from pathlib import Path

import agent_contracts as agent
import session_transitions as state
import wire_contracts as wire
from feature_report import require
from paired_report import distribution
from qualification import unique
from toolchain import sha


def latency(values):
    require(all(type(v) in (int, float) and math.isfinite(v) and v >= 0 for v in values), "Invalid timing")
    return distribution(values)


def check_wire(groups, report):
    expected = list(wire.corpus())
    for arm, rows in groups.items():
        require(len(rows) == len(expected), "Incomplete framing corpus")
        for r, (case, method, framing, key, wanted, raw) in zip(rows, expected, strict=True):
            require((r["case"], r["method"], r["framing"]) == (case, method, framing)
                    and r["bytes"] == len(raw) and r["input_sha256"] == hashlib.sha256(raw).hexdigest(),
                    "Changed wire input")
            reply = r["response"]
            require(r["failure"] is None and "method" not in reply and wire.SECRET not in json.dumps(reply)
                    and wire.check(reply, key, wanted) is None, "Invalid wire reply")
        require(report["metrics"][arm] == dict(total=len(expected), passed=len(expected), failures={},
                latency_ms=latency([r["ms"] for r in rows])), "Incorrect wire totals")
    require(all(a["response"] == b["response"] for a, b in zip(groups["A"], groups["B"], strict=True))
            and not report["response_differences"] and not report["failures"], "Wire responses differ")
    diagnostics = report["diagnostics"]
    names = {"truncated", "not-object", "empty", "invalid-id", "fractional-id", "duplicate-id",
             "duplicate-method", "conflicting-body"}
    require(set(diagnostics["A"]) == set(diagnostics["B"]) == names, "Incomplete malformed diagnostics")
    for name, replies in diagnostics["B"].items():
        require(len(replies) == 1 and replies[0].get("id") is None
                and replies[0]["error"]["code"] == (-32700 if name == "truncated" else -32600),
                "Incorrect malformed reply")
    changed = [key for key in diagnostics["A"] if diagnostics["A"][key] != diagnostics["B"][key]]
    require(report["malformed_differences"] == changed and not report["malformed_candidate_failures"],
            "Incorrect diagnostic totals")
    return dict(malformed_differences=changed)


def check_state(groups, report):
    expected = list(state.cases())
    require(report["cases"] == len(expected), "Incomplete state corpus")
    for arm, rows in groups.items():
        timing = []
        for i, (r, spec) in enumerate(zip(rows, expected, strict=True)):
            require(r["case"] == i and r["spec"] == list(spec) and not r["failed"] and r["trace"],
                    "Unexpected state input or failure")
            timing.extend(step["ms"] for step in r["trace"])
        require(report["results"][arm] == dict(total=len(rows), passed=len(rows), failures={},
                messages=len(timing), latency_ms=latency(timing)), "Incorrect state totals")
    for a, b in zip(groups["A"], groups["B"], strict=True):
        require(a["limits"] == b["limits"], "State limits differ")
        for x, y in zip(a["trace"], b["trace"], strict=True):
            require(x["method"] == y["method"] and x["params"] == y["params"]
                    and not any(state.different(x["reply"], y["reply"], x["method"])), "State reply differs")
    require(report["identical"] == len(expected) and report["identical_contracts"] is True
            and report["state_machine_passed"] is True and not report["differences"], "Incorrect state comparison")
    return dict(messages=report["results"]["A"]["messages"])


def check_agent(groups, report):
    expected = agent.cases()
    require(report["cases"] == len(expected), "Incomplete agent corpus")
    for arm, rows in groups.items():
        for i, (r, spec) in enumerate(zip(rows, expected, strict=True)):
            require(r["case"] == i and tuple(r[k] for k in ("action", "mode", "framing", "shape")) == spec
                    and r["ok"] is True and not r["errors"], "Unexpected agent input or failure")
        require(agent.metrics(rows) == report["results"][arm], "Incorrect agent totals")
    for a, b in zip(groups["A"], groups["B"], strict=True):
        require(all(a[k] == b[k] for k in ("responses", "observations", "prompts", "labels")), "Agent trace differs")
    require(report["passed"] is True and not report["differences"], "Incorrect agent comparison")
    return dict(actions=Counter(r["action"] for r in groups["A"]))


def audit(directory):
    manifest = json.loads((directory/"manifest.json").read_bytes(), object_pairs_hook=unique)
    report = json.loads((directory/"report.json").read_bytes(), object_pairs_hook=unique)
    require(manifest["live"] is False and manifest["release_eligible"] is report["release_eligible"] is False
            and manifest["arms"]["A"] != manifest["arms"]["B"], "Expected two distinct local replay arms")
    schema = manifest["schema"]
    if schema == "aster.k.wire.v1":
        require(report["manifest"] == sha(directory/"manifest.json"), "Changed wire manifest")
    else:
        require(all(report[key] == value for key, value in manifest.items()), "Changed replay manifest")
    compressed = directory/"trials.jsonl.gz"
    require(compressed.exists() != (directory/"trials.jsonl").exists(), "Expected one trial ledger")
    data = gzip.decompress(compressed.read_bytes()) if compressed.exists() else (directory/"trials.jsonl").read_bytes()
    require(hashlib.sha256(data).hexdigest() == report["trials"], "Changed replay trials")
    groups = {"A": [], "B": []}
    for line in data.splitlines():
        row = json.loads(line, object_pairs_hook=unique)
        groups[row["arm"]].append(row)
    run = {"aster.k.wire.v1": check_wire, "aster.k.state.v1": check_state,
           "aster.k.agent-scheduling.v2": check_agent}[schema]
    return dict(schema=schema, arms=manifest["arms"], pairs=len(groups["A"]), **run(groups, report))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    print(json.dumps(audit(parser.parse_args().directory)))
