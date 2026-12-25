"""Live A/B circuit probes. Only the model is live. The loopback fixture never forwards traffic."""
import argparse
import copy
import json
from pathlib import Path
import socketserver
import tempfile
import threading

import kimi
from candidate import dump
from live_features import history, launch, require
from paired_report import units, cost_bound, token_ledger
from paired_run import utc
from toolchain import sha


class Reject(socketserver.StreamRequestHandler):
    def handle(self):
        self.request.settimeout(4)
        line = self.rfile.readline(512)
        if line != b"CONNECT en.wikipedia.org:443 HTTP/1.1\r\n":
            self.server.invalid += 1
            return
        for _ in range(32):
            header = self.rfile.readline(1024)
            if header == b"\r\n":
                self.server.connections += 1
                self.wfile.write(b"HTTP/1.1 503 Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
                return
            if not header or header.lower().startswith((b"authorization:", b"proxy-authorization:", b"cookie:")):
                break
        self.server.invalid += 1


def validate(rows):
    require(len(rows) == 5, "missing_steps")
    for i, r in enumerate(rows):
        require(r["step"] == i and r["session"] == int(i == 4), "wrong_session")
        require(r["calls"] == 1 and r["correct_args"] and r["answer_ok"], "tool_or_answer")
        if i == 3:
            require(r["kind"] == "circuit_open" and r["blocked"] == 1 and r["connections"] == 0
                    and type(r["retry"]) is int and 0 < r["retry"] <= 66, "not_suppressed")
        else:
            require(r["kind"] == "failure" and r["blocked"] == 0 and r["connections"] > 0, "missing_attempt")


def late_notice(packet, prior):
    params = packet.get("params") or {}
    kind = (params.get("update") or {}).get("sessionUpdate")
    return (bool(prior) and params.get("sessionId") == prior and "id" not in packet
            and isinstance(packet.get("method"), str) and kind not in ("tool_call", "tool_call_update"))


def step(wire, server, i):
    if i == 4:
        result, _ = wire.call("session/new", dict(cwd=str(wire.work), mcpServers=[],
                                                 _meta={"aster/modelId": kimi.SELECTED}))
        require(result["sessionId"] != wire.session and result["models"]["currentModelId"] == kimi.SELECTED,
                "new_session")
        prior = wire.session
        process = wire.process
        old = copy.copy(wire)
        for field in ("row", "usage_events", "text", "events", "responses", "notices", "correlated"):
            setattr(old, field, copy.deepcopy(getattr(wire,field)))

        def dispatch(packet, when):
            if late_notice(packet, prior):
                old.process(packet, when)
                server.late += 1
                method = packet["method"]
                server.notices.append(method if method in ("session/update","_aster/queue/changed",
                    "_aster/session/prompt_complete","_aster/session/transcript/update") else "other")
                return
            if (packet.get("params") or {}).get("sessionId") == prior:
                server.unexpected_prior += 1
            process(packet, when)

        wire.process = dispatch
        wire.session = result["sessionId"]
    params = dict(query=["larch", "maple", "birch", "elm", "spruce"][i], engines=["wiki"], limit=1,
                  timeout=5, proxy=f"http://127.0.0.1:{server.server_address[1]}")
    wire.search_params = params
    prompt = ("This is an independent error-handling check. Call web_search exactly once with these exact "
              "arguments. Do not retry, use any other tool or change parameters. On tool failure reply "
              "only FAILED. On success reply only OK. Arguments: " + json.dumps(params))
    before = server.connections
    count = len(wire.row.get("tools", []))
    previous = set(wire.call_details)
    answer = wire.prompt(prompt, f"probe-{i}")
    tools = wire.row["tools"][count:]
    arguments = [v for k,v in wire.call_details.items() if k not in previous]
    args_ok = (len(arguments) == 1 and arguments[0] in (params, params | {"variant":"WebSearch"})
               and all(t["name"] == "web_search" and t["status"] == "failed" for t in tools))
    facts = history.facts_path(wire.work, wire.session).read_bytes().splitlines()
    results = [f["payload"] for f in map(json.loads, facts) if f["type"] == "tool.result"]
    require(len(results) == (1 if i == 4 else i + 1), "receipt_count")
    payload = results[-1]
    body = (payload.get("receipt") or {}).get("output") or payload.get("output", "")
    meta = json.loads(body).get("metadata") or {}
    outcomes = meta.get("engine_outcomes") or []
    require(len(outcomes) == 1 and outcomes[0].get("shortcut") == "wiki", "wiki_receipt")
    outcome = outcomes[0]
    require(outcome.get("kind") in ("failure","timeout","circuit_open"), "unexpected_kind")
    return dict(step=i, session=int(i == 4), calls=len(tools), correct_args=args_ok, answer_ok=answer=="FAILED",
                connections=server.connections-before, kind=outcome["kind"], retry=outcome.get("retry_after_seconds"),
                blocked=meta.get("retrieval_health", {}).get("circuit_open_engine_count"),
                elapsed_ms=wire.row["turns"][-1]["ms"])


def trial(binary, arm):
    row = dict(arm=arm, processes=[], steps=[], ok=False, utc=utc(), binary=sha(binary))
    with tempfile.TemporaryDirectory(prefix="aster-circuit-") as tmp, kimi.Meter(request_limit=40) as meter, \
            socketserver.TCPServer(("127.0.0.1",0), Reject) as server:
        root = Path(tmp).resolve()
        work, env = kimi.isolated(root)
        env["ASTER_CONFIG"] = str(meter.overlay(root))
        server.connections = server.invalid = server.late = server.unexpected_prior = 0
        server.notices = []
        thread = threading.Thread(target=server.serve_forever, args=(.05,))
        thread.start()
        try:
            meter.start(dict(prompt="This is an independent error-handling check."))
            with launch(binary, env, work, [], "web_http_proxy", row) as wire:
                for i in range(5):
                    result = step(wire, server, i)
                    row["steps"].append(result)
                    print(arm, result, flush=True)
                    require(result["calls"] == 1 and result["correct_args"], "unexpected_tool")
            validate(row["steps"])
            row["ok"] = True
        except Exception as exc:
            row["failure"] = str(exc) if type(exc) is ValueError and str(exc).isidentifier() else type(exc).__name__
        finally:
            server.shutdown()
            thread.join()
            row.update(invalid=server.invalid, late=server.late, notices=server.notices, unexpected_prior=server.unexpected_prior)
            row["requests"] = meter.stop()
            row.pop("processes")
    streams = [c for c in row["requests"] if c.get("stream")]
    row["model_ok"] = (all(c.get("status")==200 and c.get("model")==kimi.MODEL and not c.get("model_changed")
                           for c in row["requests"]) and all(c.get("returned_model")==kimi.MODEL for c in streams)
                       and sum(c.get("finish")=="stop" for c in streams)>=5)
    row["ok"] &= row["invalid"]==0 and row["model_ok"]
    return row


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--live", action="store_true", required=True)
    for key in ("baseline","candidate","out"):
        ap.add_argument("--"+key, type=Path, required=True)
    args = ap.parse_args()
    arms = {a:p.resolve(strict=True) for a,p in zip("AB",[args.baseline,args.candidate])}
    require(sha(arms["A"]) != sha(arms["B"]), "same_binary")
    args.out.mkdir(parents=True,mode=0o700)
    results = {}
    for arm, binary in arms.items():
        r = results[arm] = trial(binary, arm)
        dump(args.out/(arm+".json"),r)
        require(not any(c.get("status") in (401,402,403) for c in r["requests"]), "model_auth")
    dump(args.out/"report.json",dict(schema="aster.k.search-circuit.v1", model=kimi.SELECTED,
         usage={a:token_ledger(r["requests"]) for a,r in results.items()},
         cost=cost_bound(*(units(results[a]["requests"]) for a in "AB")), runner=sha(Path(__file__)),
         trials={a:sha(args.out/(a+".json")) for a in results}, passed={a:r["ok"] for a,r in results.items()},
         release_eligible=False))
    if not all(r["ok"] for r in results.values()):
        raise SystemExit(1)


if __name__ == "__main__":
    main()
