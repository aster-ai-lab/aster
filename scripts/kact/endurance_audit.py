"""Offline accounting for an interrupted ACP endurance run. Never certifies uptime."""
import argparse
import json
import math
from pathlib import Path

import kimi
from endurance import DURATION, LIVE_PERIOD, PERIOD, timing
from paired_report import distribution, price_envelope, token_ledger
from qualification import require, unique
from sdk_report import DIGEST
from toolchain import sha


def summarize(rows, seconds):
    plan = [(tick, arm, offset, live) for tick, offset, live in timing(seconds)
            for arm in ("AB" if (tick + offset // LIVE_PERIOD) % 2 == 0 else "BA")]
    require(0 < len(rows) < len(plan), "expected_partial_window")
    previous = 0
    for row, (tick, arm, offset, live) in zip(rows, plan):
        require((row["tick"], row["arm"]) == (tick, arm), "missing_or_reordered_probe")
        for field in ("elapsed_ms", "health_ms", "rss_bytes"):
            x = row[field]
            require(type(x) in (float, int) and math.isfinite(x) and x >= 0, "invalid_measurement")
        require(row["elapsed_ms"] >= max(previous, 1000*offset), "invalid_probe_time")
        previous = row["elapsed_ms"]
        turn = row["turn"]
        require((turn is not None) == live, "unexpected_live_schedule")
        passed = True
        if live:
            calls = turn["requests"]
            verified = (any(c.get("stream") and c.get("has_prompt") for c in calls)
                        and all(c.get("model") == kimi.MODEL == c.get("returned_model") and not c.get("model_changed")
                                and c.get("status") == 200 and c.get("finish") and not c.get("error")
                                for c in calls))
            require(verified is turn["live_confirmed"] and type(turn["correct"]) is bool, "invalid_live_result")
            passed = verified and turn["correct"]
        require(row["ok"] is passed, "invalid_probe_outcome")
    arms = {}
    for arm in "AB":
        items = [r for r in rows if r["arm"] == arm]
        turns = [r["turn"] for r in items if r["turn"]]
        arms[arm] = dict(samples=len(items), passed=sum(r["ok"] for r in items), live=len(turns),
                         live_passed=sum(t["correct"] and t["live_confirmed"] for t in turns),
                         health_ms=distribution(r["health_ms"] for r in items),
                         rss_bytes=distribution(r["rss_bytes"] for r in items),
                         observed_tokens=token_ledger(c for t in turns for c in t["requests"]))
    return dict(arms=arms, last_sample_ms=previous, expected_samples=len(plan),
                observed_price_envelope=price_envelope(*(arms[a]["observed_tokens"] for a in "AB")),
                duration_passed=False, completed=False, release_eligible=False)


def audit(root):
    manifest, samples = root/"manifest.json", root/"samples.jsonl"
    info = json.loads(manifest.read_text(), object_pairs_hook=unique)
    require(info["schema"] == "aster.k.endurance.v1" and info["seconds"] == DURATION
            and info["period"] == PERIOD and info["live_period"] == LIVE_PERIOD
            and info["model"]["identifier"] == kimi.SELECTED, "unexpected_endurance_inputs")
    binaries = {a: info["arms"][a]["acp_sha256"] for a in "AB"}
    require(all(DIGEST.fullmatch(h) for h in binaries.values()), "invalid_acp_digest")
    digest = sha(samples)
    result = summarize([json.loads(s, object_pairs_hook=unique) for s in samples.read_text().splitlines()], DURATION)
    require(sha(samples) == digest, "samples_changed")
    return dict(schema="aster.k.endurance-partial.v1", model=kimi.SELECTED, acp_sha256=binaries,
                manifest_sha256=sha(manifest), samples_sha256=digest, **result)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("root", type=Path)
    print(json.dumps(audit(parser.parse_args().root), indent=2, allow_nan=False))
