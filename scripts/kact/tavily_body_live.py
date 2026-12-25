"""Stalled HTTP 200 body after a partial JSON prefix. No real Tavily calls."""
import argparse
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
from pathlib import Path
import tempfile
import threading
import time

import kimi
from candidate import dump
from live_features import launch, history, require
from paired_report import units, cost_bound, token_ledger
from paired_run import utc
from qualification import unique
from tavily_live import KEY, PROJECT, PARAMS
from toolchain import sha

QUERIES = ("cedar sample",)
PROMPT = "Call web_search once with these exact arguments. No retries or other tools. Reply only FAILED on tool failure or OK on success. Arguments: "


class Stalled(BaseHTTPRequestHandler):
    def log_message(self,*args):
        pass

    def do_POST(self):
        self.connection.settimeout(7)
        self.server.checks.append(False)
        size=int(self.headers.get("Content-Length",0))
        if self.path != "/search" or not 0 < size < 8192:
            self.send_error(400)
            return
        data=json.loads(self.rfile.read(size),object_pairs_hook=unique)
        self.server.checks[-1]=(self.headers.get("Authorization")=="Bearer "+KEY
            and self.headers.get("X-Project-Id")==PROJECT and data.get("query")==QUERIES[0])
        self.send_response(200)
        self.send_header("Content-Type","application/json")
        self.send_header("Content-Length","100")
        self.end_headers()
        self.wfile.write(b'{"results":[')
        self.wfile.flush()
        start=time.monotonic()
        try:
            closed=self.connection.recv(1)==b""
        except ConnectionResetError:
            closed=True
        except TimeoutError:
            closed=False
        self.server.closed.append(round(1000*(time.monotonic()-start),3) if closed else None)


def step(wire, server, i):
    params=PARAMS | {"query":QUERIES[i], "timeout":5}
    wire.search_params=params
    prior=set(wire.call_details)
    before=len(server.checks)
    count=len(wire.row.get("tools",[]))
    answer=wire.prompt(PROMPT+json.dumps(params),f"stalled-{i}")
    tools=wire.row["tools"][count:]
    arguments=[v for k,v in wire.call_details.items() if k not in prior]
    facts=history.facts_path(wire.work,wire.session).read_bytes().splitlines()
    results=[f["payload"] for f in map(json.loads,facts) if f["type"]=="tool.result"]
    require(len(results)==i+1,"result_count")
    payload=results[-1]
    output=(payload.get("receipt") or {}).get("output") or payload.get("output","")
    meta=json.loads(output)["metadata"]
    engine,=meta["engine_outcomes"]
    failure,=meta["engine_failures"]
    kind=failure.get("kind")
    return dict(calls=len(server.checks)-before, answer_ok=answer=="FAILED",
                safe=all(s not in output+answer for s in (KEY,PROJECT)),
                correct_args=arguments in ([params],[params | {"variant":"WebSearch"}]),
                tool_ok=[(t["name"],t["status"]) for t in tools]==[("web_search","failed")],
                selected=meta["selected_engines"]==["tavily"] and engine["shortcut"]=="tavily",
                kind=kind if kind in ("timeout","provider_invalid_response","provider_transport") else "other",
                matching=engine.get("failure_kind")==kind and
                         engine.get("retry_after_seconds")==failure.get("retry_after_seconds") and
                         engine.get("http_status")==failure.get("http_status"),
                duration_ms=engine.get("duration_ms"), outcome=engine.get("kind"), status=engine.get("http_status"),retry=engine.get("retry_after_seconds"),
                blocked=meta["retrieval_health"]["circuit_open_engine_count"])


def trial(binary,arm):
    row=dict(arm=arm,binary=sha(binary),utc=utc(),processes=[],steps=[])
    with tempfile.TemporaryDirectory(prefix="stalled-") as tmp, kimi.Meter(request_limit=12) as meter, \
            HTTPServer(("127.0.0.1",0),Stalled) as server:
        root=Path(tmp).resolve()
        work,env=kimi.isolated(root)
        overlay=Path(meter.overlay(root))
        require(overlay.resolve().is_relative_to(root),"overlay")
        with overlay.open("a") as f:
            print('\nsearch { engine { tavily { endpoint = "http://127.0.0.1:%d/search"' % server.server_port,file=f)
            print('api_key = "'+KEY+'" project = "'+PROJECT+'" } } }',file=f)
        env["ASTER_CONFIG"]=str(overlay)
        server.checks=[]
        server.closed=[]
        thread=threading.Thread(target=server.serve_forever,args=(.05,))
        thread.start()
        try:
            meter.start(dict(prompt=PROMPT))
            with launch(binary,env,work,[],"web_engine_tavily",row) as wire:
                for i in range(1):
                    result=step(wire,server,i)
                    row["steps"].append(result)
                    require(result["safe"] and result["correct_args"],"unexpected_response")
        except Exception as exc:
            row["failure"]=type(exc).__name__
        finally:
            server.shutdown()
            thread.join()
            row.update(closed_ms=server.closed,checks=server.checks,requests=meter.stop())
            row.pop("processes")
    return row


def passed(row):
    if "failure" in row or row["checks"]!=[True] or len(row["steps"])!=1:
        return False
    s,=row["steps"]
    calls=row["requests"]
    return (all(s[k] is True for k in ("safe","answer_ok","correct_args","selected","tool_ok","matching"))
            and s["kind"]=="timeout" and s["outcome"]=="timeout" and s["calls"]==1 and s["blocked"]==0
            and len(row["closed_ms"])==1 and isinstance(row["closed_ms"][0],(int,float))
            and 4500 <= row["closed_ms"][0] < 5100 and 4500 <= s["duration_ms"] < 5100
            and [c.get("finish") for c in calls if c.get("stream")]==["tool_calls","stop"]
            and all(c.get("model")==kimi.MODEL==c.get("returned_model") and c.get("status")==200
                    and c.get("sent_finish") and c.get("sent_usage") and not c.get("error")
                    and c.get("request_sha256") and c.get("response_sha256") for c in calls))


def audit(root):
    rows={a:json.loads((root/(a+".json")).read_bytes(), object_pairs_hook=unique) for a in "AB"}
    require(rows["A"]["binary"]!=rows["B"]["binary"] and all(r["arm"]==a for a,r in rows.items()),"arms")
    return dict(schema="aster.k.tavily-body.v1", model=kimi.SELECTED, endpoint="loopback", release_eligible=False,
                trials={a:sha(root/(a+".json")) for a in rows},runner=sha(Path(__file__)),meter=sha(Path(kimi.__file__)),
                passed={a:passed(r) for a,r in rows.items()},usage={a:token_ledger(r["requests"]) for a,r in rows.items()},
                cost=cost_bound(*(units(rows[a]["requests"]) for a in "AB")))


if __name__=="__main__":
    p=argparse.ArgumentParser()
    p.add_argument("--live",type=Path,nargs=2)
    p.add_argument("out",type=Path)
    args=p.parse_args()
    if args.live:
        args.out.mkdir(mode=0o700,parents=True)
        for arm,binary in zip("AB",args.live,strict=True):
            r=trial(binary.resolve(strict=True),arm)
            print(arm,r["closed_ms"],r["steps"],r.get("failure"),flush=True)
            dump(args.out/(arm+".json"),r)
            require(not any(c.get("status") in (401,402,403) for c in r["requests"]),"auth")
        dump(args.out/"report.json",audit(args.out))
    result=audit(args.out)
    require(result==json.loads((args.out/"report.json").read_bytes()),"changed_report")
    print(result["passed"],result["cost"]["upper_B_over_A"])
    if args.live and not all(result["passed"].values()):
        raise SystemExit(1)
