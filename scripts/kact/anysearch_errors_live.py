"""HTTP 200 application errors and next-turn circuit behavior. No real AnySearch calls."""
import argparse
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
from pathlib import Path
import tempfile
import threading

import kimi
from candidate import dump
from live_features import launch, history, require
from paired_report import units, cost_bound, token_ledger
from paired_run import utc
from qualification import unique
from anysearch_live import KEY, PROJECT, PARAMS
from toolchain import sha

QUERIES = ("cedar sample", "spruce sample")
PROMPT = "Call web_search once with these exact arguments. No retries or other tools. Reply only FAILED on tool failure or OK on success. Arguments: "


CASES = {"rpc":"provider_rate_limited", "tool":"provider_authentication", "nested":"provider_quota"}
ORDER = [(case,arm) for case,arms in zip(CASES,("AB","BA","AB"),strict=True) for arm in arms]


class Limited(BaseHTTPRequestHandler):
    def log_message(self,*args):
        pass

    def do_POST(self):
        self.connection.settimeout(5)
        self.server.checks.append(False)
        size=int(self.headers.get("Content-Length",0))
        if self.path != "/search" or not 0 < size < 8192:
            self.send_error(400)
            return
        data=json.loads(self.rfile.read(size),object_pairs_hook=unique)
        self.server.checks[-1]=(self.headers.get("Authorization")=="Bearer "+KEY
            and not self.headers.get("X-Project-Id") and not self.headers.get("X-Tavily-Access-Mode")
            and data.get("method")=="tools/call" and data.get("jsonrpc")=="2.0"
            and data.get("params",{}).get("arguments",{}).get("query")==QUERIES[0])
        reply = dict(jsonrpc="2.0", id=data["id"])
        self.send_response(200)
        if self.server.case=="rpc":
            self.send_header("Retry-After","120")
            reply["error"] = dict(code=-32001, message="Rate limit exceeded "+KEY)
        elif self.server.case=="tool":
            reply["result"] = dict(isError=True, content=[dict(type="text", text="Invalid API key "+KEY)])
        else:
            reply["result"] = dict(structuredContent=dict(data=dict(message="Quota exhausted "+KEY)))
        body=json.dumps(reply).encode()
        self.send_header("Content-Type","application/json")
        self.send_header("Content-Length",str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def step(wire, server, i):
    params=PARAMS | {"query":QUERIES[i]}
    wire.search_params=params
    prior=set(wire.call_details)
    before=len(server.checks)
    count=len(wire.row.get("tools",[]))
    answer=wire.prompt(PROMPT+json.dumps(params),f"limited-{i}")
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
                selected=meta["selected_engines"]==["anysearch"] and engine["shortcut"]=="anysearch",
                kind=kind if kind in (*CASES.values(),"provider_invalid_response","circuit_open") else "other",
                matching=engine.get("failure_kind")==kind and
                         engine.get("retry_after_seconds")==failure.get("retry_after_seconds") and
                         engine.get("http_status")==failure.get("http_status"),
                status=engine.get("http_status"),retry=engine.get("retry_after_seconds"),
                blocked=meta["retrieval_health"]["circuit_open_engine_count"])


def trial(binary,arm,case):
    row=dict(arm=arm,case=case,binary=sha(binary),utc=utc(),processes=[],steps=[])
    with tempfile.TemporaryDirectory(prefix="limited-") as tmp, kimi.Meter(request_limit=12) as meter, \
            HTTPServer(("127.0.0.1",0),Limited) as server:
        root=Path(tmp).resolve()
        work,env=kimi.isolated(root)
        overlay=Path(meter.overlay(root))
        require(overlay.resolve().is_relative_to(root),"overlay")
        with overlay.open("a") as f:
            print('\nsearch { engine { anysearch { endpoint = "http://127.0.0.1:%d/search"' % server.server_port,file=f)
            print('api_key = "'+KEY+'" } } }',file=f)
        env["ASTER_CONFIG"]=str(overlay)
        server.case=case
        server.checks=[]
        thread=threading.Thread(target=server.serve_forever,args=(.05,))
        thread.start()
        try:
            meter.start(dict(prompt=PROMPT))
            with launch(binary,env,work,[],"web_engine_anysearch",row) as wire:
                for i in range(2):
                    result=step(wire,server,i)
                    row["steps"].append(result)
                    require(result["safe"] and result["correct_args"],"unexpected_response")
        except Exception as exc:
            row["failure"]=type(exc).__name__
        finally:
            server.shutdown()
            thread.join()
            row.update(checks=server.checks,requests=meter.stop())
            row.pop("processes")
    return row


def passed(row):
    if "failure" in row or row["checks"]!=[True] or len(row["steps"])!=2:
        return False
    first,second=row["steps"]
    calls=row["requests"]
    retry = row["case"]=="rpc"
    bound = 132 if retry else 990
    return (all(all(s[k] is True for k in ("safe","answer_ok","correct_args","selected","tool_ok","matching"))
                for s in row["steps"]) and first["kind"]==CASES[row["case"]] and first["status"] is None
            and first["retry"]==(120 if retry else None) and first["calls"]==1 and first["blocked"]==0
            and second["kind"]=="circuit_open" and second["calls"]==0 and second["blocked"]==1
            and type(second["retry"]) is int and 0 < second["retry"] <= bound
            and [c.get("finish") for c in calls if c.get("stream")]==["tool_calls","stop"]*2
            and all(c.get("model")==kimi.MODEL==c.get("returned_model") and c.get("status")==200
                    and c.get("sent_finish") and c.get("sent_usage") and not c.get("error")
                    and c.get("request_sha256") and c.get("response_sha256") for c in calls))


def audit(root):
    rows=json.loads((root/"trials.json").read_bytes(), object_pairs_hook=unique)
    require([(r["case"],r["arm"]) for r in rows]==ORDER,"order")
    binaries={a:{r["binary"] for r in rows if r["arm"]==a} for a in "AB"}
    require(all(len(x)==1 for x in binaries.values()) and binaries["A"]!=binaries["B"],"arms")
    calls={a:[c for r in rows if r["arm"]==a for c in r["requests"]] for a in "AB"}
    return dict(schema="aster.k.anysearch-errors.v1",model=kimi.SELECTED,endpoint="loopback",release_eligible=False,
                trials=sha(root/"trials.json"),runner=sha(Path(__file__)),meter=sha(Path(kimi.__file__)),
                passed=[passed(r) for r in rows],usage={a:token_ledger(c) for a,c in calls.items()},
                cost=cost_bound(*(units(calls[a]) for a in "AB")))


if __name__=="__main__":
    p=argparse.ArgumentParser()
    p.add_argument("--live",type=Path,nargs=2)
    p.add_argument("out",type=Path)
    args=p.parse_args()
    if args.live:
        args.out.mkdir(mode=0o700,parents=True)
        rows=[]
        for case,arm in ORDER:
            binary=args.live[arm=="B"]
            r=trial(binary.resolve(strict=True),arm,case)
            print(case,arm,r["steps"],r.get("failure"),flush=True)
            rows.append(r)
            require(not any(c.get("status") in (401,402,403) for c in r["requests"]),"auth")
        dump(args.out/"trials.json",rows)
        dump(args.out/"report.json",audit(args.out))
    result=audit(args.out)
    require(result==json.loads((args.out/"report.json").read_bytes()),"changed_report")
    print(result["passed"],result["cost"]["upper_B_over_A"])
    if args.live and not all(result["passed"]):
        raise SystemExit(1)
