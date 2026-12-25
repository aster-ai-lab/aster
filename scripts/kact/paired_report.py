"""Independently check every trial and report task-paired Kimi measurements."""
import argparse
from collections import Counter, defaultdict
import csv
import json
import math
from pathlib import Path
import random
import statistics
import re

from candidate import dump
from kimi import SELECTED, MODEL
from paired_tasks import grade, fingerprint, tasks
from paired_run import matrix
from toolchain import sha

CLASSES = ("uncached_input", "cached_input", "output")
METRICS = ("initialize_ms", "open_ms", "ready_ms", "ttft_ms", "prompt_ms", "e2e_ms", "shutdown_ms",
           "wall_ms", "peak_rss_bytes", "cpu_user_ms", "cpu_system_ms", "cpu_ms", "input_bytes",
           "output_bytes", "answer_bytes", "attempts", "auxiliary", "input_tokens", "output_tokens", "tokens",
           "cache_tokens", "uncached_tokens", "approvals", "denied", "block_inputs", "block_outputs",
           "voluntary_switches", "involuntary_switches")
BOOTSTRAPS = 10000


def ratio(b, a):
    return b / a if a else None


def percentile(ordered, p):
    if not ordered:
        return None
    return ordered[math.ceil(len(ordered) * p) - 1]


def distribution(values):
    """No interpolation. Omit unsupported percentiles rather than relabel maxima."""
    xs = sorted(x for x in values if type(x) in (int, float) and math.isfinite(x))
    n = len(xs)
    if not n:
        return {"n": 0}
    return dict(n=n, min=xs[0], max=xs[-1], mean=statistics.fmean(xs), p50=percentile(xs, .5) if n >= 30 else None,
                p95=percentile(xs, .95) if n >= 200 else None,
                p99=percentile(xs, .99) if n >= 1000 else None)


def task_bootstrap(groups, seed):
    # Resample tasks, keeping their A/B outcomes and all repeats together.
    changes = [statistics.fmean(g) for g in groups.values()]
    n = len(changes)
    observed = statistics.fmean(changes)
    rng = random.Random(seed)
    if n < 2:
        return dict(tasks=n, observed_pp=observed * 100, ci95_pp=None)
    sampling = sorted(statistics.fmean(rng.choices(changes, k=n)) for _ in range(BOOTSTRAPS))
    return dict(tasks=n, observed_pp=observed * 100, ci95_pp=[100 * percentile(sampling, p) for p in (.025, .975)],
                bootstrap_replicates=BOOTSTRAPS, seed=seed, unit="task")


def units(requests):
    total = dict.fromkeys(CLASSES, 0)
    unknown = 0
    for r in requests:
        values = [r.get(key) for key in ("input_tokens", "cached_tokens", "output_tokens")]
        if not all(type(x) is int and x >= 0 for x in values) or values[1] > values[0]:
            unknown += 1
            continue
        inp, hit, out = values
        total["uncached_input"] += inp - hit
        total["cached_input"] += hit
        total["output"] += out
    return dict(counted=total, missing_requests=unknown)


def provider_evidence(row):
    requests = row["requests"]
    return bool(row.get("selected_model") == SELECTED and
                any(r.get("stream") and r.get("has_prompt") for r in requests) and
                all(r.get("model") == MODEL and r.get("returned_model") == MODEL
                    and r.get("status") == 200 and r.get("finish") and not r.get("error")
                    and not r.get("model_changed") for r in requests))


def reconciled(row):
    # Only stream calls feed the ACP turn. The separate, non-streaming
    # suggestion model call is billable and remains in the overall totals.
    requests = [r for r in row["requests"] if r.get("stream")]
    measured = units(requests)
    usage = row.get("usage")
    if not requests or measured["missing_requests"] or not isinstance(usage, dict):
        return "missing"
    amounts = measured["counted"]
    inputs = amounts["uncached_input"] + amounts["cached_input"]
    expected = dict(inputTokens=inputs, outputTokens=amounts["output"], modelCalls=len(requests),
                    totalTokens=inputs + amounts["output"], cachedReadTokens=amounts["cached_input"])
    return "match" if all(usage.get(key) == n for key, n in expected.items()) else "mismatch"


def cost_bound(a, b):
    """B·p / A·p is a weighted mean of class ratios for p>=0 and A·p>0."""
    if a["missing_requests"] or b["missing_requests"]:
        return dict(upper_B_over_A=None, status="incomplete_usage")
    av, bv = (item["counted"] for item in (a, b))
    by_class = {k: ratio(bv[k], av[k]) for k in CLASSES}
    if not any(av.values()):
        return dict(upper_B_over_A=None, status="zero_baseline", ratios=by_class)
    if any(av[k] == 0 and bv[k] > 0 for k in CLASSES):
        return dict(upper_B_over_A=None, status="unbounded", ratios=by_class)
    upper = max(v for v in by_class.values() if v is not None)
    return dict(upper_B_over_A=upper, status="finite", ratios=by_class,
                assumption="Shared nonnegative per-token prices by class, positive baseline bill. No fixed fees or tiers.")


def token_ledger(requests):
    """Keep totals without a cache split separate. Unknown usage is never zero."""
    known = dict.fromkeys(CLASSES, 0)
    unknown_input = missing_input = missing_output = missing_split = calls = 0
    for record in requests:
        calls += 1
        prompt, cached, output = (record.get(k) for k in ("input_tokens", "cached_tokens", "output_tokens"))
        if any(x is not None and (type(x) is not int or x < 0) for x in (prompt, cached, output)):
            raise ValueError("Invalid provider token count")
        if cached is not None and (prompt is None or cached > prompt):
            raise ValueError("Cached tokens cannot exceed measured input")
        if prompt is None:
            missing_input += 1
        elif cached is None and prompt:
            unknown_input += prompt
            missing_split += 1
        else:
            known["uncached_input"] += prompt - (cached or 0)
            known["cached_input"] += cached or 0
        if output is None:
            missing_output += 1
        else:
            known["output"] += output
    return dict(calls=calls, measured=known, unsplit_input=unknown_input, missing_split=missing_split,
                missing_input=missing_input, missing_output=missing_output, observed_tokens=sum(known.values()) + unknown_input,
                complete_totals=bool(calls and not missing_input and not missing_output))


def price_envelope(a, b):
    """The largest possible class ratio bounds every shared nonnegative price vector.

    For each class separately, put all unsplit B input in that class and all
    unsplit A input in the other class. These are bounds, not imputed counts.
    Absent usage prevents an unconditional upper bound.
    """
    high = dict(b["measured"])
    for key in ("uncached_input", "cached_input"):
        high[key] += b["unsplit_input"]
    observed = cost_bound(dict(counted=a["measured"], missing_requests=0), dict(counted=high, missing_requests=0))
    complete = a["complete_totals"] and b["complete_totals"]
    return dict(upper_B_over_A=observed["upper_B_over_A"] if complete else None,
                status=observed["status"] if complete else "missing_totals",
                split_uncertain=bool(a["missing_split"] or b["missing_split"]),
                observed_usage_only=observed)


def check_row(row, task, arm, pair_key, position):
    if row.get("order") != position or row.get("arm") != arm or row.get("pair_key") != pair_key:
        raise ValueError(f"Pair key or randomized order mismatch in {task['id']}")
    if row.get("category") != task["category"] or row.get("attempts") != len(row["requests"]):
        raise ValueError("Trial metadata mismatch")
    calls = row["requests"]
    for call in calls:
        if (call.get("model") not in (MODEL, None) or call.get("returned_model") not in (MODEL, None)
                or call.get("model_changed")):
            raise ValueError("Non-Kimi model present in traffic")
        if call.get("status") == 200 and not re.fullmatch("[0-9a-f]{64}", call.get("request_sha256", "")):
            raise ValueError("Missing request digest")
        if any(type(call[k]) is not int or call[k] < 0
               for k in ("input_tokens", "cached_tokens", "output_tokens") if k in call):
            raise ValueError("Invalid measured counts")
    if row.get("selected_model") not in (None, SELECTED):
        raise ValueError("Wrong session model")
    for key in METRICS:
        v = row.get(key)
        if v is not None and (type(v) not in (float, int) or not math.isfinite(v) or v < 0):
            raise ValueError(f"Missing or invalid measurement for {key}")
    if (row.get("answer_bytes") is not None and row["answer_bytes"] != len(row["answer"].encode())
            or row.get("auxiliary") != sum(not r.get("stream") for r in calls)):
        raise ValueError("Evidence dimensions do not agree")
    measured = {k: sum(call.get(k, 0) for call in calls) for k in ("input_tokens", "output_tokens", "cached_tokens")}
    if (row["tokens"] != measured["input_tokens"] + measured["output_tokens"]
            or row["input_tokens"] != measured["input_tokens"] or row["output_tokens"] != measured["output_tokens"]
            or row["cache_tokens"] != measured["cached_tokens"]):
        raise ValueError("Token counts do not match provider receipts")
    trailing = row.get("trailing_usage", [])
    if (any(type(n) is not int or n < 0 for n in trailing) or trailing != sorted(set(trailing))
            or (row.get("usage_complete") and any(n > row["tokens"] for n in trailing) and not row.get("failure"))):
        raise ValueError("Unexpected trailing usage")
    if row["read_ok"] != any(t["status"] == "completed" and (t["kind"] == "read" or t["name"].lower().startswith("read"))
                             for t in row.get("tools", [])):
        raise ValueError("Unexpected file-read evidence")
    grade_result = grade(task, row.get("answer", ""), row.get("read_ok", False))
    if any(row[k] != v for k, v in grade_result.items()):
        raise ValueError(f"Grade mismatch in {task['id']}")
    provider = (any(r.get("stream") and r.get("has_prompt") for r in calls)
                and all(not r.get("error") and r.get("finish") and r.get("model") == MODEL for r in calls))
    if row.get("provider_ok") != provider:
        raise ValueError("Provider status mismatch")
    completed = bool(not row.get("failure") and row.get("exit") == 0 and provider
                     and row.get("correlated") and row.get("extra_frames") == 0
                     and row.get("stop") == "end_turn" and row.get("answer", "").strip())
    if row["completed"] != completed or row["passed"] != (completed and grade_result["correct"]):
        raise ValueError("Inconsistent completion grade")
    cost = units(calls)
    row["uncached_tokens"] = cost["counted"]["uncached_input"] if calls and not cost["missing_requests"] else None


def verify(root):
    files = {"manifest": "manifest.json", "tasks": "tasks.json", "trials": "trials.jsonl"}
    seal = json.loads((root / "sealed.json").read_text())
    for name, file in files.items():
        if seal.get(name) != sha(root / file):
            raise ValueError(f"Corrupt evidence file {file}")
    inputs = json.loads((root / "manifest.json").read_text())
    model = inputs["model"]
    if (model["identifier"] != SELECTED or model["id"] != MODEL or model["provider"] != SELECTED.split("/")[0]
            or model["source"] != "~/.aster/config.acl" or model["tls_verification"] is not True
            or model["mechanism"] != "live_https_streaming_meter" or model["request_body"] != "unaltered"
            or not re.fullmatch("[0-9a-f]{64}", model["endpoint_sha256"]) or inputs["dataset"] != fingerprint()):
        raise ValueError("Model or dataset differs from frozen experiment")
    if inputs["arms"]["A"]["binary_sha256"] == inputs["arms"]["B"]["binary_sha256"]:
        raise ValueError("Identical executable in A and B")
    selected = [t for t in tasks() if t["id"] in inputs["selected"]]
    if selected != json.loads((root / "tasks.json").read_text()) or [t["id"] for t in selected] != inputs["selected"]:
        raise ValueError("Unexpected task list")
    data = {}
    with (root / "trials.jsonl").open() as file:
        for line in file:
            row = json.loads(line)
            key = row["task"], row["repeat"], row["arm"]
            if key in data:
                raise ValueError("Duplicate trial")
            data[key] = row
    count = len(selected) * inputs["repeats"] * 2
    if count == 0 or not (len(data) == inputs["expected_rows"] == seal["count"] == count):
        raise ValueError("Missing trials")
    pairs = []
    schedule = []
    for task, repeat, order, key in matrix(selected, inputs["repeats"], inputs["seed"]):
        for pos, arm in enumerate(order):
            schedule.append((task["id"], repeat, arm))
            check_row(data[(task["id"], repeat, arm)], task, arm, key, pos)
        pairs.append(tuple(data[(task["id"], repeat, arm)] for arm in "AB"))
    if list(data) != schedule:
        raise ValueError("Actual execution order differs from allocation")
    return inputs, pairs


def aggregate(rows):
    n = len(rows)
    requests = [r for row in rows for r in row["requests"]]
    correct = sum(row["passed"] for row in rows)
    complete = sum(row["completed"] for row in rows)
    cpu_samples = [r.get("cpu_ms") for r in rows]
    return dict(n=n, passed=correct, completed=complete, answer_rate=correct/n, completion_rate=complete/n,
                first=sum(row["order"] == 0 for row in rows), transport_failures=n-complete,
                wrong_completed=complete-correct, exit_codes=Counter(str(row.get("exit")) for row in rows),
                rpc_errors=Counter(str(row["rpc_error"]) for row in rows if "rpc_error" in row),
                stops=Counter(str(row.get("stop")) for row in rows),
                calls=len(requests), main_calls=sum(bool(r.get("stream")) for r in requests),
                confirmed_trials=sum(provider_evidence(row) for row in rows),
                receipt_checks=Counter(reconciled(row) for row in rows),
                auxiliary_calls=sum(not r.get("stream") for r in requests),
                http=Counter(str(r.get("status")) for r in requests),
                reported_models=Counter(str(r.get("returned_model")) for r in requests),
                provider_confirmed=sum(r.get("status") == 200 and r.get("returned_model") == MODEL for r in requests),
                cache_hits_reported=sum("cached_tokens" in r for r in requests),
                total_tokens=sum(r["tokens"] for r in rows),
                reasoning_tokens_reported=sum(r.get("reasoning_tokens", 0) for r in requests),
                reasoning_calls_reported=sum("reasoning_tokens" in r for r in requests),
                main_tokens=sum(r.get("input_tokens", 0) + r.get("output_tokens", 0) for r in requests if r.get("stream")),
                auxiliary_tokens=sum(r.get("input_tokens", 0) + r.get("output_tokens", 0) for r in requests if not r.get("stream")),
                cost_classes=units(requests), token_ledger=token_ledger(requests),
                read_successes=sum(row.get("read_ok", False) for row in rows),
                tool_results=Counter(t["status"] or "unknown" for row in rows for t in row.get("tools", [])),
                total_cpu_ms=sum(cpu_samples) if all(v is not None for v in cpu_samples) else None,
                throughput_completed_per_s=ratio(complete * 1000, sum(row["wall_ms"] for row in rows)),
                throughput_correct_per_s=ratio(correct * 1000, sum(row["wall_ms"] for row in rows)),
                provider_ms={k: distribution(r.get(k) for r in requests) for k in ("headers_ms", "first_byte_ms", "model_ms")},
                metrics={k: distribution(row.get(k) for row in rows) for k in METRICS})


def compare(spec, pairs, output):
    a, b = [aggregate(rows) for rows in zip(*pairs)]
    quality = defaultdict(list)
    categories = defaultdict(Counter)
    outcomes = Counter()
    paired = {metric: [] for metric in METRICS}
    with (output / "pairs.csv").open("w", newline="") as stream:
        core = ["completed", "passed", "attempts", "tokens", "input_tokens", "cache_tokens", "output_tokens",
                "e2e_ms", "ttft_ms", "wall_ms", "cpu_ms", "peak_rss_bytes", "exit"]
        writer = csv.writer(stream)
        writer.writerow(["task", "repeat", "first", "result"] + [f"{arm}_{m}" for arm in "AB" for m in core])
        for x, y in pairs:
            delta = int(y["passed"]) - int(x["passed"])
            quality[x["task"]].append(delta)
            decision = ("B_only" if delta > 0 else "A_only" if delta < 0 else
                        "both_pass" if x["passed"] else "both_fail")
            outcomes[decision] += 1
            categories[x["category"]].update(dict(n=1, passed_A=x["passed"], passed_B=y["passed"],
                                                   completed_A=x["completed"], completed_B=y["completed"]))
            writer.writerow([x["task"], x["repeat"], "AB"[x["order"]], decision]
                            + [t.get(m) for t in (x, y) for m in core])
            for k in METRICS:
                if x.get(k) is not None and y.get(k) is not None:
                    paired[k].append(y[k] - x[k])
    effect = task_bootstrap(quality, spec["seed"])
    cost = cost_bound(a["cost_classes"], b["cost_classes"])
    ratios = {k: ratio(b[k], a[k]) for k in ("total_tokens", "throughput_completed_per_s", "throughput_correct_per_s")}
    for key in ("peak_rss_bytes", "cpu_ms", "wall_ms", "e2e_ms", "ttft_ms"):
        x, y = (item["metrics"][key] for item in (a, b))
        for p in ("mean", "p50", "p95", "p99"):
            ratios[key+"_"+p] = (ratio(y[p], x[p]) if x.get(p) is not None and y.get(p) is not None
                                  and x["n"] == y["n"] == len(pairs) else None)
    gates = dict(live_sample=len(quality) == 200 and len(pairs) >= 600 and spec["repeats"] >= 3,
                 live_model=all(arm["confirmed_trials"] == len(pairs) for arm in (a, b)),
                 usage_complete=all(arm["cost_classes"]["missing_requests"] == 0 and arm["calls"] >= len(pairs)
                                    for arm in (a, b)) and all(r["requests"] for pair in pairs for r in pair),
                 all_transports=all(arm["completed"] == arm["n"] for arm in (a, b)),
                 quality=bool(effect["ci95_pp"] and effect["ci95_pp"][0] >= -2),
                 cost=cost["status"] == "finite" and cost["upper_B_over_A"] <= 1.05,
                 tokens=ratios["total_tokens"] is not None and ratios["total_tokens"] <= 1.05,
                 throughput=ratios["throughput_completed_per_s"] is not None and ratios["throughput_completed_per_s"] >= .95)
    for key in ("peak_rss_bytes_mean", "cpu_ms_mean"):
        gates[key] = (ratios[key] is not None and ratios[key] <= 1.05) if len(pairs) >= 30 else None
    if not gates["live_sample"]:
        for gate in ("cost", "tokens", "quality", "throughput"):
            gates[gate] = None
    if not gates["usage_complete"]:
        gates["cost"] = gates["tokens"] = None
        cost.update(upper_B_over_A=None, status="incomplete_usage")
    result = dict(schema="aster.k.live-report.v1", model=SELECTED, build=spec["arms"], pairs=len(pairs),
                  A=a, B=b, B_over_A=ratios, task_paired_effect=effect, cost_bound=cost,
                  relative_price_envelope=price_envelope(a["token_ledger"], b["token_ledger"]),
                  paired_B_minus_A={k: distribution(v) for k, v in paired.items()},
                  counts=outcomes, categories=dict(sorted(categories.items())), gates=gates,
                  live_gates_passed=all(gates.values()), release_eligible=False)
    dump(output / "report.json", result)
    return result


def main():
    p = argparse.ArgumentParser()
    p.add_argument("directory", type=Path)
    p.add_argument("--require-pass", action="store_true")
    args = p.parse_args()
    spec, pairs = verify(args.directory)
    report = compare(spec, pairs, args.directory)
    summary = {k: report[k] for k in ("model", "pairs", "counts", "gates", "cost_bound")}
    print(json.dumps(summary, indent=2))
    if args.require_pass and not report["live_gates_passed"]:
        raise SystemExit(1)


if __name__ == "__main__":
    main()
