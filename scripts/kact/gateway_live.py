"""Real Kimi ACP A/B. Only the Aster gateway endpoint is a local synthetic fixture."""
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
PARAMS = dict(query="silver cedar", engines=["aster"], limit=1, format="json")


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
        expected = dict(query=PARAMS["query"], limit=10, sources=["web"])
        self.server.checks.append(bool(auth=="Bearer "+KEY and not h.get("Cookie")
            and not h.get("X-Project-Id") and not h.get("X-Tavily-Access-Mode")
            and not h.get("X-AnySearch-Client") and data == expected))
        hit = dict(url=LINK, title="Juniper-742", description="Public example", markdown="Full article")
        results = [hit] if self.server.case=="flat" else dict(web=[hit])
        payload = dict(success=True, data=dict(results=results))
        if self.server.case=="quota":
            payload = dict(success=False, code="INSUFFICIENT_CREDITS", message="Quota exceeded "+KEY)
        body = json.dumps(payload).encode()
        self.send_response(200)
        self.send_header("Content-Type","application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


CASES = {"grouped":None, "flat":None, "quota":"provider_quota", "missing":"provider_authentication"}
ORDER = [(arm,case) for case,arms in zip(CASES, ("AB","BA","AB","BA"),strict=True) for arm in arms]


def trial(binary, arm, case):
    row = dict(arm=arm, case=case, binary=sha(binary), utc=utc(), processes=[])
    with tempfile.TemporaryDirectory(prefix="aster-aster-") as tmp, kimi.Meter(request_limit=8) as meter, \
            HTTPServer(("127.0.0.1",0),Endpoint) as server:
        server.case,server.checks=case,[]
        root=Path(tmp).resolve()
        work,env=kimi.isolated(root)
        overlay=Path(meter.overlay(root))
        require(overlay.resolve().is_relative_to(root),"overlay")
        with overlay.open("a") as f:
            print('\nsearch { engine { aster { endpoint = "http://127.0.0.1:%d/search"' % server.server_port,file=f)
            if case!="missing":
                print('api_key = "'+KEY+'" ',file=f)
            print('} } }',file=f)
        env.pop("ASTER_GATEWAY_KEY", None)
        env["ASTER_CONFIG"]=str(overlay)
        thread=threading.Thread(target=server.serve_forever,args=(.05,))
        thread.start()
        try:
            meter.start(dict(prompt=PROMPT))
            with launch(binary,env,work,[],"web_engine_aster",row) as wire:
                wire.search_params=PARAMS
                answer=wire.prompt(PROMPT+"Reply with only the first result title or FAILED on error. Arguments: "
                                   +json.dumps(PARAMS),"aster")
                events=history.facts_path(work,wire.session).read_bytes().splitlines()
                payload,=[f["payload"] for f in map(json.loads,events) if f["type"]=="tool.result"]
                output=(payload.get("receipt") or {}).get("output") or payload.get("output","")
                meta=json.loads(output).get("metadata") or {}
                engines=meta.get("engine_outcomes") or []
                expected = CASES[case]
                engine, = engines
                failure = engine.get("failure_kind")
                row.update(correct_args=list(wire.call_details.values()) in ([PARAMS],[PARAMS | {"variant":"WebSearch"}]),
                           answer_ok=answer==("FAILED" if expected else "Juniper-742"),
                           safe=all(s not in output+answer for s in (KEY,PROJECT)),
                           tool_ok=[(t["name"],t["status"]) for t in wire.row["tools"]]==[("web_search","failed" if expected else "completed")],
                           selected=meta.get("selected_engines")==["aster"], url=LINK in output,
                           kind=failure if failure in (*CASES.values(),"provider_invalid_response") else "other",
                           engine_ok=engine.get("shortcut")=="aster" and engine.get("provider")=="aster"
                           and engine.get("kind")==("failure" if expected else "success")
                           and (not expected or [e.get("kind") for e in meta["engine_failures"]]==[expected]))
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
    return ("failure" not in row and row["checks"]==([] if row["case"]=="missing" else [True])
            and row["kind"]==CASES[row["case"]] and row["url"] is (CASES[row["case"]] is None)
            and all(row[k] is True for k in ("correct_args","answer_ok","safe","tool_ok","selected","engine_ok"))
            and [c.get("finish") for c in calls if c.get("stream")]==["tool_calls","stop"]
            and all(c.get("model")==kimi.MODEL==c.get("returned_model") and c.get("status")==200
                    and c.get("sent_usage") and c.get("sent_finish") and not c.get("error")
                    and c.get("request_sha256") and c.get("response_sha256") for c in calls))


def audit(root):
    rows=json.loads((root/"trials.json").read_bytes(),object_pairs_hook=unique)
    require([(r["arm"],r["case"]) for r in rows]==ORDER,"order")
    binaries = {a:{r["binary"] for r in rows if r["arm"]==a} for a in "AB"}
    require(all(len(b)==1 for b in binaries.values()) and binaries["A"]!=binaries["B"],"arms")
    calls={a:[c for r in rows if r["arm"]==a for c in r["requests"]] for a in "AB"}
    return dict(schema="aster.k.gateway.v1", model=kimi.SELECTED, endpoint="loopback",release_eligible=False,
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
        for a,case in ORDER:
            row=trial(args.live[a=="B"].resolve(strict=True),a,case)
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
