"""Exercise the real program to web_search path with fixed, synthetic invalid inputs."""
import argparse
import json
from pathlib import Path
import secrets
import tempfile
import time

import kimi
import live_features as live
import search_access
from candidate import dump
from live_cli import require
from recall_live import summarize
from toolchain import sha

CASE = "program_invalid_budget"
ARGS = live.PROGRAMS[CASE][0]
PROMPT = ("Call program exactly once with this JSON and no other tools. "
          "Return only its summary string. " + json.dumps(ARGS))
INVALID = "https://?fixture=discard#private"
CHILDREN = [dict(query=INVALID, limit=51), dict(query=INVALID, timeout=61),
            dict(query=INVALID, limit=51, timeout=61, full_text_bytes=7)]
LIMIT = "/limit: 51 is greater than the maximum of 50"
TIMEOUT = "/timeout: 61 is greater than the maximum of 60"
BUDGET = "/full_text_bytes: 7 is less than the minimum of 512"
MESSAGES = ["Invalid arguments for tool 'web_search': " + error +
            " [permanent - change the arguments before retrying]"
            for error in (LIMIT, TIMEOUT, "; ".join((LIMIT, TIMEOUT, BUDGET)))]


def exercise(binary, row, meter):
    with tempfile.TemporaryDirectory(prefix="aster-search-validation-") as tmp:
        root = Path(tmp).resolve()
        work, env = kimi.isolated(root)
        env["ASTER_CONFIG"] = str(meter.overlay(root))
        overlay = root/"disabled.acl"
        overlay.write_text(search_access.block("web_config_invalid_none"))
        marker = secrets.token_hex(6)
        source = ("async function run(ctx){const inputs=" + json.dumps(CHILDREN)
                  + ", expected=" + json.dumps(MESSAGES) + ";let bits='';"
                  "for(let i=0;i<inputs.length;i++){const r=await ctx.tools.web_search(inputs[i]);"
                  "bits+=r.exitCode!==0 && r.output===expected[i]?'1':'0'}"
                  "return {summary:'" + marker + "-'+bits}}")
        (work/"run.mjs").write_text(source)
        local = dict(arm=row["arm"], processes=[])
        with live.launch(binary, env, work, ["--config-overlay", overlay], CASE, local) as wire:
            answer = wire.prompt(PROMPT, "validation")
            calls = list(wire.call_details.values())
            facts = live.history.facts_path(work, wire.session).read_bytes().splitlines()
            results = [f["payload"] for f in map(json.loads, facts) if f["type"]=="tool.result"]
            require(len(results) == 1, "outer_receipt_count")
            body = (results[0].get("receipt") or {}).get("output") or results[0].get("output","")
            bits = next((f"{i:03b}" for i in range(8) if marker+"-"+f"{i:03b}" in body), None)
            checks = dict(exact=calls==[ARGS]+[x | {"variant":"WebSearch"} for x in CHILDREN],
                          trace=[(t["name"],t["status"]) for t in wire.row["tools"]]==[
                              ("program","completed")]+[("web_search","failed")]*3,
                          approval=wire.grants==["allow-once"] and not wire.row["denied"],
                          answer=bool(bits) and answer==marker+"-"+bits)
            row["steps"].append(dict(bits=bits, **checks))
            require(all(checks.values()), "invalid_trace")
            require(bits=="111", "wrong_diagnostic")
        require(local["processes"][0]["exit"]==0, "exit")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--live", required=True, action="store_true")
    for field in ("baseline", "candidate", "out"):
        parser.add_argument("--"+field, required=True, type=Path)
    args = parser.parse_args()
    paths = dict(A=args.baseline.resolve(strict=True), B=args.candidate.resolve(strict=True),
                 runner=Path(__file__), meter=Path(kimi.__file__), client=Path(live.__file__),
                 settings=Path(search_access.__file__), report=Path(__file__).with_name("recall_live.py"))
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
    dump(args.out/"report.json", dict(schema="aster.k.search-limits.v1", pins=pins, model=model,
         trials=sha(ledger), release_eligible=False, **summarize(rows)))
    require(all(r["ok"] for r in rows), "search_validation_failure")


if __name__ == "__main__":
    main()
