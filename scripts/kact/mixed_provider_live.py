"""Real Kimi calls, two isolated search endpoints, one synthetic key per trial."""
import argparse
import json
from http.server import HTTPServer
from pathlib import Path
import tempfile
import threading

import kimi
import tavily_live as provider
import anysearch_live as other
from candidate import dump
from live_features import history, launch, require
from paired_report import units, cost_bound, token_ledger
from paired_run import utc
from qualification import unique
from toolchain import sha


def trial(binary,arm,any_auth):
    row=dict(binary=sha(binary),arm=arm,any_auth=any_auth,utc=utc(),processes=[])
    with tempfile.TemporaryDirectory(prefix="tier-") as tmp, kimi.Meter(request_limit=8) as meter, \
            HTTPServer(("127.0.0.1",0),provider.Endpoint) as server, HTTPServer(("127.0.0.1",0),other.Endpoint) as second:
        server.auth,server.checks=not any_auth,[]
        second.auth,second.checks=any_auth,[]
        root=Path(tmp).resolve()
        work,env=kimi.isolated(root)
        overlay=Path(meter.overlay(root))
        require(overlay.resolve().is_relative_to(root),"overlay")
        with overlay.open("a") as f:
            print("\nsearch {",file=f)
            for name,listener in (("tavily",server),("anysearch",second)):
                print('engine "%s" { endpoint = "http://127.0.0.1:%d/search"' % (name,listener.server_port),file=f)
                if listener.auth:
                    print('api_key = "'+provider.KEY+'"',file=f)
                    if name=="tavily":
                        print('project = "'+provider.PROJECT+'"',file=f)
                print('}',file=f)
            print('}',file=f)
        env["ASTER_CONFIG"]=str(overlay)
        threads=[]
        for listener in (server,second):
            thread=threading.Thread(target=listener.serve_forever,args=(.05,))
            thread.start()
            threads.append(thread)
        params=provider.PARAMS | dict(engines=["tavily","anysearch"],limit=2)
        try:
            meter.start(dict(prompt=provider.PROMPT))
            with launch(binary,env,work,[],"web_engine_anysearch",row) as wire:
                wire.search_params=params
                answer=wire.prompt(provider.PROMPT+"Reply with only the first result title or FAILED on error. Arguments: "
                                   +json.dumps(params),"mixed")
                events=history.facts_path(work,wire.session).read_bytes().splitlines()
                payload,=[f["payload"] for f in map(json.loads,events) if f["type"]=="tool.result"]
                output=(payload.get("receipt") or {}).get("output") or payload.get("output","")
                meta=json.loads(output)["metadata"]
                engines=meta["engine_outcomes"]
                row.update(correct_args=list(wire.call_details.values()) in ([params],[params | {"variant":"WebSearch"}]),
                           answer_ok=answer=="Juniper-742",url=provider.LINK in output,
                           tools=[(t["name"]=="web_search" and t["status"]=="completed") for t in wire.row["tools"]],
                           selected=sorted(meta.get("selected_engines",[]))==sorted(params["engines"]),
                           safe=not any(x in output+answer for x in (provider.KEY,provider.PROJECT)),
                           api_ok=sorted(e.get("shortcut") for e in engines)==sorted(params["engines"])
                           and all(e.get("provider")==e.get("shortcut") and e.get("kind")=="success" for e in engines))
        except Exception as exc:
            row["failure"]=type(exc).__name__
        finally:
            for listener in (server,second):
                listener.shutdown()
            for thread in threads:
                thread.join()
            row.update(tavily=server.checks,anysearch=second.checks,requests=meter.stop())
            row.pop("processes")
    return row


def passed(r):
    return ("failure" not in r and r["tavily"]==[True] and r["anysearch"]==[True]
            and all(r[k] is True for k in ("correct_args","answer_ok","selected","api_ok","url","safe"))
            and r["tools"]==[True]
            and [c.get("finish") for c in r["requests"] if c.get("stream")]==["tool_calls","stop"]
            and all(c.get("model")==kimi.MODEL==c.get("returned_model") and c.get("status")==200
                    and c.get("sent_finish") and c.get("sent_usage") and not c.get("error")
                    and c.get("request_sha256") and c.get("response_sha256") for c in r["requests"]))


def audit(root):
    rows=json.loads((root/"trials.json").read_bytes(),object_pairs_hook=unique)
    require([(r["arm"],r["any_auth"]) for r in rows]==[("A",False),("B",False),("B",True),("A",True)],"order")
    require(rows[0]["binary"]==rows[3]["binary"]!=rows[1]["binary"]==rows[2]["binary"],"arms")
    calls={a:[c for r in rows if r["arm"]==a for c in r["requests"]] for a in "AB"}
    return dict(schema="aster.k.mixed-provider.v1", model=kimi.SELECTED, endpoint="loopback",release_eligible=False,
                trials=sha(root/"trials.json"),runner=sha(Path(__file__)),meter=sha(Path(kimi.__file__)),
                provider=sha(Path(provider.__file__)),anysearch=sha(Path(other.__file__)),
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
