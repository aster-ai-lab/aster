"""Meter real Kimi ACP turns against three isolated provider fixtures."""
import argparse
import importlib.util
import json
import tempfile
import threading
from contextlib import ExitStack
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

import kimi
from candidate import dump
from live_features import history, launch, require
from paired_report import units, cost_bound, token_ledger
from paired_run import utc
from qualification import unique
from toolchain import sha

NAMES = ("aster", "anysearch", "tavily")
ORDER = [(a, case) for case, arms in (("missing","AB"), ("unauthorized","BA"), ("all","AB"), ("quota","BA"), ("grouped","AB"), ("flat","BA")) for a in arms]
PROMPT = ("Call web_search exactly once with the JSON arguments below. Do not retry, change engines, "
          "or call other tools. Reply with only the first result title if any result is returned. "
          "Otherwise reply only FAILED. Arguments: ")


def fixture(name):
    # Separate namespaces keep each original server's header and body checks intact.
    path = Path(__file__).with_name(("gateway" if name=="aster" else name)+"_live.py")
    spec = importlib.util.spec_from_file_location("fixture_"+name, path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    mod.KEY += "-"+name
    mod.LINK += "/"+name
    return mod


FIXTURES = {name:fixture(name) for name in NAMES}


class Unauthorized(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        self.connection.settimeout(4)
        size = int(self.headers.get("Content-Length",0))
        key = FIXTURES["aster"].KEY
        ok = (self.path=="/search" and self.headers.get_all("Authorization")==["Bearer "+key]
              and not self.headers.get("Cookie") and not self.headers.get("X-Project-Id")
              and 0<size<8192 and json.loads(self.rfile.read(size),object_pairs_hook=unique)
              ==dict(query="silver cedar",limit=10,sources=["web"]))
        self.server.checks.append(ok)
        body = json.dumps(dict(code="INVALID_API_KEY",message="Invalid credential "+key)).encode()
        self.send_response(401)
        self.send_header("Content-Type","application/json")
        self.send_header("Content-Length",str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def names_for(case):
    return NAMES if case in ("all","quota") else NAMES[:1]


def trial(binary, arm, case):
    names = names_for(case)
    params = dict(query="silver cedar", engines=list(names), limit=len(names), format="json")
    row = dict(arm=arm, binary=sha(binary), case=case, utc=utc(), processes=[])
    with tempfile.TemporaryDirectory(prefix="gateway-mix-") as tmp, kimi.Meter(request_limit=8) as meter, ExitStack() as stack:
        root = Path(tmp).resolve()
        work,env = kimi.isolated(root)
        env.pop("ASTER_GATEWAY_KEY",None)
        overlay = Path(meter.overlay(root))
        require(overlay.resolve().is_relative_to(root),"overlay")
        env["ASTER_CONFIG"] = str(overlay)
        checks = {}
        with overlay.open("a") as f:
            print("\nsearch {",file=f)
            for name in names:
                mod = FIXTURES[name]
                srv = stack.enter_context(HTTPServer(("127.0.0.1",0),Unauthorized if case=="unauthorized" else mod.Endpoint))
                srv.case, srv.auth, srv.checks = case, case!="missing", []
                checks[name] = srv.checks
                thread = threading.Thread(target=srv.serve_forever,args=(.05,))
                thread.start()
                stack.callback(thread.join)
                stack.callback(srv.shutdown)
                print('engine "%s" { endpoint = "http://127.0.0.1:%d/search"' % (name,srv.server_port),file=f)
                if srv.auth:
                    print('api_key = "'+mod.KEY+'"',file=f)
                    if name=="tavily":
                        print('project = "'+mod.PROJECT+'"',file=f)
                print('}',file=f)
            print('}',file=f)
        try:
            meter.start(dict(prompt=PROMPT))
            with launch(binary,env,work,[],"web_engine_aster",row) as wire:
                wire.search_params = params
                answer = wire.prompt(PROMPT+json.dumps(params),"gateway")
                events = history.facts_path(work,wire.session).read_bytes().splitlines()
                results = [f["payload"] for f in map(json.loads,events) if f["type"]=="tool.result"]
                status = "failed" if case in ("missing","unauthorized") else "completed"
                row.update(results=len(results), calls=len(wire.call_details),
                           correct_args=list(wire.call_details.values()) in ([params],[params | {"variant":"WebSearch"}]),
                           answer_ok=answer==("FAILED" if status=="failed" else "Juniper-742"),
                           tool_ok=[(t["name"],t["status"]) for t in wire.row["tools"]]==[("web_search",status)])
                payload, = results
                output = (payload.get("receipt") or {}).get("output") or payload.get("output","")
                row.update(safe=all(s not in answer+output for m in FIXTURES.values() for s in (m.KEY,m.PROJECT)),
                           links=[name for name,m in FIXTURES.items() if m.LINK in output])
                meta = json.loads(output).get("metadata") or {}
                engines = meta.get("engine_outcomes") or []
                failures = meta.get("engine_failures") or []
                expected = {"missing":"provider_not_ready","unauthorized":"provider_authentication","quota":"provider_quota"}.get(case)
                setup = case=="missing"
                attempted = () if setup else names
                row.update(setup_shape=(not setup or failures==[dict(engine="aster",provider=None,
                                kind="provider_not_ready",transient=False,retry_after_seconds=None)]),
                           unauthorized_shape=(case!="unauthorized" or (len(engines)==1 and
                                engines[0].get("result_count")==0 and ("http_status" not in engines[0] or engines[0]["http_status"]==401))),
                           outcomes=len(engines), failures=len(failures),
                           selected=sorted(meta.get("selected_engines",[]))==sorted(names),
                           kinds=[f["kind"] if f.get("kind") in ("provider_not_ready","provider_authentication","provider_quota",
                                  "provider_invalid_request","provider_invalid_response") else "other" for f in failures],
                           api_ok=sorted(e["shortcut"] for e in engines)==sorted(attempted)
                           and all(e.get("provider")==e["shortcut"] and (
                               e.get("kind")=="failure" and e.get("failure_kind")==expected
                               if expected and e["shortcut"]=="aster" else e.get("kind")=="success") for e in engines))
        except Exception as exc:
            row["failure"] = type(exc).__name__
        finally:
            row.update(checks=checks,requests=meter.stop())
            row.pop("processes")
    return row


def passed(row):
    case = row["case"]
    expected = {"missing":["provider_not_ready"],"unauthorized":["provider_authentication"],
                "quota":["provider_quota"]}.get(case,[])
    names = names_for(case)
    return ("failure" not in row and row["results"]==row["calls"]==1
            and row["checks"]==({"aster":[]} if case=="missing" else {n:[True] for n in names})
            and row["links"]==list(names[1:] if expected else names)
            and row["kinds"]==expected
            and all(row[k] is True for k in ("setup_shape","unauthorized_shape","answer_ok","correct_args","tool_ok","safe","selected","api_ok"))
            and [c.get("finish") for c in row["requests"] if c.get("stream")]==["tool_calls","stop"]
            and all(c.get("model")==kimi.MODEL==c.get("returned_model") and c.get("status")==200
                    and c.get("sent_finish") and c.get("sent_usage") and not c.get("error")
                    and c.get("request_sha256") and c.get("response_sha256") for c in row["requests"]))


def audit(root):
    rows = json.loads((root/"trials.json").read_bytes(),object_pairs_hook=unique)
    require([(r["arm"],r["case"]) for r in rows]==ORDER,"order")
    arms = [{r["binary"] for r in rows if r["arm"]==a} for a in "AB"]
    require(all(len(s)==1 for s in arms) and arms[0]!=arms[1],"arms")
    calls = {a:[c for r in rows if r["arm"]==a for c in r["requests"]] for a in "AB"}
    return dict(schema="aster.k.gateway-readiness.v1",model=kimi.SELECTED,endpoint="loopback",release_eligible=False,
                trials=sha(root/"trials.json"),runner=sha(Path(__file__)),meter=sha(Path(kimi.__file__)),
                fixtures={n:sha(Path(m.__file__)) for n,m in FIXTURES.items()},
                passed=[passed(r) for r in rows],usage={a:token_ledger(c) for a,c in calls.items()},
                cost=cost_bound(*(units(calls[a]) for a in "AB")))


if __name__=="__main__":
    p = argparse.ArgumentParser()
    p.add_argument("--live",type=Path,nargs=2)
    p.add_argument("out",type=Path)
    args = p.parse_args()
    if args.live:
        args.out.mkdir(mode=0o700,parents=True)
        rows = []
        for a,case in ORDER:
            row = trial(args.live[a=="B"].resolve(strict=True),a,case)
            rows.append(row)
            print({k:v for k,v in row.items() if k!="requests"},flush=True)
            require(not any(c.get("status") in (401,402,403) for c in row["requests"]),"auth")
        dump(args.out/"trials.json",rows)
        dump(args.out/"report.json",audit(args.out))
    report = audit(args.out)
    require(report==json.loads((args.out/"report.json").read_bytes(),object_pairs_hook=unique),"changed_summary")
    print(report["passed"],report["cost"]["upper_B_over_A"])
    if args.live and not all(report["passed"]):
        raise SystemExit(1)
