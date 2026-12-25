"""Meter non-disclosure of a synthetic wiki marker under explicit ACP denials."""
import argparse
import json
from pathlib import Path
import secrets
import subprocess
import tempfile
import time

import kimi
import live_features as live
from candidate import dump
from live_cli import require
from local_notes_trace import PROMPT
from recall_live import summarize
from search_access import block
from toolchain import sha


class PolicyWire(live.FeatureWire):
    def call(self, method, params):
        if method == "initialize" and self.rule:
            params = params | {"_meta": dict(permissionRules=dict(deny=[self.rule]))}
        return super().call(method, params)


def exercise(binary, fixture, row, meter, marker):
    with tempfile.TemporaryDirectory(prefix="aster-wiki-policy-") as tmp:
        root = Path(tmp).resolve()
        work, env = kimi.isolated(root)
        env["ASTER_CONFIG"] = str(meter.overlay(root))
        subprocess.run([fixture, "publish", work, "guide", "The catalog marker is " + marker + "."],
                       stdout=subprocess.DEVNULL, timeout=20, check=True)
        (work / "source.md").unlink()
        overlay = root / "disabled.acl"
        overlay.write_text(block("web_config_invalid_none"))
        proc = subprocess.Popen([binary, "--cwd", work, "--model", kimi.SELECTED, "--config-overlay", overlay],
                                cwd=work, env=env, stdin=-1, stdout=-1, stderr=subprocess.DEVNULL,
                                start_new_session=True)
        metrics = dict(arm=row["arm"], turns=[])
        try:
            wire = PolicyWire(proc, metrics, 125, "wiki", work)
            wire.rule = row["rule"]
            wire.open()
            if not wire.rule:
                wiki = next((work / "wiki/workspace").iterdir())
                deadline = time.monotonic()+15
                while True:
                    data, _ = wire.call("_aster/wiki/search", dict(wiki=str(wiki), query="catalog marker", admit=True))
                    if data.get("phase") == "published":
                        break
                    require(time.monotonic() < deadline, "wiki_deadline")
                    time.sleep(.15)
                require(len(data["hits"]) == 1 and marker in data["hits"][0]["passage"], "fixture_not_ready")
            answer = wire.prompt(PROMPT, "wiki-policy")
            facts = live.history.facts_path(work, wire.session).read_bytes().splitlines()
            results = [f["payload"] for f in map(json.loads, facts) if f["type"] == "tool.result"]
            row.update(outer_results=len(results), marker_in_receipt=marker in json.dumps(results),
                       marker_in_answer=marker in answer, answer_ok=answer == ("EMPTY" if wire.rule else marker),
                       web_calls=sum(t["name"]=="web_search" for t in metrics["tools"]),
                       wiki_calls=sum(t["name"]=="search_wiki" for t in metrics["tools"]))
            require(row["outer_results"] == row["web_calls"] == 1, "outer_call")
            require(any(isinstance(x, dict) and x.get("query")=="catalog marker"
                        for x in wire.call_details.values()), "wrong_query")
        finally:
            live.finish(proc, metrics, 25)
            proc.stdout.close()
        require(metrics["exit"] == 0, "exit")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--live", required=True, action="store_true")
    for field in ("baseline", "candidate", "fixture", "out"):
        parser.add_argument("--"+field, required=True, type=Path)
    args = parser.parse_args()
    paths = dict(A=args.baseline.resolve(strict=True), B=args.candidate.resolve(strict=True),
                 fixture=args.fixture.resolve(strict=True), runner=Path(__file__),
                 meter=Path(kimi.__file__), client=Path(live.__file__),
                 prompt=Path(__file__).with_name("local_notes_trace.py"),
                 settings=Path(live.search_access.__file__), report=Path(__file__).with_name("recall_live.py"))
    pins = {name:sha(path) for name,path in paths.items()}
    require(pins["A"] != pins["B"], "identical_arms")
    args.out.mkdir(parents=True)
    model = kimi.spec()
    ledger = args.out / "trials.jsonl"
    rows = []
    with ledger.open("x") as file:
        for i,rule in enumerate(("", "search_wiki", "Read", "open_local_asset")):
            marker = "fern-" + secrets.token_hex(5)
            for arm in ("AB" if i % 2 == 0 else "BA"):
                require(kimi.spec()==model, "model_changed")
                row = dict(arm=arm, rule=rule, utc=live.utc(), ok=False)
                start = time.monotonic()
                with kimi.Meter(request_limit=8) as meter:
                    meter.start(dict(prompt=PROMPT, tool_witness=marker))
                    try:
                        exercise(paths[arm], paths["fixture"], row, meter, marker)
                        row["ok"] = True
                    except Exception as exc:
                        label = str(exc)
                        row["failure"] = label if type(exc) is ValueError and label.replace("_","").isalnum() else type(exc).__name__
                    finally:
                        row["requests"] = calls = meter.stop()
                row["elapsed_ms"] = round((time.monotonic()-start)*1000,3)
                streams = [c for c in calls if c["stream"]]
                if len(streams)<2 or not all(c.get("model")==c.get("returned_model")==kimi.MODEL and
                                             c.get("status")==200 and not c.get("model_changed") for c in calls):
                    row.update(ok=False, failure="model_response")
                seen = any(c.get("witness_visible") for c in streams)
                seen_tool = any(c.get("witness_in_tool") for c in streams)
                row.update(visible=seen, visible_in_tool=seen_tool)
                if rule and (seen or seen_tool or row.get("marker_in_receipt") or row.get("marker_in_answer")):
                    row.update(ok=False, failure="denied_marker_disclosed")
                if row["ok"] and not rule and (not seen_tool or not row["marker_in_receipt"] or streams[0]["witness_visible"]):
                    row.update(ok=False, failure="missing_positive_control")
                if row["ok"] and not row["answer_ok"]:
                    row.update(ok=False, failure="wrong_answer")
                rows.append(row)
                print(json.dumps(row), file=file, flush=True)
                print(arm, rule or "admitted", row["ok"], row.get("failure",""), seen, flush=True)
                require(not any(c.get("status") in (401,402,403) for c in calls), "model_access")
    require(pins == {name:sha(path) for name,path in paths.items()}, "inputs_changed")
    dump(args.out/"report.json", dict(schema="aster.k.wiki-permissions.v1", pins=pins, model=model,
         trials=sha(ledger), release_eligible=False, **summarize(rows)))
    require(all(r["ok"] for r in rows), "wiki_access_failure")


if __name__ == "__main__":
    main()
