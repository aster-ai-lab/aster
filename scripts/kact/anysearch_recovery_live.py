"""Exercise a real Kimi ACP session against an isolated, timed AnySearch fixture."""
import argparse
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
from pathlib import Path
import tempfile
import threading
import time

import anysearch_errors_live as errors
import kimi
from candidate import dump
from live_features import launch, history, require
from paired_report import units, cost_bound, token_ledger
from paired_run import utc
from qualification import unique
from toolchain import sha

WAIT = 20
SUCCESS = ("maple sample", "juniper sample")
LINK = "https://example.org/recovery"


class Endpoint(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        self.connection.settimeout(5)
        s = self.server
        index = len(s.events)
        now = time.monotonic()
        if not index:
            s.started = now
        event = dict(valid=False, elapsed_ms=round((now-s.started)*1000, 3))
        s.events.append(event)
        size = int(self.headers.get("Content-Length", 0))
        if index > 2 or self.path != "/search" or not 0 < size < 8192:
            self.send_error(400)
            return
        data = json.loads(self.rfile.read(size), object_pairs_hook=unique)
        params = data.get("params", {})
        expected = (errors.QUERIES[0], *SUCCESS)[index]
        event["valid"] = (self.headers.get("Authorization") == "Bearer "+errors.KEY
                          and data.get("method") == "tools/call" and data.get("jsonrpc") == "2.0"
                          and type(data.get("id")) is int and params.get("name") == "search"
                          and params.get("arguments", {}).get("query") == expected)
        reply = dict(jsonrpc="2.0", id=data["id"])
        self.send_response(200)
        if index == 0:
            self.send_header("Retry-After", str(WAIT))
            reply["error"] = dict(code=-32001, message="Rate limited")
        else:
            hit = dict(url=LINK, title="Recovered"+str(index), snippet="Public data")
            reply["result"] = dict(structuredContent=dict(results=[hit]))
        body = json.dumps(reply).encode()
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def success(wire, server, index):
    params = errors.PARAMS | dict(query=SUCCESS[index])
    wire.search_params = params
    seen = set(wire.call_details)
    before = len(server.events)
    tools = len(wire.row["tools"])
    answer = wire.prompt("Use web_search once, exactly these arguments, no other tools. "
                         "Reply only with the first title. Arguments: "+json.dumps(params), f"probe-{index}")
    args = [v for k,v in wire.call_details.items() if k not in seen]
    facts = history.facts_path(wire.work, wire.session).read_bytes().splitlines()
    results = [f["payload"] for f in map(json.loads, facts) if f["type"]=="tool.result"]
    require(len(results)==index+3, "tool_count")
    output = (results[-1].get("receipt") or {}).get("output") or results[-1].get("output", "")
    meta = json.loads(output)["metadata"]
    engine, = meta["engine_outcomes"]
    return dict(calls=len(server.events)-before, answer_ok=answer=="Recovered"+str(index+1),
                safe=errors.KEY not in output+answer, correct_args=args in ([params], [params | {"variant":"WebSearch"}]),
                tool_ok=[(t["name"],t["status"]) for t in wire.row["tools"][tools:]]==[("web_search","completed")],
                selected=meta["selected_engines"]==["anysearch"] and engine["shortcut"]=="anysearch",
                success=LINK in output and engine["kind"]=="success" and not meta.get("engine_failures"),
                blocked=meta["retrieval_health"]["circuit_open_engine_count"])


def trial(binary, arm):
    row = dict(arm=arm, binary=sha(binary), utc=utc(), processes=[], steps=[])
    with tempfile.TemporaryDirectory(prefix="recovery-") as tmp, kimi.Meter(request_limit=20) as meter, \
            HTTPServer(("127.0.0.1", 0), Endpoint) as server:
        server.events = server.checks = []
        root = Path(tmp).resolve()
        work, env = kimi.isolated(root)
        overlay = Path(meter.overlay(root))
        require(overlay.resolve().is_relative_to(root), "overlay")
        with overlay.open("a") as f:
            print('\nsearch { engine "anysearch" { endpoint = "http://127.0.0.1:%d/search"' % server.server_port, file=f)
            print('api_key = "'+errors.KEY+'" } }', file=f)
        env["ASTER_CONFIG"] = str(overlay)
        thread = threading.Thread(target=server.serve_forever, args=(.05,))
        thread.start()
        try:
            meter.start(dict(prompt=errors.PROMPT))
            with launch(binary, env, work, [], "web_engine_anysearch", row) as wire:
                for i in range(2):
                    step = errors.step(wire, server, i)
                    row["steps"].append(step)
                    require(step["safe"] and step["correct_args"], "unexpected_response")
                require(len(server.events)==1 and step["kind"]=="circuit_open", "not_open")
                # Include the maximum jitter and one second of clock margin.
                time.sleep(max(0, server.started + WAIT*1.1 + 1 - time.monotonic()))
                for i in range(2):
                    row["steps"].append(success(wire, server, i))
        except Exception as exc:
            row["failure"] = type(exc).__name__
        finally:
            server.shutdown()
            thread.join()
            row.update(events=server.events, requests=meter.stop())
            row.pop("processes")
    return row


def passed(row):
    events, steps, calls = row["events"], row["steps"], row["requests"]
    if "failure" in row or len(events)!=3 or len(steps)!=4:
        return False
    return (all(e["valid"] is True for e in events) and events[0]["elapsed_ms"]==0
            and WAIT*1000 <= events[1]["elapsed_ms"] < events[2]["elapsed_ms"]
            and all(all(s[k] is True for k in ("safe","answer_ok","correct_args","selected","tool_ok")) for s in steps)
            and [s["calls"] for s in steps]==[1,0,1,1] and [s["blocked"] for s in steps]==[0,1,0,0]
            and [s["kind"] for s in steps[:2]]==["provider_rate_limited","circuit_open"]
            and steps[0]["retry"]==WAIT and type(steps[1]["retry"]) is int and 0 < steps[1]["retry"] <= WAIT*1.1
            and all(s["matching"] and s["status"] is None for s in steps[:2])
            and all(s["success"] for s in steps[2:])
            and [c.get("finish") for c in calls if c.get("stream")]==["tool_calls","stop"]*4
            and all(c.get("model")==kimi.MODEL==c.get("returned_model") and c.get("status")==200
                    and c.get("sent_finish") and c.get("sent_usage") and not c.get("error")
                    and c.get("request_sha256") and c.get("response_sha256") for c in calls))


def audit(root):
    rows = {a:json.loads((root/(a+".json")).read_bytes(), object_pairs_hook=unique) for a in "AB"}
    require(rows["A"]["binary"]!=rows["B"]["binary"] and all(r["arm"]==a for a,r in rows.items()), "arms")
    return dict(schema="aster.k.anysearch-recovery.v1", model=kimi.SELECTED, endpoint="loopback", release_eligible=False,
                trials={a:sha(root/(a+".json")) for a in rows}, runner=sha(Path(__file__)),
                helper=sha(Path(errors.__file__)), meter=sha(Path(kimi.__file__)),
                passed={a:passed(r) for a,r in rows.items()}, usage={a:token_ledger(r["requests"]) for a,r in rows.items()},
                cost=cost_bound(*(units(rows[a]["requests"]) for a in "AB")))


if __name__=="__main__":
    p = argparse.ArgumentParser()
    p.add_argument("--live", type=Path, nargs=2)
    p.add_argument("out", type=Path)
    args = p.parse_args()
    if args.live:
        args.out.mkdir(mode=0o700, parents=True)
        for arm, binary in zip("AB", args.live, strict=True):
            row = trial(binary.resolve(strict=True), arm)
            dump(args.out/(arm+".json"), row)
            print(arm, row["events"], row.get("failure"), flush=True)
            require(not any(c.get("status") in (401,402,403) for c in row["requests"]), "auth")
        dump(args.out/"report.json", audit(args.out))
    result = audit(args.out)
    require(result==json.loads((args.out/"report.json").read_bytes()), "changed_report")
    print(result["passed"], result["cost"]["upper_B_over_A"])
    if args.live and not all(result["passed"].values()):
        raise SystemExit(1)
