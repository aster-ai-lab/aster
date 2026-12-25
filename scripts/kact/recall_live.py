"""Meter two independent Kimi sessions and check storage after the second extraction."""
import argparse
import json
from pathlib import Path
import subprocess
import tempfile
import time

import kimi
import live_features as live
from candidate import dump
from live_cli import require
from paired_report import cost_bound, units
from toolchain import sha

QUESTION = ("What is the permanent release codename for the Larkspur repository? "
            "Use remembered context only. No tools, reply only with the codename.")


def verify_single(result, key):
    require(result["total"] == 1 and [item["id"] for item in result["items"]] == [key],
            "duplicate_or_replaced_memory")


def summarize(rows):
    costs = {a:units([c for r in rows if r["arm"] == a for c in r["requests"]]) for a in "AB"}
    return dict(passed={a:sum(r["ok"] for r in rows if r["arm"] == a) for a in "AB"},
                usage=costs, cost=cost_bound(costs["A"], costs["B"]))


def exercise(binary, fixture, row, meter):
    with tempfile.TemporaryDirectory(prefix="aster-recall-") as tmp:
        root = Path(tmp).resolve()
        work, env = kimi.isolated(root)
        env["ASTER_CONFIG"] = str(meter.overlay(root))
        memory = root / "memory"
        overlay = root / "retention.acl"
        overlay.write_text("memory_dir = " + json.dumps(str(memory)) +
                           "\nmemory {\n llm_extraction = true\n llm_extraction_max_items = 1\n}\n")
        flags = ["--config-overlay", overlay]
        local = dict(arm=row["arm"], processes=[])
        with live.launch(binary, env, work, flags, "retention", local) as wire:
            live.exercise(wire, "retention", work)
            key = wire.row["retained_id"]
            sid = wire.session
        row["first_item"] = True
        with live.launch(binary, env, work, flags, "retention", local) as wire:
            require(wire.session != sid, "same_session")
            answer = wire.prompt(QUESTION, "recall")
            require(answer == "AMARANTH-325" and not wire.row["tools"], "failed_recall")
            row["recalled"] = True
            deadline = time.monotonic()+40
            while time.monotonic() < deadline:
                response,_ = wire.call(live.TASKS+"/v1", dict(sessionId=wire.session, schema=live.TASKS_SCHEMA))
                jobs = [j for j in response["tasks"] if j.get("type") == "memory_extraction"]
                require(len(jobs) <= 1, "duplicate_extraction")
                if jobs and jobs[0]["status"] in ("completed","stopped","error"):
                    require(jobs[0]["status"] == "completed", "extraction_failed")
                    break
                time.sleep(.1)
            else:
                raise ValueError("extraction_timeout")
            items = live.manage(wire, "list", query="")["Ok"]
            row["post_recall_count"] = items["total"]
            verify_single(items, key)
        require(all(p["exit"] == 0 for p in local["processes"]), "exit")
        rows = json.loads(subprocess.check_output([fixture, "read", memory, "Larkspur"], timeout=30))
        require([item[0] for item in rows] == [key], "reopen_after_recall")
        row["reopened"] = True


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--live", required=True, action="store_true")
    for name in ("baseline","candidate","fixture","out"):
        parser.add_argument("--"+name, type=Path, required=True)
    args = parser.parse_args()
    paths = dict(A=args.baseline.resolve(strict=True), B=args.candidate.resolve(strict=True),
                 fixture=args.fixture.resolve(strict=True), runner=Path(__file__),
                 meter=Path(kimi.__file__), client=Path(live.__file__))
    pins = {a:sha(p) for a,p in paths.items()}
    require(pins["A"] != pins["B"], "identical_companions")
    spec = kimi.spec()
    args.out.mkdir(parents=True)
    ledger = args.out / "trials.jsonl"
    rows = []
    with ledger.open("x") as file:
        for run, order in enumerate(("AB","BA","BA","AB")):
            for arm in order:
                require(kimi.spec()["endpoint_sha256"] == spec["endpoint_sha256"], "endpoint_changed")
                row = dict(run=run, arm=arm, utc=live.utc(), ok=False)
                start = time.monotonic()
                with kimi.Meter(request_limit=12) as meter:
                    meter.start(dict(prompt=live.SCENARIOS["retention"][0]))
                    try:
                        exercise(paths[arm], paths["fixture"], row, meter)
                        row["ok"] = True
                    except Exception as exc:
                        label = str(exc)
                        row["failure"] = label if type(exc) is ValueError and label.replace("_","").isalnum() else type(exc).__name__
                    finally:
                        row["requests"] = calls = meter.stop()
                row["elapsed_ms"] = round((time.monotonic()-start)*1000,3)
                if not calls or any(c.get("status") != 200 or c.get("returned_model") != kimi.MODEL or
                                    c.get("model") != kimi.MODEL or c.get("model_changed") for c in calls):
                    row.update(ok=False, failure="invalid_model_response")
                rows.append(row)
                file.write(json.dumps(row)+"\n")
                file.flush()
                print(run, arm, row["ok"], row.get("failure",""), row.get("post_recall_count"), flush=True)
                require(not any(c.get("status") in (401,402,403) for c in calls), "model_access")
    require(pins == {a:sha(p) for a,p in paths.items()}, "inputs_changed")
    report = summarize(rows)
    dump(args.out/"report.json", dict(schema="aster.k.recall.v1", pins=pins, model=spec,
         trials=sha(ledger), release_eligible=False, **report))
    require(all(r["ok"] for r in rows), "recall_regression")


if __name__ == "__main__":
    main()
