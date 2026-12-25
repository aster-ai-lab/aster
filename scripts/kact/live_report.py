"""Export only measurements from completed, identity-checked Kimi comparisons.

Never join a smoke sample with the primary sample. Crossovers are journeys
with mixed arms and are kept out of independent success-rate denominators.
The export does not read an ACL, run an agent, or publish anything.
"""
import argparse
from collections import Counter, defaultdict
import csv
import json
import math
from pathlib import Path
import re

import client_report
import feature_report
from candidate import dump
from kimi import SELECTED, MODEL
from live_cli import require
import paired_report as metrics
from qualification import SWAPS, unique
from toolchain import sha


PHASES = ("primary", "features", "switch", "native-tui", "client-tui", "client-desktop", "protocols", "browser")
TIMES = ("wall_ms", "ttft_ms", "visible_ms", "cpu_ms", "peak_rss_bytes", "approvals", "denied", "tools",
         "initialize_ms", "open_ms", "ready_ms", "e2e_ms", "shutdown_ms", "prompt_ms", "input_bytes", "output_bytes")
KEY = re.compile(r"[a-zA-Z0-9_][a-zA-Z0-9_./:-]{0,200}")


def read(path):
    return json.loads(path.read_text(encoding="utf8"), object_pairs_hook=unique)


def safe_name(value):
    require(type(value) is str and KEY.fullmatch(value), "unsafe_measurement_label")
    return value


def numbers(source, keys):
    result = {}
    for field in keys:
        value = source.get(field)
        require(value is None or type(value) in (int,float) and math.isfinite(value) and value >= 0,
                "invalid_measurement")
        result[field] = value
    return result


def write_csv(path, data):
    require(data, "no_measurements")
    with path.open("x", encoding="utf8", newline="") as stream:
        writer = csv.DictWriter(stream, fieldnames=list(data[0]), lineterminator="\n")
        writer.writeheader()
        writer.writerows(data)
    return sha(path)


def verify_identity(arms, spec):
    require(set(arms) == set(spec["arms"]) == {"A","B"} and
            arms["A"]["acp_sha256"] != arms["B"]["acp_sha256"], "invalid_arms")
    for arm, selected in arms.items():
        found = spec["arms"][arm]
        require(found.get("build", found.get("build_id")) == selected["build_id"] and
                found.get("acp_sha256", found.get("binary_sha256", found.get("sha256"))) == selected["acp_sha256"]
                and found.get("client_sha256", selected["client_sha256"]) == selected["client_sha256"],
                "wrong_arm")


def verify_envelope(root, phase, common):
    stage = root/phase
    marker = root/(phase+".inputs.json")
    definition = read(marker)
    result = read(root/(phase+".result.json"))
    require(result["inputs"] == sha(marker) and definition["phase"] == phase and
            definition["schema"] == "aster.k.qualification.v1", "unsealed_phase")
    model = definition["model"]
    require(model["identifier"] == SELECTED and model["id"] == MODEL and
            model["source"] == "~/.aster/config.acl" and model["tls_verification"] is True and
            model["mechanism"] == "live_https_streaming_meter" and model["request_body"] == "unaltered",
            "different_model")
    identity = {k:definition[k] for k in ("arms", "profile", "model")}
    require(not common or common == identity, "mixed_experiments")
    common.update(identity)
    expected = (["sealed.json", "report.json"] if phase in ("primary", "smoke") else
                ["report.json", "capabilities.json"] if phase == "features" else
                [scenario+"/report.json" for scenario in SWAPS] if phase == "switch" else ["report.json"])
    require([r["evidence"] for r in result["records"]] == expected and
            all(r["sha256"] == sha(stage/r["evidence"]) and r["result"] in (0,1) for r in result["records"]) and
            result["commands_succeeded"] is all(r["result"] == 0 for r in result["records"]), "changed_phase")
    return result


def check_bindings(row, *, page, native, reads):
    """Verify one completed tool chain. A retransmission cannot stand in for a result."""
    calls = row["requests"]
    require(calls and all(c["stream"] is True and client_report.digest(c.get("request_sha256"))
                          and client_report.digest(c.get("response_sha256")) and
                          c.get("sent_finish") is True for c in calls)
            and len({c["request_sha256"] for c in calls}) == len(calls)
            and calls[-1]["finish"] == "stop" and all(c["finish"] == "tool_calls" for c in calls[:-1])
            and (not reads or len(calls) > 1), "unbound_protocol_request")
    if not page:
        require(row["transcoded"] is (native and row["protocol"] != "glm"), "wrong_protocol_transform")
        if not native:
            require(not row["transformations"], "unexpected_transform")
            return
    frames = row["transforms" if page else "transformations"]
    keys = (("request_sha256", "editor_sha256", "response_sha256", "displayed_sha256")
            if page else ("upstream_sha256", "native_sha256", "model_reply_sha256", "native_reply_sha256"))
    require(len(calls) == len(frames), "missing_protocol_frame")
    prior = 0
    for frame, call in zip(frames, calls, strict=True):
        require(all(client_report.digest(frame.get(k)) for k in keys) and
                frame[keys[0]] == call["request_sha256"] and frame[keys[2]] == call["response_sha256"] and
                (page or frame["protocol"] == row["protocol"]) and
                all(type(frame.get(k)) is int and frame[k] >= 0 for k in ("results", "calls")) and
                0 <= frame["results"] <= prior and (prior == 0 or frame["results"] > 0) and
                bool(frame["calls"]) == (call["finish"] == "tool_calls"),
                "protocol_trace_mismatch")
        if not page and row["protocol"] == "glm":
            require(frame["upstream_sha256"] == frame["native_sha256"] and
                    frame["model_reply_sha256"] == frame["native_reply_sha256"], "rewritten_glm_payload")
        prior += frame["calls"]


def check_protocols(phase, common, spec, report, rows):
    import kimi
    import paired_tasks
    import provider_browser as browser
    import provider_kimi as native
    import provider_wire as wire

    page = phase == "browser"
    suite = browser.CASES if page else native.CASES
    cases = {t["id"]: t for t in paired_tasks.tasks() if t["id"] in suite}
    methods = (None,) if page else native.PROTOCOLS
    expected = [(method, name, position, arm) for i, method in enumerate(methods)
                for j, name in enumerate(suite)
                for position, arm in enumerate("AB" if (i + j) % 2 == 0 else "BA", 1)]
    require(spec["schema"] == ("aster.k.browser-account.v1" if page else "aster.k.provider-replay.v1")
            and all(s["vendor_verified"] is False and s["latency_eligible"] is False for s in (spec, report))
            and spec["arms"] == {a:c["acp_sha256"] for a, c in common["arms"].items()}
            and spec["tasks"] == list(suite) and spec["tasks_sha256"] == kimi.digest(wire.encoded(cases).encode()),
            "wrong_protocol_setup")
    model = common["model"]
    if page:
        require(spec["alias"] == browser.ALIAS, "wrong_account")
    else:
        model = model | dict(request_body="transcoded_for_native_only", native_protocols=list(native.NATIVE))
        require(spec["protocols"] == list(methods), "incomplete_protocols")
    require(spec["model"] == model and [(r.get("protocol"), r["task"], r["order"], r["arm"])
            for r in rows] == expected and len(rows) == report["total"]
            and all(type(r["passed"]) is bool for r in rows)
            and report["passed"] == sum(r["passed"] for r in rows), "wrong_protocol_schedule")
    ledger = {a:metrics.token_ledger(c for r in rows if r["arm"] == a for c in r["requests"]) for a in "AB"}
    require(report["usage"] == ledger and report["cost"] == metrics.price_envelope(ledger["A"], ledger["B"]),
            "wrong_protocol_totals")
    for r in rows:
        if not r["passed"]:
            continue
        case, calls = cases[r["task"]], r["requests"]
        require(r["confirmed"] and r["matched"] and r["correct"] and r["stop"] == "end_turn" and
                r["exit"] == 0 and not r["approvals"] and not r.get("failure") and not r["errors"] and
                r["answer_sha256"] in {kimi.digest(s.encode()) for s in case["acceptable"]} and
                (not case["files"] or r["read_ok"]) and calls and all(c.get("status") == 200
                and c.get("returned_model") == c.get("model") == MODEL and not c.get("model_changed")
                and not c.get("error") and re.fullmatch("[0-9a-f]{64}", c["request_sha256"]) for c in calls),
                "unverified_protocol_success")
        if page:
            require(r["closed"] and r["correlated"] and r["selected_transport"] == browser.ALIAS and
                    len(calls) == r["pages"] == r["intercepted"], "incomplete_page")
        else:
            require(r["selected_model"] == SELECTED and r["completed"] and r["usage_complete"],
                    "incomplete_generation")
        check_bindings(r, page=page, native=r.get("protocol") in native.NATIVE, reads=bool(case["files"]))


def verified(stage, phase, common):
    if phase in ("primary", "smoke"):
        spec, pairs = metrics.verify(stage)
        rows = [row for pair in pairs for row in pair]
        if phase == "primary":
            require(len(spec["selected"]) == 200 and spec["repeats"] >= 3, "short_primary")
    elif phase == "features":
        spec, rows = feature_report.verified(stage)
    elif phase.startswith("client-"):
        spec, rows = client_report.verified(stage)
        require(len(rows)==400 and phase=="client-"+spec["client"], "short_client")
    else:
        spec = read(stage/"manifest.json")
        report = read(stage/"report.json")
        require(report["manifest"] == sha(stage/"manifest.json") and
                report["trials"] == sha(stage/"trials.jsonl"), "changed_rows")
        rows = [json.loads(line, object_pairs_hook=unique) for line in (stage/"trials.jsonl").read_text().splitlines()]
        if phase in ("protocols", "browser"):
            if phase == "browser":
                inputs = read(stage.parent/"browser.inputs.json")
                require(inputs["checks"]["browser"] == spec["browser"], "wrong_browser")
            check_protocols(phase, common, spec, report, rows)
            return rows
        if phase == "switch":
            require([r["arm"] for r in rows] == ["ABA","BAB"] and spec["scenario"] == stage.name and
                    report["total"] == 2 and report["passed"] == sum(r["ok"] for r in rows), "wrong_crossover")
        else:
            for arm in "AB":
                chosen = [r for r in rows if r["arm"] == arm]
                require(len(chosen) == len(spec["tests"]) == report["arms"][arm]["total"] > 0 and
                        sorted(r["test"] for r in chosen) == sorted(spec["tests"]) and
                        sum(r["passed"] for r in chosen) == report["arms"][arm]["passed"], "wrong_native_cases")
    require(spec["model"] == common["model"], "different_connection")
    verify_identity(common["arms"], spec)
    return rows


def failure_kind(r):
    """Bound the vocabulary. Never copy provider text or exception details into the CSV."""
    if r.get("ok", r.get("passed")):
        return None
    if r.get("timeout"):
        return "timeout"
    if r.get("completed") is False:
        return "incomplete_turn"
    if r.get("correct") is False:
        return "display_difference" if r.get("source_correct") else "incorrect_answer"
    if r.get("test_passed") is False:
        return "test_failure"
    if r.get("failure") in ("missing_title", "session_token_mismatch", "missing_message_source",
                             "wrong_visible_answer", "renderer_error", "wrong_companion", "missing_reply",
                             "host_not_ready", "unavailable", "reload_changed_message", "fact_usage_mismatch"):
        return r["failure"]
    if not r.get("requests"):
        return "no_requests"
    if any(c.get("status") != 200 for c in r["requests"]):
        return "request_failure"
    return "scenario_check"


def point(phase, name, r):
    arm = r["arm"]
    require(arm in (("ABA", "BAB") if phase == "switch" else ("A","B")), "invalid_arm")
    ok = r.get("ok", r.get("passed"))
    calls = r.get("requests", [])
    key = dict(phase=phase, case=safe_name(name), repeat=r.get("repeat", 1), sequence=arm)
    require(type(ok) is bool and type(key["repeat"]) is int and key["repeat"] >= 1, "invalid_verdict")
    requests = []
    for n, c in enumerate(calls):
        sender = c["arm"] if phase == "switch" else arm
        require(sender in ("A", "B") and c.get("model", MODEL) == MODEL and
                not c.get("model_changed") and c.get("returned_model", MODEL) == MODEL, "invalid_model_receipt")
        confirmed = c.get("status") == 200 and c.get("returned_model") == MODEL
        position = c.get("failed_write_at")
        require(position in (None, "body", "headers", "after_usage", "after_finish", "end_chunk"),
                "invalid_write_position")
        require(all(c.get(k) is None or type(c[k]) is bool for k in ("stream", "sent_finish", "sent_usage")),
                "invalid_write_indicator")
        ledger = metrics.token_ledger([c])
        split = not ledger["missing_input"] and not ledger["missing_split"]
        requests.append(dict(**key, arm=sender, request=n+1, stream=c.get("stream"), confirmed=confirmed,
                             uncached_tokens=ledger["measured"]["uncached_input"] if split else None,
                             split_available=split, usage_complete=ledger["complete_totals"],
                             error=safe_name(c["error"]) if c.get("error") else None, failed_write_at=position,
                             sent_finish=c.get("sent_finish"), sent_usage=c.get("sent_usage"),
                             disconnected=bool(c.get("disconnected")), **numbers(c, ("status", "bytes", "first_byte_ms",
                             "headers_ms", "model_ms", "response_bytes", "input_tokens", "cached_tokens",
                             "output_tokens", "reasoning_tokens"))))
    ledger = metrics.token_ledger(calls)
    require(not ok or any(c["confirmed"] for c in requests), "missing_live_receipt")
    span = r.get("wall_ms", r.get("elapsed_ms", r.get("ms")))
    item = {k:r.get(k) for k in TIMES if k not in ("approvals", "denied", "tools", "cpu_ms", "peak_rss_bytes")}
    item["wall_ms"] = span
    processes = r.get("processes") or [r]
    if r.get("processes"):
        item["ttft_ms"] = next((p["ttft_ms"] for p in processes if p.get("ttft_ms") is not None), None)
    for field in ("cpu_ms", "peak_rss_bytes", "approvals", "denied"):
        values = [p.get(field) for p in processes]
        if all(v is not None for v in values):
            item[field] = max(values) if field == "peak_rss_bytes" else sum(values)
    if all(isinstance(p.get("tools"),list) for p in processes):
        item["tools"] = sum(len(p["tools"]) for p in processes)
    flags = {k:r.get(k) for k in ("completed", "correct", "source_correct", "source_matches_display",
                                  "rendered_as_list", "child_verified", "read_ok", "reload")}
    require(all(v is None or type(v) is bool for v in flags.values()), "invalid_observation")
    trial = dict(**key, passed=ok, **flags, failure_kind=failure_kind(r),
                 receipts=len(calls), confirmed=sum(c["confirmed"] for c in requests),
                 **numbers(item, TIMES), **ledger["measured"], unsplit_input=ledger["unsplit_input"],
                 missing_input=ledger["missing_input"], missing_output=ledger["missing_output"],
                 missing_split=ledger["missing_split"], usage_complete=ledger["complete_totals"],
                 observed_tokens=ledger["observed_tokens"])
    return trial, requests


def conservative_cost(a, b):
    """A missing A charge cannot increase B/A. Missing B has no finite cap.

    This auxiliary bound never replaces the two complete ledgers required by
    the original qualification gates. Missing A usage is still counted as
    missing. Its measured class totals are lower bounds on the true amounts.
    """
    if not b["complete_totals"]:
        return dict(status="candidate_missing", upper_B_over_A=None)
    high = dict(b["measured"])
    for key in ("uncached_input", "cached_input"):
        high[key] += b["unsplit_input"]
    bound = metrics.cost_bound(dict(counted=a["measured"], missing_requests=0),
                               dict(counted=high, missing_requests=0))
    return bound | dict(baseline_is_lower_bound=not a["complete_totals"] or bool(a["unsplit_input"]),
                        candidate_split_uncertain=bool(b["unsplit_input"]), gate_eligible=False)


def summary(phase, trials, requests):
    paired = defaultdict(dict)
    crossover = phase == "switch"
    for item in trials:
        outcome = paired[item["case"], item["repeat"]]
        require(item["sequence"] not in outcome, "duplicate_pair")
        outcome[item["sequence"]] = item
    expected = ("ABA","BAB") if crossover else ("A","B")
    require(paired and all(set(obs) == set(expected) for obs in paired.values()), "missing_pair")
    counts = Counter()
    for outcome in paired.values():
        left, right = (outcome[key]["passed"] for key in expected)
        counts["both_pass" if left and right else expected[0]+"_only" if left else
               expected[1]+"_only" if right else "both_fail"] += 1
    arms = {}
    for arm in expected:
        batch = [t for t in trials if t["sequence"] == arm]
        failed = [r["case"]+"#"+str(r["repeat"]) for r in batch if not r["passed"]]
        arms[arm] = dict(n=len(batch), passed=len(batch)-len(failed), failed=failed,
                         failure_kinds=Counter(t["failure_kind"] for t in batch if t["failure_kind"]),
                         first=sum(t.get("position")==1 for t in batch),
                         source_observed=sum(t["source_correct"] is not None for t in batch),
                         source_correct=sum(t["source_correct"] is True for t in batch),
                         confirmed=sum(t["confirmed"] for t in batch),
                         no_receipts=sum(not r["receipts"] for r in batch),
                         metrics={key:metrics.distribution(r[key] for r in batch) for key in TIMES})
    writes = {arm:Counter(c["failed_write_at"] or "unspecified" for c in requests
                          if c["arm"] == arm and c["disconnected"]) for arm in "AB"}
    left, right = expected
    deltas = {field:metrics.distribution(pair[right][field] - pair[left][field] for pair in paired.values()
              if pair[right][field] is not None and pair[left][field] is not None)
              for field in TIMES}
    usage = {arm:metrics.token_ledger(c for c in requests if c["arm"] == arm) for arm in "AB"}
    status = {arm:Counter("missing" if r["status"] is None else str(r["status"])
                          for r in requests if r["arm"]==arm) for arm in "AB"}
    return dict(pairs=len(paired), counts=counts, results=arms, http=status, usage=usage, failed_writes=writes,
                paired_difference=dict(subtract=left, from_arm=right, metrics=deltas),
                conservative_cost=conservative_cost(usage["A"], usage["B"]),
                price_envelope=metrics.price_envelope(usage["A"], usage["B"]))


def export(root, out, phases):
    require(phases and set(phases) <= set(PHASES) | {"smoke"} and len(phases)==len(set(phases))
            and not {"smoke", "primary"} <= set(phases), "invalid_phase_selection")
    common, groups, seals = {}, {}, {}
    trials, requests = [], []
    for phase in phases:
        result = verify_envelope(root, phase, common)
        folder = root/phase
        items, calls = [], []
        locations = [folder/s for s in SWAPS] if phase == "switch" else [folder]
        for directory in locations:
            rows = verified(directory, phase, common)
            for index, row in enumerate(rows):
                name = row.get("task", row.get("test", row.get("case", directory.name)))
                if phase == "protocols":
                    name = row["protocol"] + "/" + name
                trial, charges = point(phase, name, row)
                # The independent primary verifier restores A,B order within each pair.
                # Other verifiers keep the observed order, including the two crossovers.
                trial["position"] = row["order"] + 1 if phase in ("primary", "smoke") else index % 2 + 1
                items.append(trial)
                calls.extend(charges)
            for target in ["manifest.json","trials.jsonl","report.json"]:
                path = directory/target
                seals[path.relative_to(root).as_posix()] = sha(path)
        groups[phase] = summary(phase, items, calls)
        groups[phase]["commands_succeeded"] = result["commands_succeeded"]
        if phase in ("browser", "protocols"):
            groups[phase].update(vendor_verified=False, latency_eligible=False,
                                 transport="isolated_cdp" if phase == "browser" else "native_protocol_to_kimi")
        if phase in ("primary", "smoke"):
            original = read(folder/"report.json")
            for arm in "AB":
                require(groups[phase]["usage"][arm] == original[arm]["token_ledger"], "inconsistent_ledger")
            for key in ("gates", "task_paired_effect", "cost_bound", "B_over_A", "live_gates_passed",
                        "categories", "paired_B_minus_A"):
                groups[phase][key] = original[key]
            groups[phase]["throughput"] = {a:{k:original[a][k] for k in (
                "throughput_completed_per_s", "throughput_correct_per_s", "completed", "transport_failures",
                "wrong_completed", "total_cpu_ms", "receipt_checks")} for a in "AB"}
        if phase in ("client-tui", "client-desktop"):
            original = read(folder/"report.json")
            for key in ("paired_success", "paired_visible_ms_B_minus_A", "min_cases", "enough_cases"):
                groups[phase][key] = original[key]
        for suffix in ("inputs", "result"):
            name = phase+"."+suffix+".json"
            seals[name] = sha(root/name)
        trials.extend(items)
        requests.extend(calls)
    # Bind the redacted export to its measured sources, even when a gate failed.
    require(all(sha(root/name) == pin for name,pin in seals.items()), "measurement_changed")
    out.mkdir(parents=True, mode=0o700)
    exports = {name:write_csv(out/name, values) for name,values in
               [("trials.csv", trials), ("requests.csv", requests)]}
    data = dict(schema="aster.k.live-evidence.v1", model=SELECTED,
                arms=common["arms"], input_sha256=seals, exports=exports, phases=groups,
                full_phase_set=set(phases)==set(PHASES), release_eligible=False)
    dump(out/"metrics.json", data)
    for phase,m in groups.items():
        print(phase, m["pairs"], dict(m["counts"]), m["price_envelope"]["status"])
    return data


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--run", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--phases", nargs="+", choices=(*PHASES, "smoke"), default=PHASES)
    options = parser.parse_args()
    export(options.run.resolve(), options.out.resolve(), options.phases)
