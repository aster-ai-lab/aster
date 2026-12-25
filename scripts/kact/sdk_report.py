"""Verify and export a single SDK campaign. The exporter works without an ACL."""
import argparse
from datetime import datetime
import json
import math
from pathlib import Path
import re

from candidate import dump
from live_cli import require
from live_report import read
from qualification import unique
import sdk_live as sdk
from toolchain import sha

DIGEST = re.compile("[0-9a-f]{64}")
CHECKS = set("""
timeout save resume followup missing_end host invalid_output selected vendor tools stream delivery history
run_history registry retention usage approval_wait execution stored_once control protected provenance schema image
extension retrieval direct verification guards guard_usage children child_delivery queue middleware handler memory package runtime
""".split())
CALL_NUMBERS = """
status input_tokens output_tokens cached_tokens reasoning_tokens bytes response_bytes model_ms first_byte_ms headers_ms tools
""".split()
CALL_FLAGS = """
stream has_prompt disconnected excluded_present recall_present sent_finish sent_usage model_changed witness_in_tool witness_visible
""".split()
CALL_DIGESTS = ("request_sha256", "response_sha256", "visible_sha256")
FLAGS = """
ok model_exact functional_ok denied_absent file_exact held_absent held_exact structured_child worker_file source_intact
""".split()
DIGESTS = """
prompt_sha256 expected_sha256 followup_sha256 control_sha256 fixture_sha256 first_sha256 second_sha256 streamed_sha256
first_raw_sha256 second_raw_sha256 streamed_raw_sha256
""".split()


def bounded(value, permitted):
    return value if value in permitted else "other"


def digest(value):
    require(isinstance(value, str) and DIGEST.fullmatch(value), "invalid_digest")
    return value


def extract(source, flags, numbers, digests):
    target = {}
    for field in flags:
        if source.get(field) is not None:
            require(type(source[field]) is bool, "non_boolean_flag")
            target[field] = source[field]
    for field in numbers:
        if source.get(field) is not None:
            value = source[field]
            require(type(value) in (int, float) and math.isfinite(value) and value >= 0, "invalid_measurement")
            target[field] = value
    for field in digests:
        if source.get(field) is not None:
            target[field] = digest(source[field])
    return target


def request(source):
    row = extract(source, CALL_FLAGS, CALL_NUMBERS, CALL_DIGESTS)
    for field in ("model", "returned_model"):
        if field in source:
            row[field] = bounded(source[field], (sdk.kimi.MODEL,))
    if "finish" in source:
        row["finish"] = bounded(source["finish"], ("stop", "tool_calls", "length", "content_filter"))
    if source.get("error"):
        row["error"] = bounded(source["error"], ("request_budget", "provider_http", "provider_content_type",
                                                 "TimeoutError", "SSLError", "OSError", "ConnectionResetError"))
    if source.get("failed_write_at"):
        row["failed_write_at"] = bounded(source["failed_write_at"], ("headers", "body", "after_finish",
                                                                     "after_usage", "end_chunk"))
    return row


def redact(row):
    result = extract(row, FLAGS, ("repeat", "ms"), DIGESTS)
    require(row["case"] in sdk.CASES and row["arm"] in ("A", "B"), "unknown_sdk_case")
    require(isinstance(row["failed"], list) and set(row["failed"]) <= CHECKS, "unknown_sdk_failure")
    result.update(arm=row["arm"], case=row["case"], failed=row["failed"],
                  requests=[request(c) for c in row["requests"]])
    if "utc" in row:
        stamp = datetime.fromisoformat(row["utc"])
        require(stamp.tzinfo is not None, "no_time_zone")
        result["utc"] = stamp.isoformat()
    if "exit" in row:
        require(type(row["exit"]) is int, "invalid_exit_status")
        result["exit"] = row["exit"]
    if "selected_model" in row:
        result["selected_model"] = bounded(row["selected_model"], (sdk.kimi.MODEL, sdk.kimi.SELECTED))
    for key, allowed in (("observations", sdk.OBSERVATIONS), ("operations", sdk.DIRECT_OPERATIONS)):
        if key in row:
            require(isinstance(row[key], dict), "invalid_observations")
            result[key] = {k: v for k, v in row[key].items() if k in allowed and type(v) in (int, bool)}
    return result


def rows(path):
    return [json.loads(line, object_pairs_hook=unique) for line in path.read_text(encoding="utf8").splitlines()]


def recompute(data, cases, repeat):
    report = sdk.report(data, repeat, tuple(cases))
    require(not report["release_eligible"], "sdk_is_exploratory")
    return report


def export(root, dest):
    spec = read(root/"manifest.json")
    saved = read(root/"report.json")
    require(spec.get("schema") == "aster.k.sdk-test.v2" and spec.get("live") is True and
            spec.get("release_eligible") is False and spec["model"]["identifier"] == sdk.kimi.SELECTED and
            spec["model"]["source"] == "~/.aster/config.acl", "wrong_campaign")
    require(saved.pop("manifest") == sha(root/"manifest.json") and saved.pop("trials") == sha(root/"trials.jsonl")
            and spec["build"]["inventory"] == sha(root/"inventory.json"), "campaign_digest_mismatch")
    raw = rows(root/"trials.jsonl")
    cases, repeat = spec["cases"], spec["repeat"]
    require(recompute(raw, cases, repeat) == saved, "sdk_result_mismatch")
    data = [redact(r) for r in raw]
    require(recompute(data, cases, repeat) == saved, "redacted_replay_mismatch")
    build = spec["build"]
    identity = {k: digest(build[k]) for k in ("compiler", "k_sources", "anchor", "target_lock", "inventory", "probe")}
    if "dispatch" in build:
        identity["dispatch"] = digest(build["dispatch"])
    identity["binaries"] = {arm: digest(build["binaries"][arm]) for arm in "AB"}
    identity["target"] = bounded(build["target"], ("darwin-arm64", "darwin-x64", "linux-arm64",
                                                    "linux-x64", "windows-x64", "windows-arm64"))
    dest.mkdir(mode=0o700, parents=True)
    with (dest/"trials.jsonl").open("x", encoding="utf8", newline="\n") as stream:
        for row in data:
            print(json.dumps(row, sort_keys=True, separators=(",", ":"), allow_nan=False), file=stream)
    dump(dest/"metrics.json", dict(schema="aster.k.sdk-export.v1", model=sdk.kimi.SELECTED, cases=cases,
         repeat=repeat, build=identity, manifest=sha(root/"manifest.json"), original=sha(root/"trials.jsonl"),
         trials=sha(dest/"trials.jsonl"), results=saved))
    audit(dest)


def audit(dest):
    spec = read(dest/"metrics.json")
    require(spec["schema"] == "aster.k.sdk-export.v1" and spec["model"] == sdk.kimi.SELECTED and
            spec["trials"] == sha(dest/"trials.jsonl"), "invalid_export")
    data = rows(dest/"trials.jsonl")
    require(data == [redact(r) for r in data], "unapproved_sdk_export_fields")
    actual = recompute(data, spec["cases"], spec["repeat"])
    require(actual == spec["results"], "sdk_metrics_mismatch")
    print(len(data), "SDK trials,", sum(len(r["requests"]) for r in data), "requests,",
          "A", actual["arms"]["A"]["passed"], "B", actual["arms"]["B"]["passed"], "verified")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--run", type=Path)
    parser.add_argument("--out", type=Path)
    parser.add_argument("--audit", type=Path)
    args = parser.parse_args()
    if args.audit and not args.run and not args.out:
        audit(args.audit)
    elif args.run and args.out and not args.audit:
        export(args.run, args.out)
    else:
        parser.error("use --run and --out together, or --audit alone")


if __name__ == "__main__":
    main()
