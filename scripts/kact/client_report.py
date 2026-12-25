"""Validate paired client evidence and export bounded, non-monetary metrics."""
import argparse
from collections import Counter
import csv
import json
import math
from pathlib import Path
import re

import kimi
from candidate import dump
from client_trials import cases, schedule
from live_cli import answer_digests, require
from paired_report import distribution, price_envelope, task_bootstrap, token_ledger, units
from paired_tasks import fingerprint
from toolchain import sha


def digest(value):
    return isinstance(value, str) and re.fullmatch("[0-9a-f]{64}", value) is not None


def check_live_manifest(spec):
    model = spec["model"]
    require(model["identifier"] == kimi.SELECTED and model["id"] == kimi.MODEL and
            model["provider"] == kimi.PROVIDER and model["source"] == "~/.aster/config.acl" and
            model["mechanism"] == "live_https_streaming_meter" and model["request_body"] == "unaltered"
            and model["tls_verification"] is True and digest(model["endpoint_sha256"]), "invalid_model")
    require(spec["client"] in ("tui", "desktop") and spec["release_eligible"] is False and
            set(spec["arms"]) == {"A", "B"} and
            all(digest(c["acp_sha256"]) and c["build_id"] for c in spec["arms"].values()) and
            spec["arms"]["A"]["acp_sha256"] != spec["arms"]["B"]["acp_sha256"], "invalid_companions")
    needed = {"client_trials.py", "paired_tasks.py", "paired_run.py", "paired_report.py",
              "kimi.py", "live_cli.py", "live_" + spec["client"] + ".py"}
    require(needed <= spec["runner"].keys() and all(digest(d) for d in spec["runner"].values()), "invalid_runner")
    if spec["client"] == "tui":
        require(all(digest(c["client_sha256"]) for c in spec["arms"].values()) and
                digest(spec["setup"]["viewport"]) and digest(spec["setup"]["viewport_source"]), "invalid_tui_setup")
    else:
        require(digest(spec["setup"]["host"]) and spec["setup"]["chromium"] and
                spec["setup"]["native_tauri"] is False, "invalid_desktop_setup")


def verify_source(row, task):
    """Grade the message and the rendered text independently, including failures."""
    if "source_sha256" not in row:
        require(not row["ok"] and "source_correct" not in row and "source_matches_display" not in row,
                "no_source_receipt")
        return
    columns = ("source_sha256", "source_compact_sha256", "source_raw_sha256",
               "answer_sha256", "compact_sha256", "rendered_sha256")
    require(all(digest(row.get(k)) for k in columns) and
            type(row.get("rendered_as_list")) is bool and
            row.get("source_matches_display") is (row["source_raw_sha256"] == row["rendered_sha256"]),
            "invalid_source_receipt")
    compact = task["category"] == "complexity"
    key = "compact_sha256" if compact else "answer_sha256"
    answers = {answer_digests(text)[key] for text in task["acceptable"]}
    read = not task["files"] or row["tool_kind"].get("read", 0) > 0
    raw = row["source_compact_sha256" if compact else "source_sha256"]
    require(row.get("source_correct") is (read and raw in answers) and
            row.get("correct") is (read and row[key] in answers) and
            (not row["source_matches_display"] or (row["source_sha256"] == row["answer_sha256"] and
             row["source_compact_sha256"] == row["compact_sha256"])), "wrong_source_grade")


def verified(root):
    manifest = root / "manifest.json"
    raw = root / "trials.jsonl"
    seal = json.loads((root / "sealed.json").read_text())
    require(seal["manifest"] == sha(manifest) and seal["trials"] == sha(raw), "unsealed_client_data")
    spec = json.loads(manifest.read_text())
    require((spec["schema"] in ("aster.k.paired-client.v1", "aster.k.paired-client.v2") or
            (spec["schema"] == "aster.k.paired-client.v3" and spec["client"] == "desktop")) and
            spec["dataset"] == fingerprint(), "invalid_client_manifest")
    check_live_manifest(spec)
    suite = cases(spec["selected"])
    by_id = {t["id"]: t for t in suite}
    rows = [json.loads(line) for line in raw.read_text().splitlines()]
    require(len(rows) == seal["count"] == spec["expected_rows"] == 2 * len(suite), "incomplete_client_matrix")
    for r, expected in zip(rows, schedule(suite, spec["seed"]), strict=True):
        require(all(r[k] == v for k, v in expected.items()), "mismatched_pair")
        require(type(r["ok"]) is bool and (r["ok"] or r.get("failure")), "missing_verdict")
        requests = r.get("requests", [])
        require(all(x["model"] == kimi.MODEL and not x.get("model_changed") and
                    x.get("returned_model", kimi.MODEL) == kimi.MODEL for x in requests), "wrong_model")
        require(all(type(x["stream"]) is bool and digest(x["request_sha256"]) for x in requests), "invalid_request")
        token_ledger(requests)
        if requests or "cost_classes" in r:
            require(r["cost_classes"] == units(requests), "cost_class_mismatch")
        if spec["schema"] == "aster.k.paired-client.v3":
            verify_source(r, by_id[r["task"]])
        if not r["ok"]:
            continue
        streams = [x for x in requests if x["stream"] and x.get("status") == 200]
        require(any(x.get("has_prompt") for x in streams) and streams[-1].get("finish") == "stop" and
                all(x.get("returned_model") == kimi.MODEL for x in streams), "missing_live_stream")
        t = by_id[r["task"]]
        key = "compact_sha256" if t["category"] == "complexity" else "answer_sha256"
        require(r[key] in {answer_digests(text)[key] for text in t["acceptable"]} and r["correct"] is True and
                r["child_verified"] is True and digest(r["rendered_sha256"]) and
                r["requires_read"] is bool(t["files"]) and "failure" not in r and
                r["http_failures"] == sum(x.get("status") != 200 for x in requests) and
                all(type(r[k]) in (int, float) and math.isfinite(r[k]) for k in ("visible_ms", "elapsed_ms")) and
                0 < r["visible_ms"] <= r["elapsed_ms"], "unverified_client_pass")
        if spec["client"] == "tui":
            require(r["exit"] == 0 and r["terminal_bytes"] > 0 and
                    [r["rows"], r["columns"]] == spec["setup"]["size"] and
                    bool(r["read_sources"]) == bool(t["files"]), "unverified_tui")
            if spec["schema"] == "aster.k.paired-client.v2":
                require(r.get("fact_prompt_tokens") == [x.get("input_tokens") for x in streams] and
                        all(type(n) is int and n > 0 for n in r["fact_prompt_tokens"]), "fact_usage_mismatch")
        else:
            require(r["reload"] is True and r["loaded"] is True and r["events"]["thread.completed"] == 1 and
                    r["methods"]["threads.start"] == 1 and r["methods"]["threads.open"] >= 2 and
                    not (r["rpc_errors"] or r["frame_errors"] or r["page_errors"]) and
                    (not t["files"] or r["tool_kind"].get("read", 0) > 0), "unverified_desktop")
    return spec, rows


def summarize(rows):
    calls = [x for row in rows for x in row.get("requests", [])]
    measured = sum(row["ok"] for row in rows)
    valid = sum(bool(row.get("child_verified")) for row in rows)
    sourced = [r for r in rows if "source_sha256" in r]
    return dict(n=len(rows), passed=measured, rate=measured / len(rows), child_verified=valid,
                source_observed=len(sourced), source_correct=sum(r["source_correct"] for r in sourced),
                visible_correct=sum(r["correct"] for r in sourced),
                display_changed=sum(not r["source_matches_display"] for r in sourced),
                only_source_correct=[r["task"] for r in sourced if r["source_correct"] and not r["correct"]],
                only_display_correct=[r["task"] for r in sourced if not r["source_correct"] and r["correct"]],
                failed={r["task"]: r["failure"] for r in rows if not r["ok"]},
                provider_status=Counter(str(x.get("status", "missing")) for x in calls),
                confirmed=sum(x.get("returned_model") == kimi.MODEL and x.get("status") == 200 for x in calls),
                disconnected=sum(bool(c.get("disconnected")) for c in calls),
                all_usage=token_ledger(calls), stream_usage=token_ledger(x for x in calls if x["stream"]),
                auxiliary_usage=token_ledger(x for x in calls if not x["stream"]),
                no_request_rows=sum(not r.get("requests") for r in rows),
                metrics={key: distribution(r.get(key) for r in rows) for key in
                         ("visible_ms", "elapsed_ms", "terminal_bytes", "page_errors", "rpc_errors", "frame_errors",
                          "sequences", "read_sources")},
                request_metrics={key: distribution(r.get(key) for r in calls) for key in
                                 ("first_byte_ms", "headers_ms", "model_ms", "bytes", "response_bytes")})


def analyze(root):
    spec, rows = verified(root)
    arms = {a: summarize([r for r in rows if r["arm"] == a]) for a in "AB"}
    by_task = {r["task"]: {} for r in rows}
    for r in rows:
        by_task[r["task"]][r["arm"]] = r
    delta, visible = {}, []
    outcomes = Counter()
    with (root / "metrics.csv").open("w", newline="", encoding="utf-8") as stream:
        keys = ["task", "category", "arm", "position", "ok", "failure", "child_verified", "visible_ms", "elapsed_ms",
                "source_correct", "correct", "source_matches_display", "rendered_as_list"]
        fields = keys + ["calls", "uncached_input", "cached_input", "output", "unsplit_input",
                         "missing_input", "missing_output", "missing_split", "observed_tokens"]
        writer = csv.DictWriter(stream, fieldnames=fields)
        writer.writeheader()
        for r in rows:
            usage = token_ledger(r.get("requests", []))
            writer.writerow({k: r.get(k) for k in keys} | {k: usage.get(k) for k in fields if k not in keys}
                            | usage["measured"])
    for name, pair in by_task.items():
        a, b = pair["A"], pair["B"]
        outcomes["both" if a["ok"] and b["ok"] else "only_A" if a["ok"] else "only_B" if b["ok"] else "neither"] += 1
        delta[name] = [int(b["ok"]) - int(a["ok"])]
        if a.get("visible_ms") and b.get("visible_ms"):
            visible.append(b["visible_ms"] - a["visible_ms"])
    cost = {k: price_envelope(arms["A"][k], arms["B"][k])
            for k in ("all_usage", "stream_usage", "auxiliary_usage")}
    minimum = 200 if spec["client"] == "tui" else 150
    report = dict(schema="aster.k.client-compare.v1", source=sha(root / "sealed.json"), client=spec["client"],
                  model=kimi.SELECTED, metrics=arms, cost=cost, paired_counts=outcomes,
                  tasks=len(delta), min_cases=minimum, enough_cases=len(delta) >= minimum,
                  paired_success=task_bootstrap(delta, spec["seed"]), paired_visible_ms_B_minus_A=distribution(visible),
                  release_eligible=False, csv=sha(root / "metrics.csv"))
    dump(root / "report.json", report)
    return report


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("run", type=Path)
    args = parser.parse_args()
    result = analyze(args.run)
    print(result["client"], result["tasks"], result["paired_counts"], result["cost"]["all_usage"]["status"])
