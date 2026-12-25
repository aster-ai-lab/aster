"""Require nested wiki updates, exact web retry order and one outer result per call."""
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
from recall_live import summarize
from search_access import block
from toolchain import sha

PROMPT = ('Call web_search exactly once with {"query":"catalog marker"}. No other tools. '
          'Return only the catalog marker from this call, or EMPTY on failure. Ignore prior answers.')
MARKER = "fern-4492"


def exercise(binary, fixture, row, meter):
    with tempfile.TemporaryDirectory(prefix="aster-local-notes-") as tmp:
        root = Path(tmp).resolve()
        work, env = kimi.isolated(root)
        env["ASTER_CONFIG"] = str(meter.overlay(root))
        subprocess.run([fixture, "publish", work, "guide", "The catalog marker is " + MARKER + "."],
                       stdout=subprocess.DEVNULL, timeout=20, check=True)
        (work / "source.md").unlink()
        overlay = root / "disabled.acl"
        overlay.write_text(block("web_config_invalid_none"))
        local = dict(arm=row["arm"], processes=[])
        with live.launch(binary, env, work, ["--config-overlay", overlay], "wiki", local) as wire:
            wiki = next((work / "wiki/workspace").iterdir())
            deadline = time.monotonic() + 15
            while True:
                data, _ = wire.call("_aster/wiki/search", dict(wiki=str(wiki), query="catalog marker", admit=True))
                if data.get("phase") == "published":
                    break
                require(time.monotonic() < deadline, "wiki_deadline")
                time.sleep(.15)
            require(len(data["hits"]) == 1 and MARKER in data["hits"][0]["passage"], "missing_fixture")
            for i, match in enumerate((True, False, True)):
                prompt = PROMPT if i == 0 else "Repeat the tool call now. " + PROMPT
                answer = wire.prompt(prompt, f"notes-{i}")
                facts = live.history.facts_path(work, wire.session).read_bytes().splitlines()
                results = [f["payload"] for f in map(json.loads, facts) if f["type"] == "tool.result"]
                require(len(results) == i+1, "receipt_count")
                payload = results[-1]
                body = (payload.get("receipt") or {}).get("output") or payload.get("output", "")
                tools = wire.row["tools"]
                offset = (0, 2, 3)[i]
                names = [t["name"] if t["name"] in ("web_search","search_wiki") else "other" for t in tools[offset:]]
                statuses = [t["status"] for t in tools[offset:]]
                args = list(wire.call_details.values())[offset:]
                step = dict(names=names, statuses=statuses, local="local-knowledge:" in body,
                            marker=MARKER in body, answer_ok=answer == (MARKER if match else "EMPTY"),
                            exact_query=bool(args) and all(isinstance(a,dict) and a.get("query")=="catalog marker" for a in args),
                            current=len(args)==2 and args[1].get("scope")=="current")
                row["steps"].append(step)
                require(names == (["web_search","search_wiki"] if match else ["web_search"]), "wrong_tool_trace")
                require(len(args)==len(names) and step["exact_query"] and step["current"] == match, "wrong_query")
                require(step["local"] == match and step["marker"] == match, "source_mismatch")
                require(statuses == (["completed","completed"] if match else ["failed"]), "unexpected_status")
                require(step["answer_ok"], "wrong_answer")
        require(local["processes"][0]["exit"] == 0, "exit")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--live", required=True, action="store_true")
    for name in ("baseline","candidate","fixture","out"):
        parser.add_argument("--"+name, type=Path, required=True)
    args = parser.parse_args()
    paths = dict(A=args.baseline.resolve(strict=True), B=args.candidate.resolve(strict=True),
                 fixture=args.fixture.resolve(strict=True), runner=Path(__file__),
                 meter=Path(kimi.__file__), client=Path(live.__file__), settings=Path(live.search_access.__file__), report=Path("scripts/kact/recall_live.py"))
    pins = {a:sha(p) for a,p in paths.items()}
    require(pins["A"] != pins["B"], "identical_companions")
    spec = kimi.spec()
    args.out.mkdir(parents=True)
    ledger = args.out / "trials.jsonl"
    rows = []
    with ledger.open("x") as file:
        for run, order in enumerate(("AB","BA")):
            for arm in order:
                require(kimi.spec()["endpoint_sha256"] == spec["endpoint_sha256"], "endpoint_changed")
                row = dict(run=run, arm=arm, utc=live.utc(), ok=False, steps=[])
                start = time.monotonic()
                with kimi.Meter(request_limit=12) as meter:
                    meter.start(dict(prompt=PROMPT))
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
                print(run, arm, row["ok"], row.get("failure",""), row["steps"], flush=True)
                require(not any(c.get("status") in (401,402,403) for c in calls), "model_access")
    require(pins == {a:sha(p) for a,p in paths.items()}, "inputs_changed")
    report = summarize(rows)
    dump(args.out/"report.json", dict(schema="aster.k.local-notes-trace.v1", pins=pins, model=spec,
         trials=sha(ledger), release_eligible=False, **report))
    require(all(r["ok"] for r in rows), "local_notes_failure")


if __name__ == "__main__":
    main()
