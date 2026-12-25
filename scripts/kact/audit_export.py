"""Recalculate aggregate counts, costs and paired effects from redacted CSVs.

This is a readback check. Establishing provenance still needs the frozen raw
files on the measuring host and the trial-specific verifiers in live_report.
"""
import argparse
from collections import defaultdict
import csv
import json
import math
from pathlib import Path

from live_report import PHASES, SELECTED, TIMES, read, require, safe_name, sha, summary
from paired_report import task_bootstrap, token_ledger

KEY = ("phase", "case", "repeat", "sequence")
TEXT = {"phase", "case", "sequence", "arm", "failure_kind", "error", "failed_write_at"}
BOOL = {"passed", "completed", "correct", "source_correct", "source_matches_display", "rendered_as_list",
        "child_verified", "read_ok", "reload", "usage_complete", "stream", "split_available", "disconnected",
        "sent_finish", "sent_usage"}
TRIAL = {*KEY, *TIMES, "position", "failure_kind", "confirmed", "receipts", "uncached_input", "cached_input",
         "output", "unsplit_input", "missing_input", "missing_output", "missing_split", "observed_tokens",
         "passed", "completed", "correct", "source_correct", "source_matches_display", "rendered_as_list",
         "child_verified", "read_ok", "reload", "usage_complete"}
CALL = {*KEY, "arm", "request", "stream", "confirmed", "uncached_tokens", "split_available", "usage_complete",
        "error", "failed_write_at", "sent_finish", "sent_usage", "disconnected", "status", "bytes",
        "first_byte_ms", "headers_ms", "model_ms", "response_bytes", "input_tokens", "cached_tokens",
        "output_tokens", "reasoning_tokens"}


def field(name, value, request):
    require(value is not None, "short_csv_record")
    if not value:
        return None
    if name in TEXT:
        return safe_name(value)
    if name in BOOL or (request and name == "confirmed"):
        require(value in ("True", "False"), "non_boolean")
        return value == "True"
    number = json.loads(value)
    require(type(number) is int or (name.endswith("_ms") and type(number) is float), "unexpected_csv_value")
    require(math.isfinite(number) and number >= 0, "invalid_csv_number")
    return number


def records(path, expected, columns):
    require(not path.is_symlink() and sha(path) == expected, "changed_csv")
    with path.open(encoding="utf8", newline="") as stream:
        reader = csv.DictReader(stream, strict=True)
        require(reader.fieldnames and len(reader.fieldnames) == len(columns)
                and set(reader.fieldnames) == columns, "wrong_csv_header")
        for raw in reader:
            require(None not in raw, "extra_csv_field")
            row = {k: field(k, v, columns == CALL) for k, v in raw.items()}
            require(all(row[k] for k in KEY), "missing_pair_key")
            yield tuple(row[k] for k in KEY), row
    require(sha(path) == expected, "changed_csv")


def reconcile(row, calls):
    require(type(row["passed"]) is bool and bool(row["failure_kind"]) != row["passed"]
            and row["position"] in (1, 2), "invalid_verdict")
    for index, call in enumerate(calls, 1):
        require(call["arm"] in ("A","B") and (row["phase"] == "switch" or call["arm"] == row["sequence"])
                and call["request"] == index and type(call["confirmed"]) is bool
                and (not call["confirmed"] or call["status"] == 200), "invalid_receipt")
        single = token_ledger([call])
        split = not single["missing_input"] and not single["missing_split"]
        require(call["usage_complete"] is single["complete_totals"] and call["split_available"] is split and
                call["uncached_tokens"] == (single["measured"]["uncached_input"] if split else None),
                "changed_request_usage")
    ledger = token_ledger(calls)
    require(row["receipts"] == len(calls) and row["confirmed"] == sum(c["confirmed"] for c in calls)
            and (not row["passed"] or row["confirmed"]) and row["usage_complete"] is ledger["complete_totals"]
            and all(row[k] == v for k,v in ledger["measured"].items())
            and all(row[k] == ledger[k] for k in ("unsplit_input", "missing_input", "missing_output",
                                                  "missing_split", "observed_tokens")), "changed_trial_usage")


def audit(folder):
    report = read(folder/"metrics.json")
    phases = set(report["phases"])
    require(report["schema"] == "aster.k.live-evidence.v1" and report["model"] == SELECTED
            and report["release_eligible"] is False and phases and phases <= set(PHASES) | {"smoke"}
            and not {"primary", "smoke"} <= phases and report["full_phase_set"] is (phases == set(PHASES))
            and set(report["exports"]) == {"requests.csv", "trials.csv"}, "invalid_export")
    require(set(report["arms"]) == {"A", "B"} and
            len({arm["acp_sha256"] for arm in report["arms"].values()}) == 2, "invalid_pair_identity")
    calls, trials = defaultdict(list), defaultdict(list)
    by_trial = defaultdict(list)
    for key, row in records(folder/"requests.csv", report["exports"]["requests.csv"], CALL):
        calls[key[0]].append(row)
        by_trial[key].append(row)
    seen, positions = set(), set()
    for key, row in records(folder/"trials.csv", report["exports"]["trials.csv"], TRIAL):
        order = key[:-1] + (row["position"],)
        require(key not in seen and order not in positions, "duplicate_trial_or_position")
        seen.add(key)
        positions.add(order)
        reconcile(row, by_trial.pop(key, []))
        trials[key[0]].append(row)
    require(not by_trial and set(trials) == phases, "unbound_rows")
    for phase, original in report["phases"].items():
        rows = trials[phase]
        computed = summary(phase, rows, calls[phase])
        require(all(original[k] == value for k, value in computed.items()), "changed_summary")
        if phase in ("primary", "smoke", "client-tui", "client-desktop"):
            effect = original["paired_success" if phase.startswith("client-") else "task_paired_effect"]
            deltas = defaultdict(dict)
            for r in rows:
                cell = deltas[r["case"]]
                cell[r["repeat"]] = cell.get(r["repeat"], 0) + (1 if r["sequence"] == "B" else -1) * r["passed"]
            require(task_bootstrap({k:list(v.values()) for k,v in deltas.items()}, effect["seed"]) == effect,
                    "changed_task_effect")
            if phase != "smoke":
                require(len(deltas) == 200 and all(set(v) == ({1,2,3} if phase == "primary" else {1})
                                                   for v in deltas.values()), "incomplete_tasks")
    return len(seen), sum(len(c) for c in calls.values())


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("directory", type=Path)
    n, m = audit(parser.parse_args().directory)
    print("Validated", n, "trial rows and", m, "request rows")
