"""Decompose measured Kimi output without counting reasoning a second time."""
import argparse
import json
from collections import defaultdict
from pathlib import Path

from audit_export import CALL, TRIAL, audit, records
from live_report import read, require, sha


def totals(calls):
    result = dict(calls=0, missing_output=0, output=0, reasoning=0, other_output=0,
                  unclassified_output=0, missing_reasoning=0)
    for row in calls:
        result["calls"] += 1
        total, thought = row["output_tokens"], row["reasoning_tokens"]
        require(total is None or type(total) is int and total >= 0, "invalid_output")
        require(thought is None or type(thought) is int and total is not None and 0 <= thought <= total,
                "invalid_reasoning")
        if total is None:
            result["missing_output"] += 1
            continue
        result["output"] += total
        if thought is None:
            result["unclassified_output"] += total
            result["missing_reasoning"] += 1
        else:
            result["reasoning"] += thought
            result["other_output"] += total - thought
    return result


def paired(trials):
    complete, common = [], []
    for arms in trials.values():
        require(set(arms) == {"A","B"}, "incomplete_pair")
        both = {a:totals(calls) for a,(_,calls) in arms.items()}
        if all(r["calls"] and not r["missing_output"] and not r["missing_reasoning"] for r in both.values()):
            complete.append(both)
            if all(passed for passed,_ in arms.values()):
                common.append(both)

    def delta(pairs):
        return dict(pairs=len(pairs), B_minus_A={
            k:sum(r["B"][k]-r["A"][k] for r in pairs) if pairs else None
            for k in ("calls","output","reasoning","other_output")})
    return dict(pairs=len(trials), excluded=len(trials)-len(complete),
                complete=delta(complete), both_passed_complete=delta(common))


def report(root):
    identity = sha(root/"metrics.json")
    audit(root)
    m = read(root/"metrics.json")
    by_arm = defaultdict(list)
    requests = defaultdict(list)
    groups = defaultdict(lambda:defaultdict(dict))
    for key,c in records(root/"requests.csv", m["exports"]["requests.csv"], CALL):
        by_arm[key[0],c["arm"]].append(c)
        requests[key].append(c)
    for key,t in records(root/"trials.csv", m["exports"]["trials.csv"], TRIAL):
        phase,case,repeat,arm = key
        if phase != "switch":
            groups[phase][case,repeat][arm] = (t["passed"],requests[key])
    phases = {}
    for phase,ref in m["phases"].items():
        all_calls = {a:totals(by_arm[phase,a]) for a in "AB"}
        for a,r in all_calls.items():
            require(r["output"] == ref["usage"][a]["measured"]["output"], "output_mismatch")
        phases[phase] = dict(observed=all_calls,
                             paired=None if phase=="switch" else paired(groups[phase]))
    require(sha(root/"metrics.json")==identity, "changed_metrics")
    return dict(schema="aster.k.output-audit.v1", metrics=identity, runner=sha(Path(__file__)),
                phases=phases, release_eligible=False)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("directory", type=Path)
    parser.add_argument("--check", type=Path)
    args = parser.parse_args()
    result = report(args.directory)
    if args.check:
        require(result == read(args.check), "changed_output_report")
        print("Verified output attribution", len(result["phases"]), "phases")
    else:
        print(json.dumps(result, indent=2, allow_nan=False))
