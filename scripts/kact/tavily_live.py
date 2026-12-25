"""Real Kimi ACP A/B. Only the Tavily endpoint is a local synthetic fixture."""
import argparse
import json
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

import kimi
from candidate import dump
from live_features import history, launch, require
from paired_report import units, cost_bound, token_ledger
from paired_run import utc
from qualification import unique
from toolchain import sha

LINK = "https://example.org/test/cedar"
PROMPT = "Use web_search once with exactly these arguments and no other tools. "
KEY = "synthetic-search-token"
PROJECT = "synthetic-search-project"
PARAMS = dict(query="silver cedar", engines=["tavily"], limit=1, format="json")


class Endpoint(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        self.connection.settimeout(4)
        size = int(self.headers.get("Content-Length", 0))
        if self.path != "/search" or not 0 < size < 8192:
            self.server.checks.append(False)
            self.send_error(400)
            return
        data = json.loads(self.rfile.read(size), object_pairs_hook=unique)
        h = self.headers
        auth = h.get("Authorization")
        if self.server.auth:
            valid = auth == "Bearer "+KEY and h.get("X-Project-Id") == PROJECT and not h.get("X-Tavily-Access-Mode")
        else:
            valid = not auth and not h.get("X-Project-Id") and h.get("X-Tavily-Access-Mode") == "keyless"
        self.server.checks.append(bool(valid and not h.get("Cookie") and data.get("query") == PARAMS["query"]
            and data.get("max_results")==10 and data.get("include_raw_content")=="text"
            and data.get("topic")=="general" and data.get("search_depth")=="basic"
            and data.get("include_answer") is False and KEY not in str(data) and PROJECT not in str(data)))
        body = json.dumps({"results":[dict(url=LINK, title="Juniper-742", content="Public example",
                                         raw_content="Public example full text", score=0.85)]}).encode()
        self.send_response(200)
        self.send_header("Content-Type","application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def trial(binary, arm, auth):
    row = dict(arm=arm, auth=auth, binary=sha(binary), utc=utc(), processes=[])
    with tempfile.TemporaryDirectory(prefix="aster-tavily-") as tmp, kimi.Meter(request_limit=8) as meter, \
            HTTPServer(("127.0.0.1",0),Endpoint) as server:
        server.auth,server.checks=auth,[]
        root=Path(tmp).resolve()
        work,env=kimi.isolated(root)
        overlay=Path(meter.overlay(root))
        require(overlay.resolve().is_relative_to(root),"overlay")
        with overlay.open("a") as f:
            print('\nsearch { engine { tavily { endpoint = "http://127.0.0.1:%d/search"' % server.server_port,file=f)
            if auth:
                print('api_key = "'+KEY+'" project = "'+PROJECT+'"',file=f)
            print('} } }',file=f)
        env["ASTER_CONFIG"]=str(overlay)
        thread=threading.Thread(target=server.serve_forever,args=(.05,))
        thread.start()
        try:
            meter.start(dict(prompt=PROMPT))
            with launch(binary,env,work,[],"web_engine_tavily",row) as wire:
                wire.search_params=PARAMS
                answer=wire.prompt(PROMPT+"Reply with only the first result title or FAILED on error. Arguments: "
                                   +json.dumps(PARAMS),"tavily")
                events=history.facts_path(work,wire.session).read_bytes().splitlines()
                payload,=[f["payload"] for f in map(json.loads,events) if f["type"]=="tool.result"]
                output=(payload.get("receipt") or {}).get("output") or payload.get("output","")
                meta=json.loads(output).get("metadata") or {}
                engines=meta.get("engine_outcomes") or []
                row.update(correct_args=list(wire.call_details.values()) in ([PARAMS],[PARAMS | {"variant":"WebSearch"}]),
                           answer_ok=answer=="Juniper-742", safe=all(s not in output+answer for s in (KEY,PROJECT)),
                           tool_ok=[(t["name"],t["status"]) for t in wire.row["tools"]]==[("web_search","completed")],
                           selected=meta.get("selected_engines")==["tavily"], url=LINK in output,
                           engine_ok=len(engines)==1 and engines[0].get("shortcut")=="tavily"
                           and engines[0].get("provider")=="tavily" and engines[0].get("kind")=="success")
        except Exception as exc:
            row["failure"]=type(exc).__name__
        finally:
            server.shutdown()
            thread.join()
            row.update(checks=server.checks,requests=meter.stop())
            row.pop("processes")
    return row


def passed(row):
    calls=row["requests"]
    return ("failure" not in row and row["checks"]==[True]
            and all(row[k] is True for k in ("correct_args","answer_ok","safe","tool_ok","selected","url","engine_ok"))
            and [c.get("finish") for c in calls if c.get("stream")]==["tool_calls","stop"]
            and all(c.get("model")==kimi.MODEL==c.get("returned_model") and c.get("status")==200
                    and c.get("sent_usage") and c.get("sent_finish") and not c.get("error")
                    and c.get("request_sha256") and c.get("response_sha256") for c in calls))


def audit(root):
    rows=json.loads((root/"trials.json").read_bytes(),object_pairs_hook=unique)
    require([(r["arm"],r["auth"]) for r in rows]==[("A",False),("B",False),("B",True),("A",True)],"order")
    require(rows[0]["binary"]==rows[3]["binary"]!=rows[1]["binary"]==rows[2]["binary"],"arms")
    calls={a:[c for r in rows if r["arm"]==a for c in r["requests"]] for a in "AB"}
    return dict(schema="aster.k.tavily.v1", model=kimi.SELECTED, endpoint="loopback",release_eligible=False,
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
        for auth,order in [(False,"AB"),(True,"BA")]:
            for a in order:
                row=trial(args.live[a=="B"].resolve(strict=True),a,auth)
                rows.append(row)
                print({k:v for k,v in row.items() if k!="requests"},flush=True)
                require(not any(c.get("status") in (401,402,403) for c in row["requests"]),"auth")
        dump(args.out/"trials.json",rows)
        dump(args.out/"report.json",audit(args.out))
    r=audit(args.out)
    require(r==json.loads((args.out/"report.json").read_bytes()),"changed_summary")
    print(r["passed"],r["cost"]["upper_B_over_A"])
    if args.live and not all(r["passed"]):
        raise SystemExit(1)
