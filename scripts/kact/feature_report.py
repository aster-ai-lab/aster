"""Check sealed Kimi capability trials, including failures, without loading the user's ACL."""
import argparse
import csv
import json
import math
import re
from collections import Counter
from pathlib import Path

from candidate import dump
from kimi import MODEL, SELECTED
from paired_report import cost_bound, distribution, price_envelope, ratio, token_ledger, units
from toolchain import sha


def require(condition, message):
    if not condition:
        raise ValueError(message)


def verify_persisted_usage(observed, calls):
    ledger = token_ledger(calls)
    require(ledger["complete_totals"], "incomplete_session_receipts")
    require(isinstance(observed, dict) and all(type(observed.get(key)) is int
            for key in ("prompt_tokens", "completion_tokens", "total_tokens")), "invalid_session_usage")
    require(observed["prompt_tokens"] == sum(c["input_tokens"] for c in calls) and
            observed["completion_tokens"] == ledger["measured"]["output"] and
            observed["total_tokens"] == ledger["observed_tokens"], "session_token_mismatch")
    read = observed.get("cache_read_tokens")
    require((read is None and not any("cached_tokens" in c for c in calls)) or
            (type(read) is int and read == ledger["measured"]["cached_input"]), "session_cache_mismatch")


def browser_observation(manifest, row):
    case = row["case"]
    engine = case.removeprefix("web_engine_")
    require(case.startswith("web_engine_") and engine in {"g", "baidu", "bing_browser", "brave_browser"},
            "Unexpected browser case")
    require(all(re.fullmatch("[a-f0-9]{64}", manifest.get(k, "")) for k in ("browser_sha256", "archive_sha256"))
            and row.get("browser_sha256") == manifest["browser_sha256"], "Changed browser identity")
    processes = row["processes"]
    proc = processes[0] if len(processes) == 1 else {}
    engines = proc.get("search_engines", [])
    outcome = engines[0] if len(engines) == 1 else {}
    approvals = proc.get("approvals_selected", [])
    if row["ok"]:
        args = proc.get("search_arguments", [])
        require(len(args) == 1 and args[0].get("object") is True and args[0].get("changes") == []
                and args[0].get("missing") == [], "Browser argument mismatch")
        legacy = "browser_consent" not in manifest
        require(legacy or manifest["browser_consent"] == "explicit_host_no_download", "Unknown browser consent")
        require(approvals == (["allow-once"] if legacy and row["arm"] == "B" else []), "Browser consent mismatch")
        require([(t["name"], t["status"]) for t in proc.get("tools", [])] == [("web_search", "completed")]
                and proc.get("search_observed") is True and proc.get("selected_model") == SELECTED
                and outcome.get("shortcut") == engine and outcome.get("kind") == "success"
                and type(outcome.get("count")) is int and outcome["count"] > 0, "Missing browser search result")
    return dict(case=case, arm=row["arm"], approved_once=approvals == ["allow-once"],
                matched=outcome.get("shortcut") == engine, success=outcome.get("kind") == "success",
                result_count=outcome.get("count") if type(outcome.get("count")) is int else None,
                observed_url=proc.get("search_observed") is True)


def verified(directory):
    seal = json.loads((directory / "report.json").read_text())
    for key, name in [("manifest", "manifest.json"), ("trials", "trials.jsonl")]:
        require(seal[key] == sha(directory / name), f"Changed {name}")
    manifest = json.loads((directory / "manifest.json").read_text())
    model = manifest["model"]
    require(manifest["schema"] == "aster.k.live-features.v1" and model["identifier"] == SELECTED
            and model["id"] == MODEL and model["provider"] == SELECTED.split("/")[0]
            and model["mechanism"] == "live_https_streaming_meter" and model["request_body"] == "unaltered"
            and model["source"] == "~/.aster/config.acl" and model["tls_verification"] is True
            and re.fullmatch("[a-f0-9]{64}", model["endpoint_sha256"]), "Unverified model or meter")
    cases = manifest["cases"]
    arms = manifest["arms"]
    require(cases and len(cases) == len(set(cases)) and set(arms) == {"A", "B"}
            and arms["A"]["sha256"] != arms["B"]["sha256"], "Invalid capability comparison")
    with (directory / "trials.jsonl").open() as stream:
        rows = [json.loads(line) for line in stream]
    order = [(case, arm) for i, case in enumerate(cases) for arm in ("BA" if i % 2 else "AB")]
    require(order == [(r["case"], r["arm"]) for r in rows], "Unexpected case or execution order")
    for arm in arms:
        failed = [r["case"] for r in rows if r["arm"] == arm and not r["ok"]]
        require(seal["arms"][arm] == dict(tested=len(cases), passed=len(cases)-len(failed), failures=failed),
                "Failure list differs from sealed trials")
    for row in rows:
        calls = row["requests"]
        require(type(row["ok"]) is bool and not (row.get("failure") and row["ok"]), "Contradictory status")
        require(row["cost_classes"] == units(calls), "Token ledger mismatch")
        require(len(calls) <= manifest["requests_per_trial"], "Exceeded request limit")
        token_ledger(calls)
        for proc in row["processes"]:
            require(proc.get("selected_model") in (None, SELECTED), "Wrong ACP model")
        for call in calls:
            require(call.get("model") in (None, MODEL) and call.get("returned_model") in (None, MODEL)
                    and not call.get("model_changed"), "Wrong provider model")
            if call.get("status") == 200:
                require(call.get("model") == MODEL and re.fullmatch("[a-f0-9]{64}", call["request_sha256"]),
                        "Unverified request")
        if row["ok"]:
            if row["case"] in manifest.get("session_meter_checks", []):
                verify_persisted_usage(row.get("persisted_usage"), calls)
            require(any(r.get("status") == 200 and r.get("returned_model") == MODEL for r in calls),
                    "Passing scenario lacks a live response from the selected model")
    return manifest, rows


def measurement(row):
    ps = row["processes"]
    calls = row["requests"]
    tools = [t for process in ps for t in process.get("tools", [])]
    turns = [t for process in ps for t in process.get("turns", []) if t.get("live")]
    ledger = token_ledger(calls)
    measured = dict(ms=row["ms"], processes=len(ps), calls=len(calls), confirmed_responses=sum(
        c.get("status") == 200 and c.get("returned_model") == MODEL for c in calls),
        bad_http=sum(c.get("status") != 200 for c in calls), stream_calls=sum(bool(c.get("stream")) for c in calls),
        live_turns=len(turns), tools=len(tools), completed_tools=sum(t["status"] == "completed" for t in tools),
        failed_tools=sum(t["status"] == "failed" for t in tools), **ledger["measured"],
        unsplit_input=ledger["unsplit_input"], observed_tokens=ledger["observed_tokens"],
        missing_input=ledger["missing_input"], missing_output=ledger["missing_output"])
    for key in ("cpu_ms", "cpu_user_ms", "cpu_system_ms", "peak_rss_bytes", "input_bytes", "output_bytes",
                "approvals", "denied", "shutdown_ms", "voluntary_switches", "involuntary_switches", "ttft_ms"):
        values = [p[key] for p in ps if p.get(key) is not None]
        if key == "ttft_ms":
            measured[key] = values[0] if values else None
        else:
            aggregate = max if key == "peak_rss_bytes" else sum
            measured[key] = aggregate(values) if values and len(values) == len(ps) else None
    for key, value in measured.items():
        require(value is None or type(value) in (float, int) and math.isfinite(value) and value >= 0,
                f"Invalid measurement {key}")
    return measured


def summarize(rows):
    calls = [c for row in rows for c in row["requests"]]
    passed = sum(row["ok"] for row in rows)
    tools = [t for r in rows for p in r["processes"] for t in p.get("tools", [])]
    observations = [measurement(row) for row in rows]
    return dict(n=len(rows), passed=passed, pass_rate=passed / len(rows),
                session_meter_checks=sum("persisted_usage" in r and r["ok"] for r in rows),
                failures={r["case"]: r.get("failure", "unknown") for r in rows if not r["ok"]},
                http=Counter(str(c.get("status")) for c in calls), calls=len(calls),
                confirmed_calls=sum(m["confirmed_responses"] for m in observations),
                cache_splits=sum("cached_tokens" in c for c in calls), token_ledger=token_ledger(calls),
                strict_usage=units(calls), metered_stream=token_ledger(c for c in calls if c.get("stream")),
                metered_auxiliary=token_ledger(c for c in calls if not c.get("stream")),
                tools=Counter(t["name"] for t in tools), tool_states=Counter(t["status"] for t in tools),
                successful_cases_per_second=ratio(1000*passed, sum(x["ms"] for x in rows)),
                per_case={k: distribution(x[k] for x in observations) for k in observations[0]},
                per_request={k: distribution(c.get(k) for c in calls) for k in
                             ("first_byte_ms", "headers_ms", "model_ms", "bytes", "response_bytes")})


def compare(directory, out):
    manifest, rows = verified(directory)
    result = {arm: summarize([r for r in rows if r["arm"] == arm]) for arm in "AB"}
    a, b = result["A"], result["B"]
    out.mkdir(exist_ok=True, parents=True)
    keys = list(measurement(rows[0]))
    counts = Counter()
    differences = {k: [] for k in keys}
    approval_mismatches = []
    mismatched_tools = []
    with (out / "capabilities.csv").open("w", newline="") as f:
        writer = csv.writer(f)
        writer.writerow(["case", "first", "outcome"] + [arm + "_" + k for arm in "AB"
                                                         for k in ["ok", "failure", *keys]])
        for i in range(0, len(rows), 2):
            x, y = sorted(rows[i:i+2], key=lambda r: r["arm"])
            status = ("both_pass" if x["ok"] and y["ok"] else "A_only" if x["ok"] else "B_only" if y["ok"]
                      else "both_fail")
            counts[status] += 1
            values = [measurement(r) for r in (x, y)]
            writer.writerow([x["case"], rows[i]["arm"], status] +
                            [v for r, m in zip((x, y), values) for v in (r["ok"], r.get("failure"), *m.values())])
            for k in keys:
                left, right = (m[k] for m in values)
                if left is not None and right is not None:
                    differences[k].append(right - left)
            if any(values[0][k] != values[1][k] for k in ("approvals", "denied")):
                approval_mismatches.append(x["case"])
            def trace(r):
                return Counter((t["name"], t["status"]) for p in r["processes"] for t in p.get("tools", []))
            if trace(x) != trace(y):
                mismatched_tools.append(x["case"])
    with (out / "requests.csv").open("w", newline="") as f:
        writer = csv.writer(f)
        fields = ["request_sha256", "model", "returned_model", "stream", "status", "finish", "has_prompt",
                  "model_ms", "headers_ms", "first_byte_ms", "bytes", "response_bytes", "input_tokens",
                  "cached_tokens", "output_tokens", "reasoning_tokens", "disconnected"]
        writer.writerow(["case", "arm", "call", *fields])
        for row in rows:
            for index, c in enumerate(row["requests"]):
                writer.writerow([row["case"], row["arm"], index, *(c.get(k) for k in fields)])
    result.update(schema="aster.k.capability-compare.v1", model=SELECTED, arms=manifest["arms"],
                  input_seal=sha(directory / "report.json"), cases=len(manifest["cases"]), counts=counts,
                  suite_sha256=manifest["suite_sha256"], meter_sha256=manifest["meter_sha256"],
                  differing_approvals=approval_mismatches, differing_tool_multiset=mismatched_tools,
                  paired_B_minus_A={k: distribution(v) for k, v in differences.items()},
                  strict_cost_bound=cost_bound(a["strict_usage"], b["strict_usage"]),
                  relative_price_envelope=price_envelope(a["token_ledger"], b["token_ledger"]),
                  artifacts={name: sha(out / name) for name in ("capabilities.csv", "requests.csv")},
                  release_eligible=False)
    if "search_cascade" in manifest:
        import search_cascade
        require(sha(Path(search_cascade.__file__)) == manifest["search_cascade"]
                and all(row["browser_sha256"] == manifest["browser_sha256"] for row in rows)
                and manifest["browser_consent"] == "explicit_host_no_download", "Changed cascade inputs")
        result["search_cascade"] = dict(sha256=manifest["search_cascade"], browser=manifest["browser_sha256"],
                                        archive=manifest["archive_sha256"],
                                        trials=[search_cascade.observe(row) for row in rows])
    elif "browser_sha256" in manifest:
        result["browser"] = dict(sha256=manifest["browser_sha256"], archive_sha256=manifest["archive_sha256"],
                                 trials=[browser_observation(manifest, row) for row in rows])
        if "browser_consent" in manifest:
            result["browser"]["consent"] = manifest["browser_consent"]
    if "search_weights" in manifest:
        import search_weights
        require(sha(Path(search_weights.__file__)) == manifest["search_weights"], "Changed weight fixtures")
        result["search_weights"] = dict(sha256=manifest["search_weights"],
                                        trials=[search_weights.observe(row) for row in rows])
        if manifest.get("first_result"):
            result["search_weights"]["first_result"] = True
            for receipt, row in zip(result["search_weights"]["trials"], rows, strict=True):
                proc = row["processes"][0] if len(row["processes"]) == 1 else {}
                receipt.update(first_url_sha256=proc.get("first_url_sha256"), reply_url_sha256=proc.get("reply_url_sha256"))
                if row["ok"]:
                    require(re.fullmatch("[a-f0-9]{64}", receipt["first_url_sha256"] or "")
                            and receipt["first_url_sha256"] == receipt["reply_url_sha256"], "Wrong first URL")
    if "search_access" in manifest:
        import search_access
        import search_settings
        require(sha(Path(search_access.__file__)) == manifest["search_access"]
                and sha(Path(search_settings.__file__)) == manifest["sources"]["search_settings.py"],
                "Changed search access fixtures")
        result["search_access"] = dict(sha256=manifest["search_access"],
                                       trials=[search_access.observe(row) for row in rows])
    if "search_settings" in manifest:
        import search_settings
        require(sha(Path(search_settings.__file__)) == manifest["search_settings"], "Changed search settings")
        result["search_settings"] = dict(sha256=manifest["search_settings"],
                                         trials=[search_settings.observe(row) for row in rows])
    dump(out / "capabilities.json", result)
    return result


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("directory", type=Path)
    parser.add_argument("--out", type=Path)
    args = parser.parse_args()
    result = compare(args.directory, args.out or args.directory)
    print(json.dumps({k: result[k] for k in ("cases", "counts", "relative_price_envelope", "differing_approvals")}))
