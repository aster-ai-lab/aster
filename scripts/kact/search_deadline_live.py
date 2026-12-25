"""Metered Kimi exercise of the search tier deadline with a stalled loopback CONNECT."""
import argparse
import json
from pathlib import Path
import socketserver
import tempfile
import threading
import time

import kimi
import search_circuit as circuit
from candidate import dump
from live_cli import require
from paired_report import cost_bound, token_ledger, units
from paired_run import utc
from toolchain import sha

class Stall(socketserver.StreamRequestHandler):
    """Wait for the client to close. No tunnel or outbound connection."""
    def handle(self):
        self.request.settimeout(7)
        try:
            if self.rfile.readline(512) != b"CONNECT en.wikipedia.org:443 HTTP/1.1\r\n":
                self.server.invalid += 1
                return
            for _ in range(32):
                header = self.rfile.readline(1024)
                if header == b"\r\n":
                    self.server.connections += 1
                    start = time.monotonic_ns()
                    try:
                        extra = self.rfile.read(1)
                        close = "fin"
                    except ConnectionResetError:
                        # K closes incomplete streams abortively. Record it only after
                        # the expected CONNECT and all headers have been checked.
                        extra = b""
                        close = "reset"
                    if not extra:
                        self.server.close_types.append(close)
                        self.server.closed.append((time.monotonic_ns()-start)/1e6)
                        return
                    break
                if not header or header.lower().startswith((b"authorization:", b"proxy-authorization:", b"cookie:")):
                    break
        except OSError:
            pass
        self.server.invalid += 1


def observed(r):
    if r["close_types"] not in (["fin"], ["reset"]) or len(r["steps"]) != 1 or len(r["closed_ms"]) != 1:
        return False
    step = r["steps"][0]
    return (r["connections"] == step["connections"] == 1 and step["step"] == step["session"] == 0
            and step["calls"] == 1 and step["correct_args"] and step["answer_ok"]
            and step["kind"] == "timeout" and step["blocked"] == 0 and 4600 <= r["closed_ms"][0] < 4980)


def trial(binary, arm):
    row = dict(arm=arm, processes=[], steps=[], utc=utc(), binary=sha(binary))
    with tempfile.TemporaryDirectory(prefix="search-deadline-") as tmp, kimi.Meter(request_limit=8) as meter, \
            socketserver.TCPServer(("127.0.0.1",0), Stall) as server:
        root = Path(tmp).resolve()
        work, env = kimi.isolated(root)
        env["ASTER_CONFIG"] = str(meter.overlay(root))
        server.closed = []
        server.close_types = []
        server.connections = server.invalid = server.late = server.unexpected_prior = 0
        server.notices = []
        thread = threading.Thread(target=server.serve_forever, args=(.05,))
        thread.start()
        try:
            meter.start(dict(prompt="This is an independent error-handling check."))
            with circuit.launch(binary, env, work, [], "web_http_proxy", row) as wire:
                result = circuit.step(wire, server, 0)
                row["steps"].append(result)
                print(arm, result, flush=True)
                require(result["calls"] == 1 and result["correct_args"], "unexpected_tool")
        except Exception as exc:
            row["failure"] = str(exc) if type(exc) is ValueError and str(exc).isidentifier() else type(exc).__name__
        finally:
            server.shutdown()
            thread.join()
            row.update(close_types=server.close_types, closed_ms=server.closed, invalid=server.invalid, unexpected_prior=server.unexpected_prior,
                       connections=server.connections, requests=meter.stop())
            row.pop("processes")
    return row


def summarize(root):
    rows = {a:json.loads((root/(a+".json")).read_bytes()) for a in "AB"}
    require(rows["A"]["binary"] != rows["B"]["binary"], "same_binary")
    passed = {}
    for arm,r in rows.items():
        require(r["arm"] == arm, "wrong_arm")
        calls = r["requests"]
        streams = [c for c in calls if c.get("stream")]
        model_ok = ([c.get("finish") for c in streams] == ["tool_calls","stop"]
                    and all(c.get("model") == kimi.MODEL == c.get("returned_model")
                            and c.get("status") == 200 and not c.get("model_changed") and not c.get("error")
                            and c.get("sent_finish") and c.get("sent_usage")
                            and c.get("request_sha256") and c.get("response_sha256") for c in calls))
        passed[arm] = (model_ok and "failure" not in r and r["invalid"] == r["unexpected_prior"] == 0
                       and sum(s["connections"] for s in r["steps"]) == r["connections"] and observed(r))
    return dict(schema="aster.k.search-deadline.v1", model=kimi.SELECTED, timeout_ms=5000, release_eligible=False,
                runner=sha(Path(__file__)), circuit=sha(Path(circuit.__file__)), meter=sha(Path(kimi.__file__)),
                trials={a:sha(root/(a+".json")) for a in rows}, passed=passed,
                usage={a:token_ledger(r["requests"]) for a,r in rows.items()},
                cost=cost_bound(*(units(rows[a]["requests"]) for a in "AB")))


if __name__ == "__main__":
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--live", nargs=2, type=Path)
    ap.add_argument("--out", required=True, type=Path)
    args = ap.parse_args()
    if args.live:
        args.out.mkdir(parents=True, mode=0o700)
        for a, binary in zip("AB", args.live, strict=True):
            row = trial(binary.resolve(strict=True), a)
            dump(args.out/(a+".json"), row)
            require(not any(c.get("status") in (401,402,403) for c in row["requests"]), "model_auth")
        dump(args.out/"report.json", summarize(args.out))
    result = summarize(args.out)
    require(result == json.loads((args.out/"report.json").read_bytes()), "changed_metrics")
    print(json.dumps(result))
    if args.live and not all(result["passed"].values()):
        raise SystemExit(1)
