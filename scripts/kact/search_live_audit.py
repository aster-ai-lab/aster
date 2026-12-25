"""Recompute the fixed ABBA search probes offline, including their negative baselines."""
import argparse
import hashlib
import json
import math
from pathlib import Path
import re

HERE = Path(__file__).resolve().parent
MODEL = "k3.2-flash"
KINDS = {"search-query", "wiki-query", "search-validation", "search-dispatch", "search-limits"}


def require(ok, message):
    if not ok:
        raise ValueError(message)


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def outcome(kind, steps):
    if kind == "search-query":
        require(len(steps) == 3, "query sequence")
        for i, s in enumerate(steps):
            require(s["index"] == i and s["receipts"] == i+1 and s["invalid_headers"] == 0
                    and all(s[k] is True for k in ("exact", "failed", "answer_ok"))
                    and type(s["connections"]) is int and s["connections"] >= 0, "proxy evidence")
        return None if [s["connections"] > 0 for s in steps] == [True, False, True] else "search_after_empty_query"
    require(len(steps) == 1, "single operation")
    step = steps[0]
    if kind == "wiki-query":
        require(all(step[k] is True for k in ("raw", "nested", "callback", "answer", "trace", "receipt")),
                "wiki evidence")
        return None
    if step["bits"] is None and all(step[k] is False for k in ("exact", "trace", "approval", "answer")):
        return "invalid_trace"
    require(all(step[k] is True for k in ("exact", "trace", "approval", "answer"))
            and re.fullmatch("[01]{3}", step["bits"]), "program evidence")
    return None if step["bits"] == "111" else "wrong_diagnostic"


def receipts(calls, turns, counts, failure):
    if failure == "invalid_trace":
        require(len(calls) == 1 and calls[0]["stream"] is True and calls[0]["finish"] == "tool_calls",
                "invalid trace must have only the initial call")
    else:
        require([c["finish"] for c in calls if c["stream"]] == ["tool_calls", "stop"] * turns, "stream trace")
    for c in calls:
        require(c["status"] == 200 and c["model"] == c["returned_model"] == MODEL
                and not c.get("model_changed") and not c.get("error")
                and c["sent_usage"] is True and c["sent_finish"] is True, "model receipt")
        # A failed write of the zero-length HTTP terminator can follow a
        # complete provider response. Count this separately from a partial body.
        require((not c.get("disconnected") and "failed_write_at" not in c) or
                (c.get("disconnected") is True and c.get("failed_write_at") == "end_chunk"), "partial response")
        require(all(re.fullmatch("[a-f0-9]{64}", c[k]) for k in ("request_sha256", "response_sha256")),
                "request or response digest")
        total, cached, output = (c[k] for k in ("input_tokens", "cached_tokens", "output_tokens"))
        require(all(type(x) is int for x in (total, cached, output)) and 0 <= cached <= total
                and output >= 0, "token split")
        counts["uncached_input"] += total-cached
        counts["cached_input"] += cached
        counts["output"] += output


def audit(folder, baseline, build):
    report = json.loads((folder/"report.json").read_bytes())
    ledger = folder/"trials.jsonl"
    require(report["trials"] == digest(ledger) and report["release_eligible"] is False, "ledger hash or scope")
    model = report["model"]
    require(model["provider"] == "kimi-03" and model["id"] == MODEL and model["identifier"] == "kimi-03/"+MODEL
            and model["source"] == "~/.aster/config.acl" and model["tls_verification"] is True
            and model["mechanism"] == "live_https_streaming_meter" and model["request_body"] == "unaltered",
            "model selection")
    kind = next((k for k in KINDS if report["schema"] == f"aster.k.{k}.v1"), None)
    require(kind, "unknown schema")
    files = dict(runner=kind.replace("-", "_")+"_live", meter="kimi", client="live_features", report="recall_live")
    if kind == "search-query":
        files["reject"] = "search_circuit"
    else:
        files["settings"] = "search_access"
    if kind == "wiki-query":
        files["host"] = "wiki_sessions"
    candidate = json.loads(build.read_bytes())["k"]["sha256"]
    pins = {key:digest(HERE/(name+".py")) for key, name in files.items()}
    require(baseline != candidate and report["pins"] == dict(pins, A=baseline, B=candidate), "input pins")
    rows = list(map(json.loads, ledger.read_bytes().splitlines()))
    require([(r["arm"], r["repeat"]) for r in rows] == [("A", 0), ("B", 0), ("B", 1), ("A", 1)], "ABBA order")
    usage, end_chunk_failures = {}, {}
    for arm in "AB":
        trials = [r for r in rows if r["arm"] == arm]
        counts = dict(uncached_input=0, cached_input=0, output=0)
        for row in trials:
            failure = outcome(kind, row["steps"])
            require(row["ok"] is (failure is None) and row.get("failure") == failure, "trial verdict")
            require(math.isfinite(row["elapsed_ms"]) and row["elapsed_ms"] > 0, "wall time")
            receipts(row["requests"], len(row["steps"]), counts, failure)
        require(report["passed"][arm] == sum(r["ok"] for r in trials), "pass count")
        require(report["usage"][arm] == dict(counted=counts, missing_requests=0), "usage totals")
        usage[arm] = counts
        end_chunk_failures[arm] = sum(c.get("failed_write_at") == "end_chunk"
                                      for r in trials for c in r["requests"])
    require(min(usage["A"].values()) > 0, "missing positive reference class")
    ratios = {k:usage["B"][k]/v for k,v in usage["A"].items()}
    upper = max(ratios.values())
    require(report["cost"]["status"] == "finite" and report["cost"]["ratios"] == ratios
            and report["cost"]["upper_B_over_A"] == upper, "cost envelope")
    return dict(incomplete_trials=sum(r.get("failure") == "invalid_trace" for r in rows),
                schema=report["schema"], trials=report["trials"], A=baseline, B=candidate,
                requests=sum(len(r["requests"]) for r in rows), passed=report["passed"],
                end_chunk_failures=end_chunk_failures, usage=usage, upper_B_over_A=upper, release_eligible=False)


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("folder", type=Path)
    p.add_argument("baseline_sha256")
    p.add_argument("build", type=Path)
    args = p.parse_args()
    print(json.dumps(audit(args.folder, args.baseline_sha256, args.build), sort_keys=True))
