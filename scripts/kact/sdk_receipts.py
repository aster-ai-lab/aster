"""Trace gaps between observed Kimi receipts and successful meter writes."""
import argparse
from collections import Counter
from contextlib import redirect_stdout
import json
from pathlib import Path
import sys

import sdk_identifiers
import sdk_report
from live_cli import require
from toolchain import sha


def classify(call):
    counts = [call.get(k) for k in ("input_tokens", "output_tokens")]
    if not all(type(v) is int and v >= 0 for v in counts):
        usage = "missing_totals"
    elif call.get("cached_tokens") is None:
        usage = "unsplit"
    elif type(call["cached_tokens"]) is not int or not 0 <= call["cached_tokens"] <= counts[0]:
        usage = "invalid_split"
    else:
        usage = "complete"
    if call.get("error"):
        transport = "error"
    elif call.get("status") != 200:
        transport = "no_http_success"
    elif call.get("sent_finish") and call.get("sent_usage"):
        transport = "written"
    elif call.get("disconnected"):
        transport = "disconnected_before_complete_write"
    else:
        transport = "unconfirmed_write"
    return usage, transport


def summarize(rows):
    ledger, writes, gaps = Counter(), Counter(), []
    for row in rows:
        calls = row["requests"]
        for i, call in enumerate(calls):
            usage, transport = classify(call)
            ledger[usage] += 1
            writes[transport] += 1
            if usage == "complete" and transport == "written":
                continue
            # A later identical body does not prove the first attempt was unbilled.
            digest = call.get("request_sha256")
            repeated = bool(digest and any(c.get("request_sha256") == digest and classify(c)[1] == "written"
                                           for c in calls[i+1:]))
            gaps.append(dict(task=row.get("scenario", row["case"]), repeat=row["repeat"], index=i,
                             stream=call.get("stream"), usage=usage, transport=transport,
                             error=call.get("error"), failed_write_at=call.get("failed_write_at"),
                             later_identical_write=repeated))
    return dict(calls=sum(ledger.values()), usage=dict(ledger), transport=dict(writes), gaps=gaps)


def audit(root):
    if (root/"metrics.json").exists():
        with redirect_stdout(sys.stderr):
            sdk_report.audit(root)
        key, arms, meta = "arm", ("A","B"), "metrics.json"
    else:
        require(sdk_identifiers.audit(root) == sdk_identifiers.read(root/"report.json"), "identifier_report")
        key, arms, meta = "variant", sdk_identifiers.ARMS, "report.json"
    rows = sdk_report.rows(root/"trials.jsonl")
    require({r[key] for r in rows} == set(arms), "arms")
    return dict(schema="aster.k.sdk-receipts.v1", release_eligible=False, report=sha(root/meta),
                trials=sha(root/"trials.jsonl"), runner=sha(Path(__file__)),
                arms={a:summarize(r for r in rows if r[key] == a) for a in arms})


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path)
    print(json.dumps(audit(parser.parse_args().root), indent=2, allow_nan=False))
