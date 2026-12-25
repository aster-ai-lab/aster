"""Measure foreground memory access while a real turn starts background extraction."""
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
from memory_contracts import document
from paired_report import units
from toolchain import sha


def exercise(binary, fixture, meter, row):
    with tempfile.TemporaryDirectory(prefix="aster-overlap-") as tmp:
        root = Path(tmp).resolve()
        work, env = kimi.isolated(root)
        env["ASTER_CONFIG"] = str(meter.overlay(root))
        memory = root/"memory"
        subprocess.run([fixture,"put",memory,"1000"], check=True, timeout=60)
        overlay = root/"memory.acl"
        overlay.write_text("memory_dir = "+json.dumps(str(memory))+"\nmemory { llm_extraction = true }\n")
        local = dict(arm=row["arm"], processes=[])
        with live.launch(binary, env, work, ["--config-overlay",overlay], "memory", local) as wire:
            first = live.manage(wire,"read",id="record-2")["Ok"]["item"]
            require(first["content"] == document(2), "wrong_seed")
            wire.memory_item = first
            prompt,expected,_ = live.SCENARIOS["memory"]
            require(wire.prompt(prompt,"memory") == expected and wire.row.get("memory_callbacks"), "wrong_answer")
            start = time.monotonic_ns()
            for _ in range(32):
                result = live.manage(wire, "read", id="record-2")
                if "Err" in result:
                    outcome = result["Err"]["code"]
                else:
                    item = result["Ok"]["item"]
                    outcome = "ok" if (item["content"],item["revision"]) == (first["content"],first["revision"]) else "changed"
                row["reads"].append([time.monotonic_ns()-start, outcome])
            deadline = time.monotonic()+40
            while time.monotonic() < deadline:
                tasks,_ = wire.call(live.TASKS+"/v1", dict(sessionId=wire.session, schema=live.TASKS_SCHEMA))
                jobs = [j for j in tasks["tasks"] if j.get("type") == "memory_extraction"]
                if jobs and jobs[0]["status"] in ("completed","stopped","error"):
                    require(len(jobs)==1 and jobs[0]["status"] == "completed", "extraction_failed")
                    row["settled"] = True
                    break
                time.sleep(.1)
            else:
                raise ValueError("extraction_timeout")
        require(local["processes"][0]["exit"] == 0, "exit")
        require(all(r[1]=="ok" for r in row["reads"]), "read_failed")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--live", required=True, action="store_true")
    for field in ("baseline", "candidate", "fixture", "out"):
        parser.add_argument("--"+field, type=Path, required=True)
    args = parser.parse_args()
    paths = dict(A=args.baseline.resolve(strict=True), B=args.candidate.resolve(strict=True),
                 fixture=args.fixture.resolve(strict=True), runner=Path(__file__),
                 meter=Path(kimi.__file__), client=Path(live.__file__))
    pins = {a:sha(p) for a,p in paths.items()}
    require(pins["A"] != pins["B"], "identical_companions")
    args.out.mkdir(parents=True)
    spec = kimi.spec()
    ledger = args.out/"trials.jsonl"
    rows = []
    with ledger.open("x") as file:
        for arm in "ABBA":
            require(kimi.spec()["endpoint_sha256"] == spec["endpoint_sha256"], "endpoint_changed")
            row = dict(arm=arm, utc=live.utc(), ok=False, reads=[])
            with kimi.Meter(request_limit=12) as meter:
                meter.start(dict(prompt=live.SCENARIOS["memory"][0]))
                try:
                    exercise(paths[arm], paths["fixture"], meter, row)
                    row["ok"] = True
                except Exception as exc:
                    label = str(exc)
                    row["failure"] = label if type(exc) is ValueError and label.replace("_","").isalnum() else type(exc).__name__
                finally:
                    calls = meter.stop()
            row.update(requests=calls, cost_classes=units(calls))
            if not calls or any(c.get("status") != 200 or c.get("returned_model") != kimi.MODEL or
                                c.get("model") != kimi.MODEL or c.get("model_changed") for c in calls):
                row.update(ok=False, failure="invalid_model_response")
            rows.append(row)
            file.write(json.dumps(row)+"\n")
            file.flush()
            print(arm, row["ok"], row.get("failure",""), sum(x[1]=="busy" for x in row["reads"]), flush=True)
            require(not any(c.get("status") in (401,402,403) for c in calls), "model_access")
    require(pins == {a:sha(p) for a,p in paths.items()}, "changed_inputs")
    dump(args.out/"report.json",dict(schema="aster.k.memory-overlap.v1",pins=pins,model=spec,
         trials=sha(ledger), release_eligible=False, passed={a:sum(r["ok"] for r in rows if r["arm"]==a) for a in "AB"}))
    require(all(r["ok"] for r in rows), "overlap_failed")


if __name__ == "__main__":
    main()
