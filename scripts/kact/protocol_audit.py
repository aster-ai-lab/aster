"""Recompute the live Agent protocol comparison without an ACL or any network calls."""
import argparse
from collections import Counter
import json
import math
from pathlib import Path

from live_cli import require
import kimi
import paired_report as metrics
from qualification import unique
from sdk_report import DIGEST, request
from toolchain import sha


TRIAL_FIELDS = frozenset("""
    arm repeat case utc ok prompt_sha256 requests exit timeout ms invalid_output
    cursor_valid page_sizes events_sha256 resumed_sha256
    render_verified cache_verified read_once events wire_valid replay complete provider usage answer executing cancel_ms patch conflict_rejected
""".split())


def validate(row, *, paged=False):
    require(row.keys() <= TRIAL_FIELDS, "unexpected_trial_fields")
    if "ms" in row:
        ms = row["ms"]
        require(type(ms) in (int, float) and math.isfinite(ms) and ms >= 0, "invalid_protocol_time")
    if "timeout" in row:
        require(row["timeout"] is True and "exit" not in row and not row["ok"], "invalid_protocol_timeout")
    calls = row["requests"]
    streams = [c for c in calls if c.get("stream")]
    collision = row["case"] == "collision"
    if "conflict_rejected" in row:
        require(collision and type(row["conflict_rejected"]) is bool, "unexpected_collision_result")
    write = row["case"] == "write"
    cancel = row["case"] == "cancel"
    moli = row["case"] == "moli"
    render = row["case"] == "render"
    if "render_verified" in row:
        require(render and type(row["render_verified"]) is bool, "unexpected_renderer")
    for key in ("cache_verified", "read_once"):
        if key in row:
            require((moli or (render and key == "read_once")) and type(row[key]) is bool, "unexpected_moli_result")
    stops = ["tool_calls", "stop"] if moli or render else ["tool_calls"] if cancel else ["tool_calls", "tool_calls", "stop"] if write else ["stop"]
    require(all(request(c) == c for c in calls), "unexpected_request_fields")
    require(type(row["ok"]) is bool and isinstance(row["prompt_sha256"], str)
            and DIGEST.fullmatch(row["prompt_sha256"]), "invalid_protocol_trial")
    if row.get("provider"):
        require([s.get("finish") for s in streams] == stops, "unexpected_protocol_turns")
        require(streams[0].get("has_prompt") and all(
            c.get("status") == 200 and c.get("model") == kimi.MODEL == c.get("returned_model")
            and not c.get("error") and not c.get("model_changed") and c.get("sent_usage")
            and c.get("sent_finish") and c.get("request_sha256") and c.get("response_sha256")
            for c in calls), "invalid_protocol_provider")
    if "cancel_ms" in row or (cancel and row["ok"]):
        require(type(row.get("cancel_ms")) is int and cancel
                and 0 <= row["cancel_ms"] <= row.get("ms", math.inf), "invalid_cancel_time")
    if "usage" in row:
        require(row["usage"] is (metrics.units(calls)["missing_requests"] == 0), "invalid_protocol_usage")
    cursor_fields = {"cursor_valid", "page_sizes", "events_sha256", "resumed_sha256"}
    if cursor_fields.intersection(row):
        require(paged and cursor_fields <= row.keys() and type(row["cursor_valid"]) is bool,
                "unexpected_cursor_evidence")
        sizes = row["page_sizes"]
        require(isinstance(sizes, list) and all(type(n) is int and n >= 0 for n in sizes)
                and all(isinstance(row[k], str) and DIGEST.fullmatch(row[k])
                        for k in ("events_sha256", "resumed_sha256")), "invalid_cursor_fields")
        if row["cursor_valid"]:
            total = row["events"]
            require(type(total) is int and 2 <= total <= 64 and sizes == [
                1, *(min(3, total-i) for i in range(1, total, 3)), 0
            ] and row["events_sha256"] == row["resumed_sha256"], "invalid_cursor_sequence")
    passed = (row.get("exit") == 0 and not row.get("invalid_output") and row.get("events", 0) > 0
              and all(row.get(k) is True for k in ("wire_valid", "replay", "complete", "executing" if cancel else "answer", "provider", "usage"))
              and (not render or (row.get("render_verified") is True and row.get("read_once") is True))
              and (not moli or (row.get("cache_verified") is True and row.get("read_once") is True))
              and (not paged or row.get("cursor_valid") is True)
              and (not collision or row.get("conflict_rejected") is True)
              and (not write or row.get("patch") is True))
    require(row["ok"] == passed, "inconsistent_protocol_outcome")


def audit(root, *, verbose=True):
    report, rows = [json.loads((root/name).read_text(), object_pairs_hook=unique)
                    for name in ("report.json", "trials.json")]
    cancel = report["schema"] == "aster.k.protocol-cancel.v1"
    collision = report["schema"] in ("aster.k.protocol-collision.v1", "aster.k.protocol-collision.v2")
    paged = report["schema"].endswith(".v2")
    moli = report["schema"] == "aster.k.protocol-moli.v1"
    render = report["schema"] == "aster.k.protocol-render.v1"
    if render:
        require(DIGEST.fullmatch(report["binaries"]["browser"]), "missing_browser_identity")
    size = 3 if render or moli or cancel or collision else 6
    require((render or moli or collision or cancel or report["schema"] in ("aster.k.protocol-live.v1", "aster.k.protocol-live.v2")) and report["model"] == kimi.SELECTED
            and report["release_eligible"] is False and report["total"] == len(rows) == 2*size
            and report["trials_sha256"] == sha(root/"trials.json"), "invalid_protocol_campaign")
    outcomes = Counter()
    for i in range(size):
        pair = rows[2*i:2*i+2]
        case = "render" if render else "moli" if moli else "collision" if collision else "cancel" if cancel else "start" if i < 3 else "write"
        require(pair[0]["prompt_sha256"] == pair[1]["prompt_sha256"], "unpaired_protocol_inputs")
        for row, arm in zip(pair, "AB" if i % 2 == 0 else "BA", strict=True):
            require(row["arm"] == arm and row["case"] == case and row["repeat"] == i, "invalid_protocol_order")
            validate(row, paged=paged and case in ("write", "collision"))
        passing = sorted(r["arm"] for r in pair if r["ok"])
        outcomes[case, "".join(passing) or "neither"] += 1
    require(report["failed"] == [f'{r["arm"]}-{r["repeat"]}' for r in rows if not r["ok"]], "protocol_failures")
    usage = {}
    for arm in "AB":
        selected = [r for r in rows if r["arm"] == arm]
        usage[arm] = metrics.token_ledger(c for r in selected for c in r["requests"])
        expected = dict(n=len(selected), passed=sum(r["ok"] for r in selected), usage=usage[arm],
                        wall_ms=metrics.distribution([r["ms"] for r in selected]))
        if cancel:
            expected["cancel_ms"] = metrics.distribution([r.get("cancel_ms") for r in selected])
        require(report["arms"][arm] == expected, "protocol_arm_summary")
    require(report["price_envelope"] == metrics.price_envelope(usage["A"], usage["B"]), "protocol_envelope")
    if verbose:
        print("Verified", size, "protocol pairs", dict(outcomes))
    return report, rows


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("root", type=Path)
    audit(parser.parse_args().root)
