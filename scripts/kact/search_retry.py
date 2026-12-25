"""One ordinary public Brave query per arm. Never induce rate limiting or retry."""
import argparse
import json
from pathlib import Path
import tempfile

import kimi
from candidate import dump
from live_features import exercise_search, history, launch, require, search_request
from paired_report import cost_bound, token_ledger, units
from paired_run import utc
from toolchain import sha

CASE = "web_engine_brave"


def observation(meta):
    engines = meta.get("engine_outcomes") or []
    require(len(engines) == 1 and engines[0].get("shortcut") == "brave", "engine")
    engine = engines[0]
    seconds = engine.get("retry_after_seconds")
    require(seconds is None or type(seconds) is int and 0 <= seconds <= 86400, "seconds")
    kind, status = engine.get("kind"), engine.get("http_status")
    require(kind in ("failure", "timeout", "success", "empty"), "kind")
    require(status is None or type(status) is int and 100 <= status <= 599, "status")
    if kind == "failure":
        failures = meta.get("engine_failures") or []
        require(len(failures) == 1 and failures[0].get("retry_after_seconds") == seconds
                and failures[0].get("http_status") == status, "failure_mismatch")
    else:
        require(seconds is None, "unexpected_delay")
    return dict(kind=kind, status=status, seconds=seconds,
                observed=kind == "failure" and status == 429 and seconds is not None)


def trial(arm, binary):
    row = dict(arm=arm, processes=[], binary=sha(binary), utc=utc(), ok=False)
    with tempfile.TemporaryDirectory(prefix="aster-retry-") as tmp, kimi.Meter(request_limit=8) as meter:
        root = Path(tmp).resolve()
        work, env = kimi.isolated(root)
        env["ASTER_CONFIG"] = str(meter.overlay(root))
        meter.start(dict(prompt=search_request(CASE)[0]))
        try:
            with launch(binary, env, work, [], CASE, row) as wire:
                try:
                    exercise_search(wire, CASE, work)
                    row["ok"] = True
                finally:
                    facts = history.facts_path(work, wire.session).read_bytes().splitlines()
                    results = [f["payload"] for f in map(json.loads, facts) if f["type"] == "tool.result"]
                    if len(results) == 1:
                        body = (results[0].get("receipt") or {}).get("output") or results[0].get("output")
                        row["receipt"] = observation(json.loads(body)["metadata"])
                    row["ms"] = [t["ms"] for t in wire.row["turns"]]
        except Exception as exc:
            row["ok"] = False
            row["failure"] = str(exc) if type(exc) is ValueError and str(exc).isidentifier() else type(exc).__name__
        finally:
            row["requests"] = meter.stop()
            row.pop("processes")
    req = row["requests"]
    streams = [c for c in req if c.get("stream")]
    row["model_ok"] = (all(c.get("status") == 200 and c.get("model") == kimi.MODEL and not c.get("model_changed")
                           for c in req) and all(c.get("returned_model") == kimi.MODEL for c in streams)
                       and any(c.get("finish") == "stop" for c in streams))
    row["ok"] &= row["model_ok"] and "receipt" in row
    return row


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--live", action="store_true", required=True)
    for name in ("baseline", "candidate", "out"):
        parser.add_argument("--" + name, type=Path, required=True)
    args = parser.parse_args()
    arms = dict(A=args.baseline.resolve(strict=True), B=args.candidate.resolve(strict=True))
    require(sha(arms["A"]) != sha(arms["B"]), "same_binary")
    args.out.mkdir(parents=True, mode=0o700)
    results = {}
    for arm, binary in arms.items():
        r = results[arm] = trial(arm, binary)
        dump(args.out / (arm + ".json"), r)
        require(not any(c.get("status") in (401, 402, 403) for c in r["requests"]), "model_auth")
    dump(args.out / "report.json", dict(schema="aster.k.search-retry.v1", model=kimi.SELECTED,
         usage={a:token_ledger(r["requests"]) for a,r in results.items()},
         cost=cost_bound(*(units(results[a]["requests"]) for a in "AB")), runner=sha(Path(__file__)),
         trials={a:sha(args.out / (a+".json")) for a in results}, passed={a:r["ok"] for a,r in results.items()},
         retry_observed={a:r.get("receipt", {}).get("observed", False) for a,r in results.items()},
         release_eligible=False))
    if not all(r["ok"] for r in results.values()):
        raise SystemExit(1)


if __name__ == "__main__":
    main()
