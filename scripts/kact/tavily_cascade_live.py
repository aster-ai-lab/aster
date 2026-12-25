"""Real model, local provider and rejecting HTTP proxy, no external search."""
import argparse
import json
from http.server import HTTPServer
from pathlib import Path
import socketserver
import tempfile
import threading

import kimi
import tavily_live as provider
import search_circuit
from candidate import dump
from live_features import history, launch, require
from paired_report import units, cost_bound, token_ledger
from paired_run import utc
from qualification import unique
from toolchain import sha


class Api(provider.Endpoint):
    def do_POST(self):
        self.server.order.append("api")
        super().do_POST()


class Proxy(search_circuit.Reject):
    def handle(self):
        self.server.order.append("http")
        super().handle()


def trial(binary,arm,http_first):
    row=dict(binary=sha(binary),arm=arm,http_first=http_first,utc=utc(),processes=[])
    with tempfile.TemporaryDirectory(prefix="tier-") as tmp, kimi.Meter(request_limit=8) as meter, \
            HTTPServer(("127.0.0.1",0),Api) as server, socketserver.TCPServer(("127.0.0.1",0),Proxy) as proxy:
        server.auth,server.checks=False,[]
        proxy.invalid=proxy.connections=0
        server.order=proxy.order=[]
        root=Path(tmp).resolve()
        work,env=kimi.isolated(root)
        overlay=Path(meter.overlay(root))
        require(overlay.resolve().is_relative_to(root),"overlay")
        with overlay.open("a") as f:
            print("\nsearch {",file=f)
            if http_first:
                print('cascade_order = ["http", "api"]',file=f)
            print('engine { wiki {} tavily { endpoint = "http://127.0.0.1:%d/search" } } }' % server.server_port,file=f)
        env["ASTER_CONFIG"]=str(overlay)
        threads=[]
        for listener in (server,proxy):
            thread=threading.Thread(target=listener.serve_forever,args=(.05,))
            thread.start()
            threads.append(thread)
        params=provider.PARAMS | dict(engines=["tavily","wiki"],proxy="http://127.0.0.1:%d"%proxy.server_address[1])
        try:
            meter.start(dict(prompt=provider.PROMPT))
            with launch(binary,env,work,[],"web_http_proxy",row) as wire:
                wire.search_params=params
                answer=wire.prompt(provider.PROMPT+"Reply with only the first result title or FAILED on error. Arguments: "
                                   +json.dumps(params),"cascade")
                events=history.facts_path(work,wire.session).read_bytes().splitlines()
                payload,=[f["payload"] for f in map(json.loads,events) if f["type"]=="tool.result"]
                output=(payload.get("receipt") or {}).get("output") or payload.get("output","")
                meta=json.loads(output)["metadata"]
                engines=meta["engine_outcomes"]
                row.update(correct_args=list(wire.call_details.values()) in ([params],[params | {"variant":"WebSearch"}]),
                           answer_ok=answer=="Juniper-742",url=provider.LINK in output,
                           tools=[(t["name"]=="web_search" and t["status"]=="completed") for t in wire.row["tools"]],
                           selected=meta.get("selected_engines")==params["engines"],
                           results=[(e.get("shortcut") if e.get("shortcut") in params["engines"] else "other") for e in engines],
                           api_ok=any(e.get("provider")=="tavily" and e.get("kind")=="success" for e in engines))
        except Exception as exc:
            row["failure"]=type(exc).__name__
        finally:
            for listener in (server,proxy):
                listener.shutdown()
            for thread in threads:
                thread.join()
            row.update(checks=server.checks,order=server.order,invalid=proxy.invalid,
                       connections=proxy.connections,requests=meter.stop())
            row.pop("processes")
    return row


def passed(r):
    first=r["http_first"]
    return ("failure" not in r and r["checks"]==[True] and r["invalid"]==0 and r["connections"]==int(first)
            and r["order"]==(["http","api"] if first else ["api"])
            and r["results"]==(["wiki","tavily"] if first else ["tavily"])
            and all(r[k] is True for k in ("correct_args","answer_ok","selected","api_ok","url"))
            and r["tools"]==[True]
            and [c.get("finish") for c in r["requests"] if c.get("stream")]==["tool_calls","stop"]
            and all(c.get("model")==kimi.MODEL==c.get("returned_model") and c.get("status")==200
                    and c.get("sent_finish") and c.get("sent_usage") and not c.get("error")
                    and c.get("request_sha256") and c.get("response_sha256") for c in r["requests"]))


def audit(root):
    rows=json.loads((root/"trials.json").read_bytes(),object_pairs_hook=unique)
    require([(r["arm"],r["http_first"]) for r in rows]==[("A",False),("B",False),("B",True),("A",True)],"order")
    require(rows[0]["binary"]==rows[3]["binary"]!=rows[1]["binary"]==rows[2]["binary"],"arms")
    calls={a:[c for r in rows if r["arm"]==a for c in r["requests"]] for a in "AB"}
    return dict(schema="aster.k.tavily-cascade.v1", model=kimi.SELECTED, endpoint="loopback",release_eligible=False,
                trials=sha(root/"trials.json"),runner=sha(Path(__file__)),meter=sha(Path(kimi.__file__)),
                provider=sha(Path(provider.__file__)),proxy=sha(Path(search_circuit.__file__)),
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
        for first,order in [(False,"AB"),(True,"BA")]:
            for a in order:
                row=trial(args.live[a=="B"].resolve(strict=True),a,first)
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
