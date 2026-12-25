"""Compare raw model arguments with sanitized nested wiki inputs and ACP callbacks."""
import argparse
import json
from pathlib import Path
import secrets
import subprocess
import tempfile
import time

import kimi
import live_features as live
import wiki_sessions
from candidate import dump
from live_cli import require
from recall_live import summarize
from search_access import block
from toolchain import sha

RAW = "catalog marker https://fixture:example@example.com/release?fixture=discard#private"
SAFE = "catalog marker https://example.com/release"
PROMPT = ('Call web_search exactly once with the exact synthetic JSON ' + json.dumps({"query": RAW}) +
          '. No other tools. Return only the catalog marker from this call, or EMPTY on failure.')


class QueryHost(wiki_sessions.Host):
    def process(self, packet, when):
        if packet.get("method") != "_aster/wiki/search-workspaces":
            return super().process(packet, when)
        params = packet["params"]
        self.count += 1
        self.callback_ok = (self.count == 1 and params["sessionId"] == self.session and
                            params["scope"] == "current" and params["query"] == SAFE and
                            params.get("cursor") is None)
        require(self.callback_ok, "callback_binding")
        hit = dict(sourceRoot=str(self.work), outputRoot=str(self.work/"published"),
                   taskId="fixture", taskName="Fixture", workspaceId="lab", workspaceName="Lab",
                   path="concepts/example.md", name="Example", passage="The catalog marker is " + self.marker + ".")
        result = dict(sessionId=self.session, scope="current", query=SAFE, phase="published",
                      searched=1, pending=0, complete=True, nextCursor=None, hits=[hit])
        self.send(dict(id=packet["id"], result=result))


def exercise(binary, row, meter):
    marker = secrets.token_hex(8)
    with tempfile.TemporaryDirectory(prefix="aster-wiki-query-") as tmp:
        root = Path(tmp).resolve()
        work, env = kimi.isolated(root)
        env["ASTER_CONFIG"] = str(meter.overlay(root))
        overlay = root/"search.acl"
        overlay.write_text(block("web_config_invalid_none"))
        metrics = dict(arm=row["arm"], turns=[])
        proc = subprocess.Popen([binary, "--cwd", work, "--model", kimi.SELECTED, "--config-overlay", overlay],
                                cwd=work, env=env, stdin=-1, stdout=-1, stderr=subprocess.DEVNULL,
                                start_new_session=True)
        try:
            host = QueryHost(proc, metrics, 125, "wiki-query", work)
            init, _ = host.call("initialize", dict(protocolVersion=1, clientCapabilities={}))
            require(init["_meta"]["modelState"]["currentModelId"] == kimi.SELECTED, "initialized_model")
            host.new_session()
            host.marker, host.count = marker, 0
            answer = host.prompt(PROMPT, "wiki-url")
            args = list(host.call_details.values())
            facts = live.history.facts_path(work, host.session).read_bytes().splitlines()
            results = [f["payload"] for f in map(json.loads, facts) if f["type"] == "tool.result"]
            require(len(results) == 1, "receipt_count")
            body = (results[0].get("receipt") or {}).get("output") or results[0].get("output", "")
            checks = dict(raw=len(args)==2 and args[0].get("query")==RAW,
                          nested=len(args)==2 and args[1].get("query")==SAFE and args[1].get("scope")=="current",
                          callback=host.count==1 and host.callback_ok, answer=answer==marker,
                          trace=[(t["name"],t["status"]) for t in metrics["tools"]]==[
                              ("web_search","completed"),("search_wiki","completed")],
                          receipt=marker in body and "local-knowledge:" in body and
                              not any(x in body for x in ("fixture:example@", "fixture=discard", "#private")))
            row["steps"].append(checks)
            require(all(checks.values()), "query_mismatch")
        finally:
            live.finish(proc, metrics, 25)
            proc.stdout.close()
        require(metrics["exit"] == 0, "exit")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--live", required=True, action="store_true")
    for field in ("baseline", "candidate", "out"):
        parser.add_argument("--"+field, required=True, type=Path)
    args = parser.parse_args()
    paths = dict(A=args.baseline.resolve(strict=True), B=args.candidate.resolve(strict=True),
                 runner=Path(__file__), meter=Path(kimi.__file__), client=Path(live.__file__),
                 host=Path(wiki_sessions.__file__), settings=Path(live.search_access.__file__), report=Path(__file__).with_name("recall_live.py"))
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
    dump(args.out/"report.json", dict(schema="aster.k.wiki-query.v1", pins=pins, model=model,
         trials=sha(ledger), release_eligible=False, **summarize(rows)))
    require(all(r["ok"] for r in rows), "search_validation_failure")


if __name__ == "__main__":
    main()
