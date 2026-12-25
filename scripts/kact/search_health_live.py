"""Metered Kimi exercise of the trusted search.health override with a rejecting loopback proxy."""
import argparse
import json
from pathlib import Path
import socketserver
import tempfile
import threading

import kimi
import search_circuit as circuit
from candidate import dump
from live_cli import require
from paired_report import cost_bound, token_ledger, units
from paired_run import utc
from toolchain import sha

CONFIG = "search { health { max_failures = 1 suspend_seconds = 120 } }"


def observed(steps):
    if len(steps) != 5:
        return False
    for i, step in enumerate(steps):
        if (step["step"] != i or step["session"] != int(i == 4) or step["calls"] != 1
                or not step["correct_args"] or not step["answer_ok"]):
            return False
        if i in (0, 4):
            if step["kind"] not in ("failure", "timeout") or step["blocked"] != 0 or step["connections"] < 1:
                return False
        elif (step["kind"] != "circuit_open" or step["blocked"] != 1 or step["connections"] != 0
              or type(step["retry"]) is not int or not 0 < step["retry"] <= 132):
            return False
    # With the 60s default the reported wait cannot exceed 66s even with jitter.
    return steps[1]["retry"] > 66 and all(steps[i]["retry"] <= steps[i-1]["retry"] for i in (2,3))


def trial(binary, arm):
    row = dict(arm=arm, processes=[], steps=[], utc=utc(), binary=sha(binary))
    with tempfile.TemporaryDirectory(prefix="search-health-") as tmp, kimi.Meter(request_limit=40) as meter, \
            socketserver.TCPServer(("127.0.0.1",0), circuit.Reject) as server:
        root = Path(tmp).resolve()
        work, env = kimi.isolated(root)
        overlay = Path(meter.overlay(root))
        require(overlay.resolve().is_relative_to(root), "overlay_path")
        with overlay.open("a") as f:
            print("\n"+CONFIG, file=f)
        env["ASTER_CONFIG"] = str(overlay)
        server.connections = server.invalid = server.late = server.unexpected_prior = 0
        server.notices = []
        thread = threading.Thread(target=server.serve_forever, args=(.05,))
        thread.start()
        try:
            meter.start(dict(prompt="This is an independent error-handling check."))
            with circuit.launch(binary, env, work, [], "web_http_proxy", row) as wire:
                for i in range(5):
                    result = circuit.step(wire, server, i)
                    row["steps"].append(result)
                    print(arm, result, flush=True)
                    require(result["calls"] == 1 and result["correct_args"], "unexpected_tool")
        except Exception as exc:
            row["failure"] = str(exc) if type(exc) is ValueError and str(exc).isidentifier() else type(exc).__name__
        finally:
            server.shutdown()
            thread.join()
            row.update(invalid=server.invalid, unexpected_prior=server.unexpected_prior,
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
        model_ok = ([c.get("finish") for c in streams] == ["tool_calls","stop"]*5
                    and all(c.get("model") == kimi.MODEL == c.get("returned_model")
                            and c.get("status") == 200 and not c.get("model_changed") and not c.get("error")
                            and c.get("sent_finish") and c.get("sent_usage")
                            and c.get("request_sha256") and c.get("response_sha256") for c in calls))
        passed[arm] = (model_ok and "failure" not in r and r["invalid"] == r["unexpected_prior"] == 0
                       and sum(s["connections"] for s in r["steps"]) == r["connections"] and observed(r["steps"]))
    return dict(schema="aster.k.search-health.v1", model=kimi.SELECTED, config=CONFIG, release_eligible=False,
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
