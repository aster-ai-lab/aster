"""Meter a loopback-only cloud search reference and a K candidate through real Kimi ACP."""
import argparse
import cloud_reference
from cloud_reference import reference, endpoint, PORT, PROVIDERS
import json
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
import tempfile
import threading

import kimi
from candidate import dump
from live_features import history, launch, require
from paired_report import cost_bound, token_ledger, units
from paired_run import utc
from qualification import unique
from toolchain import sha

KEY = {name:"synthetic-"+name+"-fixture-key" for name in PROVIDERS}
LINK = "https://example.org/test/cedar"
PARAMS = dict(query="silver cedar", limit=1, format="json", full_text_bytes=512)
PROMPT = ("Call web_search exactly once with exactly the following JSON arguments. Never retry or use "
          "other tools. Return only the first result title, or FAILED if unsuccessful. Arguments: ")
CASES = dict(missing="provider_not_ready", web=None, permission="provider_permission",
             quota="provider_quota", unauthorized="provider_authentication", rate="provider_rate_limited")
ORDER = [(arm,provider,case) for j,provider in enumerate(PROVIDERS) for i,case in enumerate(CASES)
         for arm in ("AB" if (i+j)%2==0 else "BA")]


def fixture(provider,case):
    ali = provider=="aliyun"
    if case=="web":
        fields = dict(title="Juniper-742")
        if ali:
            return 200,dict(pageItems=[dict(fields,link=LINK,snippet="Cedar evidence 306",rerankScore=0.9)])
        page = dict(fields,url=LINK,passage="Cedar evidence 306",score=0.9)
        return 200,dict(Response=dict(Pages=["broken",json.dumps(page)]))
    status = {"quota":200,"permission":400,"rate":429,"unauthorized":401}[case]
    message = "Rejected "+KEY[provider]
    if ali:
        code = dict(quota="Retrieval.Arrears",permission="Retrieval.NotAuthorised",
                    unauthorized="InvalidAccessKeyId.NotFound",rate="Retrieval.Throttling.User")[case]
        return status,dict(code=code,message=message)
    code = dict(quota="ResourceUnavailable",permission="ResourceNotFound",
                unauthorized="AuthFailure",rate="RequestLimitExceeded")[case]
    return status,dict(Response=dict(Error=dict(Code=code,Message=message)))


def request_body(provider):
    if provider == "tencent":
        return dict(Query=PARAMS["query"],Mode=0)
    return dict(query=PARAMS["query"],timeRange="NoLimit",engineType="LiteAdvanced",
                contents=dict(mainText=False,markdownText=False,summary=False,rerankScore=True),
                advancedParams=dict(numResults="10"))


def canonical(data):
    return json.dumps(data,sort_keys=True,allow_nan=False)



class Endpoint(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        self.connection.settimeout(4)
        self.server.checks.append(False)
        provider = self.server.provider
        n = int(self.headers.get("Content-Length","0"))
        if not 0<n<8192:
            self.send_error(400)
            return
        payload = json.loads(self.rfile.read(n),object_pairs_hook=unique)
        self.server.checks[-1] = (self.path=="/"+provider and
            self.headers.get_all("Authorization")==["Bearer "+KEY[provider]] and
            not any(k in self.headers for k in ("Cookie","x-api-key","X-Project-Id","X-AnySearch-Client",
                                                  "X-Tavily-Access-Mode","Transfer-Encoding")) and
            canonical(payload)==canonical(request_body(provider)))
        status,reply = fixture(provider,self.server.case)
        body = json.dumps(reply).encode()
        self.send_response(status)
        self.send_header("Content-Type","application/json")
        self.send_header("Content-Length",str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def trial(binary,arm,provider,case):
    params = dict(PARAMS, engines=[provider])
    row = dict(arm=arm,provider=provider,case=case,binary=sha(binary),utc=utc(),processes=[])
    with tempfile.TemporaryDirectory(prefix="cloud-search-") as tmp, kimi.Meter(request_limit=8) as meter, \
            HTTPServer(("127.0.0.1",PORT),Endpoint) as server:
        root = Path(tmp).resolve()
        work,env = kimi.isolated(root)
        env.pop("TENCENTCLOUD_WSA_APIKEY",None)
        env.pop("ALIYUN_IQS_API_KEY",None)
        overlay = Path(meter.overlay(root))
        require(overlay.resolve().is_relative_to(root),"overlay")
        with overlay.open("a") as f:
            print('\nsearch {',file=f)
            for name in PROVIDERS:
                print('engine "'+name+'" { endpoint = "'+endpoint(name)+'"',file=f)
                if case!="missing" or name!=provider:
                    print('api_key = "'+KEY[name]+'"',file=f)
                print('}',file=f)
            print('}',file=f)
        server.provider = provider
        env["ASTER_CONFIG"] = str(overlay)
        server.case,server.checks = case,[]
        thread = threading.Thread(target=server.serve_forever,args=(.05,))
        thread.start()
        try:
            meter.start(dict(prompt=PROMPT))
            with launch(binary,env,work,[],"web_engine_"+provider,row) as wire:
                wire.search_params = params
                answer = wire.prompt(PROMPT+json.dumps(params),provider)
                events = history.facts_path(work,wire.session).read_bytes().splitlines()
                payload, = [f["payload"] for f in map(json.loads,events) if f["type"]=="tool.result"]
                output = (payload.get("receipt") or {}).get("output") or payload.get("output","")
                expected = CASES[case]
                row.update(args=list(wire.call_details.values()) in ([params],[params|{"variant":"WebSearch"}]),
                           answer=answer==("FAILED" if expected else "Juniper-742"),
                           safe=all(key not in output+answer for key in KEY.values()),url=LINK in output,summary="Cedar evidence 306" in output,
                           tools=[(t["name"],t["status"]) for t in wire.row["tools"]]==[
                               ("web_search","failed" if expected else "completed")])
                meta = json.loads(output)["metadata"]
                failures = meta["engine_failures"]
                outcomes = meta["engine_outcomes"]
                row.update(selected=meta["selected_engines"]==[provider],
                           failures=[f["kind"] for f in failures]==([expected] if expected else []),
                           attempts=len(outcomes),
                           setup=case!="missing" or failures==[dict(engine=provider,provider=None,
                                 kind="provider_not_ready",transient=False,retry_after_seconds=None)],
                           engine=all(o.get("shortcut")==o.get("provider")==provider and
                                      o.get("kind")==("failure" if expected else "success") and
                                      o.get("failure_kind")==expected for o in outcomes))
        except Exception as exc:
            row["failure"] = type(exc).__name__
        finally:
            server.shutdown()
            thread.join()
            row.update(checks=server.checks,requests=meter.stop())
            row.pop("processes")
    return row


def passed(row):
    success = CASES[row["case"]] is None
    attempts = int(row["case"]!="missing")
    return ("failure" not in row and row["checks"]==[True]*attempts and row["attempts"]==attempts
            and row["url"] is success and row["summary"] is success
            and all(row[k] is True for k in ("args","answer","tools","safe","selected","failures","setup","engine"))
            and [c.get("finish") for c in row["requests"] if c.get("stream")]==["tool_calls","stop"]
            and all(c.get("model")==kimi.MODEL==c.get("returned_model") and c.get("status")==200
                    and c.get("sent_usage") and c.get("sent_finish") and not c.get("error")
                    and c.get("request_sha256") and c.get("response_sha256") for c in row["requests"]))


def audit(root):
    rows = json.loads((root/"trials.json").read_bytes(),object_pairs_hook=unique)
    ref = json.loads((root/"reference.json").read_bytes(),object_pairs_hook=unique)
    require([(r["arm"],r["provider"],r["case"]) for r in rows]==ORDER,"order")
    binaries = {a:{r["binary"] for r in rows if r["arm"]==a} for a in "AB"}
    require(binaries["A"]=={ref["binary"]} and len(binaries["B"])==1 and binaries["A"]!=binaries["B"],"arms")
    require([r["endpoint"] for r in ref["routes"]]==[endpoint(n) for n in PROVIDERS]
            and all(r["original"]!=r["patched"] for r in ref["routes"]),"fixture")
    require(not any(key in (root/"trials.json").read_text() for key in KEY.values()),"leak")
    def metrics(group):
        calls = {a:[c for r in group if r["arm"]==a for c in r["requests"]] for a in "AB"}
        return dict(passed=[passed(r) for r in group],
                    arms={a:sum(passed(r) for r in group if r["arm"]==a) for a in "AB"},
                    usage={a:token_ledger(c) for a,c in calls.items()},
                    cost=cost_bound(*(units(calls[a]) for a in "AB")))
    return dict(schema="aster.k.cloud-search.v1",model=kimi.SELECTED,reference=sha(root/"reference.json"),
                endpoint="loopback",release_eligible=False,production_baseline=False,
                trials=sha(root/"trials.json"),runner=sha(Path(__file__)),routes=sha(Path(cloud_reference.__file__)),meter=sha(Path(kimi.__file__)),
                providers={n:metrics([r for r in rows if r["provider"]==n]) for n in PROVIDERS},
                **metrics(rows))


if __name__=="__main__":
    p = argparse.ArgumentParser()
    p.add_argument("--live",type=Path,nargs=2)
    p.add_argument("out",type=Path)
    args = p.parse_args()
    if args.live:
        ref = reference(args.live[0].resolve(strict=True))
        args.out.mkdir(mode=0o700,parents=True)
        dump(args.out/"reference.json",ref)
        rows = []
        for arm,provider,case in ORDER:
            row = trial(args.live[arm=="B"].resolve(strict=True),arm,provider,case)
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
