"""Exercise configured reciprocal ranking through a metered Kimi search."""
import argparse
import json
from pathlib import Path
import math
import tempfile
import time

import kimi
import live_features as live
import search_weights
from candidate import dump
from live_cli import require
from recall_live import summarize
from toolchain import sha


CASE = "web_json"
ARGS = live.WIKI_PARAMS
PROMPT = ("Call web_search exactly once with these JSON arguments. Return only the absolute URL "
          "of the first search result without punctuation or markdown. Arguments: " + json.dumps(ARGS))
CONSTANTS = (0, 0.5)


def valid(constant, values):
    return len(values) == 3 and all(
        x["wikipedia"] and math.isclose(x["score"], 2.5*(constant+1)/(constant+i+1), abs_tol=1e-6)
        for i, x in enumerate(values))


def exercise(binary, row, meter):
    constant = CONSTANTS[row["repeat"]]
    with tempfile.TemporaryDirectory(prefix="aster-search-rank-") as tmp:
        root = Path(tmp).resolve()
        work, env = kimi.isolated(root)
        overlay = meter.overlay(root)
        require(Path(overlay) == root/"meter.acl", "wrong_overlay")
        env["ASTER_CONFIG"] = str(overlay)
        with Path(overlay).open("a") as f:
            f.write("\nsearch { timeout = 18 ranking { rrf_rank_constant = "+str(constant)
                    +" } engine { wiki { weight = 2.5 } } }\n")
        local = dict(arm=row["arm"], processes=[])
        with live.launch(binary, env, work, [], CASE, local) as wire:
            wire.search_params = ARGS
            answer = wire.prompt(PROMPT, CASE)
            calls = list(wire.call_details.values())
            facts = live.history.facts_path(work, wire.session).read_bytes().splitlines()
            results = [f["payload"] for f in map(json.loads, facts) if f["type"]=="tool.result"]
            require(len(results)==1, "search_result_count")
            body = (results[0].get("receipt") or {}).get("output") or results[0].get("output", "")
            values = search_weights.scores(body)
            checks = dict(exact=calls in ([ARGS], [ARGS | {"variant":"WebSearch"}]),
                          trace=[(t["name"],t["status"]) for t in wire.row["tools"]]==[("web_search","completed")],
                          approval=not wire.grants and not wire.row["denied"],
                          score=valid(constant, values),
                          answer=bool(values) and json.loads(json.loads(body)["text"])[0]["url"]==answer)
            row["steps"].append(dict(constant=constant, values=values, **checks))
            require(all(checks.values()), "ranking_mismatch")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--live", required=True, action="store_true")
    for field in ("baseline", "candidate", "out"):
        parser.add_argument("--"+field, required=True, type=Path)
    args = parser.parse_args()
    paths = dict(A=args.baseline.resolve(strict=True), B=args.candidate.resolve(strict=True),
                 runner=Path(__file__), meter=Path(kimi.__file__), client=Path(live.__file__),
                 settings=Path(search_weights.__file__), report=Path(__file__).with_name("recall_live.py"))
    pins = {key:sha(p) for key,p in paths.items()}
    require(pins["A"] != pins["B"], "identical_arms")
    args.out.mkdir(parents=True)
    ledger = args.out/"trials.jsonl"
    rows = []
    model = kimi.spec()
    with ledger.open("x") as file:
        for repeat, order in enumerate(("AB","BA")):
            for arm in order:
                require(kimi.spec() == model, "model_changed")
                row = dict(arm=arm, repeat=repeat, utc=live.utc(), ok=False, steps=[])
                start = time.monotonic()
                with kimi.Meter(request_limit=15) as meter:
                    meter.start(dict(prompt=PROMPT))
                    try:
                        exercise(paths[arm], row, meter)
                        row["ok"] = True
                    except Exception as exc:
                        label = str(exc)
                        row["failure"] = label if type(exc) is ValueError and label.replace("_","").isalnum() else type(exc).__name__
                    finally:
                        row["requests"] = calls = meter.stop()
                row["elapsed_ms"] = round((time.monotonic()-start)*1000,3)
                if not calls or not all(c.get("model")==c.get("returned_model")==kimi.MODEL and
                                        c.get("status")==200 and not c.get("model_changed") for c in calls):
                    row.update(ok=False, failure="model_response")
                rows.append(row)
                print(json.dumps(row), file=file, flush=True)
                print(arm, repeat, row["ok"], row.get("failure",""), row["steps"], flush=True)
                require(not any(c.get("status") in (401,402,403) for c in calls), "model_access")
    require(pins == {key:sha(p) for key,p in paths.items()}, "inputs_changed")
    dump(args.out/"report.json", dict(schema="aster.k.search-rank.v1", pins=pins, model=model,
         trials=sha(ledger), release_eligible=False, **summarize(rows)))
    require(all(r["ok"] for r in rows), "search_ranking_failure")


if __name__ == "__main__":
    main()
