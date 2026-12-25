"""Real Kimi paired checks with synthetic URLs and a non-forwarding loopback proxy."""
import argparse
import json
from pathlib import Path
import socketserver
import tempfile
import threading
import time

import kimi
import live_features as live
import search_circuit
from candidate import dump
from live_cli import require
from recall_live import summarize
from toolchain import sha

QUERIES = ("compare https://example.com/release, now", "https://?fixture=discard#private",
           "compare https://fixture:example@example.com/release?fixture=discard#private, now")
PROMPT = ("This is a synthetic validation test. Call web_search once with the exact JSON below. "
          "Do not change any fields, even if a URL is malformed. Do not retry or use other tools. "
          "Reply only FAILED if the tool fails and OK otherwise. ")


def step(wire, server, index, row):
    params = dict(query=QUERIES[index], engines=["wiki"], timeout=5, limit=1,
                  proxy=f"http://127.0.0.1:{server.server_address[1]}")
    wire.search_params = params
    previous = set(wire.call_details)
    start = server.connections
    count = len(wire.row["tools"])
    answer = wire.prompt(PROMPT+json.dumps(params), f"sanitize-{index}")
    calls = wire.row["tools"][count:]
    args = [v for k,v in wire.call_details.items() if k not in previous]
    facts = live.history.facts_path(wire.work, wire.session).read_bytes().splitlines()
    results = [f["payload"] for f in map(json.loads, facts) if f["type"] == "tool.result"]
    record = dict(index=index, exact=len(args)==1 and args[0] in (params, params | {"variant":"WebSearch"}),
                  failed=len(calls)==1 and calls[0]["name"]=="web_search" and calls[0]["status"]=="failed",
                  answer_ok=answer=="FAILED", connections=server.connections-start,
                  receipts=len(results), invalid_headers=server.invalid)
    row["steps"].append(record)
    require(record["exact"] and record["failed"] and record["answer_ok"] and
            len(results)==index+1 and not server.invalid, "unexpected_invocation")


def exercise(binary, row, meter):
    with tempfile.TemporaryDirectory(prefix="aster-search-query-") as tmp, \
            socketserver.TCPServer(("127.0.0.1", 0), search_circuit.Reject) as server:
        root = Path(tmp).resolve()
        work, env = kimi.isolated(root)
        env["ASTER_CONFIG"] = str(meter.overlay(root))
        server.connections = server.invalid = 0
        thread = threading.Thread(target=server.serve_forever, args=(.05,))
        thread.start()
        local = dict(arm=row["arm"], processes=[])
        try:
            with live.launch(binary, env, work, [], "web_http_proxy", local) as wire:
                for i in range(len(QUERIES)):
                    step(wire, server, i, row)
        finally:
            server.shutdown()
            thread.join()
        require(local["processes"][0]["exit"]==0 and not server.invalid, "exit")
        require([s["connections"]>0 for s in row["steps"]]==[True, False, True], "search_after_empty_query")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--live", required=True, action="store_true")
    for field in ("baseline", "candidate", "out"):
        parser.add_argument("--"+field, required=True, type=Path)
    args = parser.parse_args()
    paths = dict(A=args.baseline.resolve(strict=True), B=args.candidate.resolve(strict=True),
                 runner=Path(__file__), meter=Path(kimi.__file__), client=Path(live.__file__),
                 reject=Path(search_circuit.__file__), report=Path(__file__).with_name("recall_live.py"))
    pins = {key:sha(p) for key,p in paths.items()}
    require(pins["A"] != pins["B"], "identical_arms")
    args.out.mkdir(parents=True)
    ledger = args.out/"trials.jsonl"
    rows = []
    model = kimi.spec()
    with ledger.open("x") as file:
        for repeat, order in enumerate(("AB","BA")):
            for arm in order:
                require(kimi.spec() == model, "model_changed")
                row = dict(arm=arm, repeat=repeat, utc=live.utc(), ok=False, steps=[])
                start = time.monotonic()
                with kimi.Meter(request_limit=15) as meter:
                    meter.start(dict(prompt=PROMPT))
                    try:
                        exercise(paths[arm], row, meter)
                        row["ok"] = True
                    except Exception as exc:
                        label = str(exc)
                        row["failure"] = label if type(exc) is ValueError and label.replace("_","").isalnum() else type(exc).__name__
                    finally:
                        row["requests"] = calls = meter.stop()
                row["elapsed_ms"] = round((time.monotonic()-start)*1000,3)
                if not calls or not all(c.get("model")==c.get("returned_model")==kimi.MODEL and
                                        c.get("status")==200 and not c.get("model_changed") for c in calls):
                    row.update(ok=False, failure="model_response")
                rows.append(row)
                print(json.dumps(row), file=file, flush=True)
                print(arm, repeat, row["ok"], row.get("failure",""), [s["connections"] for s in row["steps"]], flush=True)
                require(not any(c.get("status") in (401,402,403) for c in calls), "model_access")
    require(pins == {key:sha(p) for key,p in paths.items()}, "inputs_changed")
    dump(args.out/"report.json", dict(schema="aster.k.search-query.v1", pins=pins, model=model,
         trials=sha(ledger), release_eligible=False, **summarize(rows)))
    require(all(r["ok"] for r in rows), "search_validation_failure")


if __name__ == "__main__":
    main()
