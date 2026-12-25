"""Meter a loopback-only TinyFish reference and a K candidate through real Kimi ACP."""
import argparse
import hashlib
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

SOURCE = Path("crates/search/src/providers/tinyfish.rs")
ORIGINAL = b"https://api.search.tinyfish.ai"
PORT = 48934
ENDPOINT = f"http://127.0.0.1:{PORT}/search"
KEY = "synthetic-tinyfish-test-token"
LINK = "https://example.org/test/cedar"
PARAMS = dict(query="silver cedar", engines=["tinyfish"], limit=1, format="json", full_text_bytes=512)
PROMPT = ("Call web_search exactly once with exactly the following JSON arguments. Never retry or use "
          "other tools. Return only the first result title, or FAILED if unsuccessful. Arguments: ")
CASES = dict(missing="provider_not_ready", web=None, permission="provider_permission",
             quota="provider_quota", unauthorized="provider_authentication", rate="provider_rate_limited")
ORDER = [(arm,case) for i,case in enumerate(CASES) for arm in ("AB" if i%2==0 else "BA")]


class Endpoint(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        from urllib.parse import urlsplit, parse_qsl
        self.connection.settimeout(4)
        target = urlsplit(self.path)
        self.server.checks.append(target.path == "/search" and not target.netloc and
            parse_qsl(target.query, keep_blank_values=True) == [("query", PARAMS["query"])] and
            self.headers.get_all("x-api-key") == [KEY] and self.headers.get("Content-Length","0") == "0"
            and not any(k in self.headers for k in ("Authorization","Cookie","X-Project-Id",
                                                     "X-AnySearch-Client","X-Tavily-Access-Mode","Transfer-Encoding")))
        case = self.server.case
        status = {"unauthorized":401, "rate":429, "quota":400, "permission":400}.get(case,200)
        if case=="web":
            reply = dict(results=[dict(title="Juniper-742",url=LINK,snippet="Cedar evidence 306")],page=0)
        else:
            code = {"quota":"DAILY_LIMIT_EXCEEDED","rate":"RATE_LIMIT_EXCEEDED",
                    "permission":"SITE_BLOCKED","unauthorized":"INVALID_API_KEY"}[case]
            reply = dict(error=dict(code=code,message="Rejected "+KEY))
        body = json.dumps(reply).encode()
        self.send_response(status)
        self.send_header("Content-Type","application/json")
        self.send_header("Content-Length",str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def trial(binary,arm,case):
    row = dict(arm=arm,case=case,binary=sha(binary),utc=utc(),processes=[])
    with tempfile.TemporaryDirectory(prefix="tinyfish-") as tmp, kimi.Meter(request_limit=8) as meter, \
            HTTPServer(("127.0.0.1",PORT),Endpoint) as server:
        root = Path(tmp).resolve()
        work,env = kimi.isolated(root)
        env.pop("TINYFISH_API_KEY",None)
        overlay = Path(meter.overlay(root))
        require(overlay.resolve().is_relative_to(root),"overlay")
        with overlay.open("a") as f:
            print('\nsearch { engine "tinyfish" { endpoint = "'+ENDPOINT+'"',file=f)
            if case!="missing":
                print('api_key = "'+KEY+'"',file=f)
            print('} }',file=f)
        env["ASTER_CONFIG"] = str(overlay)
        server.case,server.checks = case,[]
        thread = threading.Thread(target=server.serve_forever,args=(.05,))
        thread.start()
        try:
            meter.start(dict(prompt=PROMPT))
            with launch(binary,env,work,[],"web_engine_tinyfish",row) as wire:
                wire.search_params = PARAMS
                answer = wire.prompt(PROMPT+json.dumps(PARAMS),"tinyfish")
                events = history.facts_path(work,wire.session).read_bytes().splitlines()
                payload, = [f["payload"] for f in map(json.loads,events) if f["type"]=="tool.result"]
                output = (payload.get("receipt") or {}).get("output") or payload.get("output","")
                expected = CASES[case]
                row.update(args=list(wire.call_details.values()) in ([PARAMS],[PARAMS|{"variant":"WebSearch"}]),
                           answer=answer==("FAILED" if expected else "Juniper-742"),
                           safe=KEY not in output+answer,url=LINK in output,summary="Cedar evidence 306" in output,
                           tools=[(t["name"],t["status"]) for t in wire.row["tools"]]==[
                               ("web_search","failed" if expected else "completed")])
                meta = json.loads(output)["metadata"]
                failures = meta["engine_failures"]
                outcomes = meta["engine_outcomes"]
                row.update(selected=meta["selected_engines"]==["tinyfish"],
                           failures=[f["kind"] for f in failures]==([expected] if expected else []),
                           attempts=len(outcomes),
                           setup=case!="missing" or failures==[dict(engine="tinyfish",provider=None,
                                 kind="provider_not_ready",transient=False,retry_after_seconds=None)],
                           engine=all(o.get("shortcut")==o.get("provider")=="tinyfish" and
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
    require([(r["arm"],r["case"]) for r in rows]==ORDER,"order")
    binaries = {a:{r["binary"] for r in rows if r["arm"]==a} for a in "AB"}
    require(binaries["A"]=={ref["binary"]} and len(binaries["B"])==1 and binaries["A"]!=binaries["B"],"arms")
    require(ref["endpoint"]==ENDPOINT and ref["original"]!=ref["patched"],"fixture")
    calls = {a:[c for r in rows if r["arm"]==a for c in r["requests"]] for a in "AB"}
    return dict(schema="aster.k.tinyfish.v1",model=kimi.SELECTED,reference=sha(root/"reference.json"),
                endpoint="loopback",release_eligible=False,production_baseline=False,
                trials=sha(root/"trials.json"),runner=sha(Path(__file__)),meter=sha(Path(kimi.__file__)),
                passed=[passed(r) for r in rows],usage={a:token_ledger(c) for a,c in calls.items()},
                cost=cost_bound(*(units(calls[a]) for a in "AB")))


def reference(binary):
    root = binary.parents[2]
    rel = SOURCE
    source = rel.read_bytes()
    original = ORIGINAL
    patched = (root/rel).read_bytes()
    require(source.count(original)==1 and patched==source.replace(original,ENDPOINT.encode()),"reference_source")
    require(ENDPOINT.encode() in binary.read_bytes() and original not in binary.read_bytes(),"reference_binary")
    return dict(head=(root/"head").read_text().strip(),binary=sha(binary),source=str(rel),
                original=hashlib.sha256(source).hexdigest(),patched=sha(root/rel),endpoint=ENDPOINT)


if __name__=="__main__":
    p = argparse.ArgumentParser()
    mode = p.add_mutually_exclusive_group()
    mode.add_argument("--live",type=Path,nargs=2)
    mode.add_argument("--build",action="store_true")
    p.add_argument("out",type=Path)
    args = p.parse_args()
    if args.build:
        import sys
        from firecrawl_reference import build
        build(args.out,sys.modules[__name__])
        raise SystemExit(0)
    if args.live:
        ref = reference(args.live[0].resolve(strict=True))
        args.out.mkdir(mode=0o700,parents=True)
        dump(args.out/"reference.json",ref)
        rows = []
        for arm,case in ORDER:
            row = trial(args.live[arm=="B"].resolve(strict=True),arm,case)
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
