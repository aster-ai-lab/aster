"""One metered DuckDuckGo search per arm. Keep typed failures separate from successful retrieval."""
import argparse
import json
from pathlib import Path
import tempfile

import kimi
import live_features as live
from candidate import dump
from live_cli import require
from paired_report import cost_bound, token_ledger, units
from paired_run import utc
from toolchain import sha

CASE = "web_engine_ddg"


def receipt(metadata):
    engine, = metadata["engine_outcomes"]
    require(engine["shortcut"] == "ddg", "wrong_engine")
    failures = metadata.get("engine_failures") or []
    reason = engine.get("failure_kind")
    if failures:
        failure, = failures
        require(failure["kind"] == reason and failure.get("http_status") == engine.get("http_status"),
                "inconsistent_failure")
    return dict(status=engine.get("http_status"), kind=engine["kind"], reason=reason,
                count=engine["result_count"], failed=len(failures),
                transient=failures[0].get("transient") if failures else None)


def trial(binary, arm):
    row = dict(utc=utc(), arm=arm, binary=sha(binary), processes=[], ok=False)
    with tempfile.TemporaryDirectory(prefix="ddg-live-") as tmp, kimi.Meter(request_limit=8) as meter:
        root = Path(tmp).resolve()
        work, env = kimi.isolated(root)
        env["ASTER_CONFIG"] = str(meter.overlay(root))
        meter.start(dict(prompt=live.search_request(CASE)[0]))
        try:
            with live.launch(binary, env, work, [], CASE, row) as wire:
                try:
                    live.exercise_search(wire, CASE, work)
                    row["ok"] = True
                except ValueError as error:
                    if str(error) != "web_provider_unavailable":
                        raise
                    row["failure"] = str(error)
                facts = live.history.facts_path(work, wire.session).read_bytes().splitlines()
                result, = [x["payload"] for x in map(json.loads, facts) if x["type"] == "tool.result"]
                body = (result.get("receipt") or {}).get("output") or result["output"]
                row["engine"] = receipt(json.loads(body)["metadata"])
                row["tools"] = [(t["name"], t["status"]) for t in wire.row["tools"]]
                row["ms"] = [t["ms"] for t in wire.row["turns"]]
        finally:
            row["requests"] = meter.stop()
            row.pop("processes")
    return row


def metrics(folder):
    rows = {a: json.loads((folder/(a+".json")).read_bytes()) for a in "AB"}
    require(rows["A"]["binary"] != rows["B"]["binary"], "same_binary")
    observations = {}
    for a,r in rows.items():
        calls = r["requests"]
        require(r["arm"] == a and [c.get("finish") for c in calls if c.get("stream")] == ["tool_calls","stop"]
                and any(c.get("has_prompt") for c in calls)
                and all(c.get("status") == 200 and c.get("model") == c.get("returned_model") == kimi.MODEL
                        and not c.get("error") and not c.get("model_changed") and c.get("sent_finish")
                        and c.get("sent_usage") and c.get("request_sha256") and c.get("response_sha256")
                        for c in calls), "model_receipts")
        e = r["engine"]
        require(type(r["ok"]) is bool and type(e["count"]) is int and e["count"] >= 0
                and r["tools"] == [["web_search", "completed" if r["ok"] else "failed"]], "tool_status")
        if r["ok"]:
            require(e["kind"] == "success" and e["count"] > 0 and not e["failed"], "missing_results")
        else:
            require(r.get("failure") == "web_provider_unavailable" and e["count"] == 0, "provider_failure")
        observations[a] = (not r["ok"] and e["reason"] == "challenge" and e["kind"] == "failure"
                           and e["failed"] == 1 and e["transient"] is True)
    return dict(schema="aster.k.search-interstitial.v1", release_eligible=False, model=kimi.SELECTED,
                runner=sha(Path(__file__)), suite=sha(Path(live.__file__)), meter=sha(Path(kimi.__file__)),
                trials={a:sha(folder/(a+".json")) for a in "AB"},
                retrieval={a:r["ok"] for a,r in rows.items()}, challenge=observations,
                usage={a:token_ledger(r["requests"]) for a,r in rows.items()},
                cost=cost_bound(*(units(rows[a]["requests"]) for a in "AB")))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--live", nargs=2, type=Path)
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    if args.live:
        args.out.mkdir(mode=0o700, parents=True)
        for a,b in zip("AB", args.live, strict=True):
            dump(args.out/(a+".json"), trial(b.resolve(strict=True), a))
        dump(args.out/"report.json", metrics(args.out))
    result = metrics(args.out)
    require(result == json.loads((args.out/"report.json").read_bytes()), "report_changed")
    print(json.dumps(result))
    if args.live and not all(result["retrieval"].values()):
        raise SystemExit(1)
