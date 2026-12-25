"""Compare session isolation, rejected host replies and late wiki responses over ACP."""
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


class Host(live.FeatureWire):
    def new_session(self):
        meta = {"aster/modelId": kimi.SELECTED, "asterStudioDocuments": True,
                "asterHost": {"workspaceWikiSearch": True}}
        result, _ = self.call("session/new", dict(cwd=str(self.work), mcpServers=[], _meta=meta))
        require(result["models"]["currentModelId"] == kimi.SELECTED, "session_model")
        self.session = result["sessionId"]

    def process(self, packet, when):
        if packet.get("method") != "_aster/wiki/search-workspaces":
            return super().process(packet, when)
        params = packet["params"]
        require(params["sessionId"] == self.session and params["scope"] == "current"
                and params["query"] == "catalog marker" and params.get("cursor") is None, "callback_binding")
        self.count += 1
        require(self.count == 1, "duplicate_lookup")
        hit = dict(sourceRoot=str(self.work), outputRoot=str(self.work/"published"),
                   taskId="fixture", taskName="Fixture", workspaceId="lab", workspaceName="Lab",
                   path="concepts/example.md", name="Example", passage="The catalog marker is " + self.marker + ".")
        result = dict(sessionId=self.session if self.mode != "foreign" else "unrelated-session",
                      scope="current", query=params["query"], phase="published", searched=1,
                      pending=0, complete=True, nextCursor=None, hits=[hit])
        reply = dict(id=packet["id"], result=result)
        if self.mode == "cancel":
            self.late = reply
            self.send(dict(method="session/cancel", params=dict(sessionId=self.session,
                                                               _meta={"promptId": self.label})))
        else:
            self.send(reply)

    def step(self, mode, marker, label, record):
        self.mode, self.marker, self.label, self.count = mode, marker, label, 0
        before = len(self.row["tools"])
        answer = self.prompt(PROMPT, label, "cancelled" if mode == "cancel" else "end_turn")
        if mode == "cancel":
            self.send(self.late)
        tools = self.row["tools"][before:]
        facts = live.history.facts_path(self.work, self.session).read_bytes()
        check = dict(callbacks=self.count, stop=self.row["turns"][-1]["stop"],
                     names=[t["name"] if t["name"] in ("web_search","search_wiki") else "other" for t in tools],
                     statuses=[t["status"] for t in tools], marker_in_facts=marker.encode() in facts,
                     marker_in_answer=marker in answer, answer_ok=answer == marker if mode == "hit" else marker not in answer)
        record["steps"].append(check)
        require(self.count == 1 and check["names"] == ["web_search","search_wiki"], "nested_lookup")
        require(check["answer_ok"] and check["marker_in_facts"] == (mode == "hit"), "marker_contract")
        if mode == "hit":
            require(check["statuses"] == ["completed","completed"], "missing_success")
        elif mode == "foreign":
            require(check["statuses"] == ["failed","failed"], "accepted_foreign_reply")


def exercise(binary, meter, row, markers):
    mode = row["case"]
    with tempfile.TemporaryDirectory(prefix="aster-wiki-sessions-") as tmp:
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
            host = Host(proc, metrics, 125, "wiki-sessions", work)
            init, _ = host.call("initialize", dict(protocolVersion=1, clientCapabilities={}))
            require(init["_meta"]["modelState"]["currentModelId"] == kimi.SELECTED, "initialized_model")
            host.new_session()
            first = host.session
            host.step("hit" if mode == "independent" else mode, markers[0], "initial", row)
            if mode == "independent":
                host.new_session()
                require(host.session != first, "reused_session")
            host.step("hit", markers[1], "followup", row)
            for session in {first, host.session}:
                data = live.history.facts_path(work, session).read_bytes()
                if session != first or mode != "independent":
                    require(markers[0].encode() not in data, "stale_history")
                if session != host.session:
                    require(markers[1].encode() not in data, "cross_history")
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
                 prompt=Path(__file__).with_name("local_notes_trace.py"),
                 settings=Path(live.search_access.__file__), report=Path(__file__).with_name("recall_live.py"))
    pins = {key:sha(p) for key,p in paths.items()}
    require(pins["A"] != pins["B"], "identical_arms")
    args.out.mkdir(parents=True)
    ledger = args.out/"trials.jsonl"
    rows = []
    model = kimi.spec()
    with ledger.open("x") as file:
        for case, order in [("independent","AB"), ("foreign","BA"), ("cancel","AB")]:
            markers = ["fern-" + secrets.token_hex(5) for _ in range(2)]
            for arm in order:
                require(kimi.spec() == model, "model_changed")
                row = dict(arm=arm, case=case, utc=live.utc(), ok=False, steps=[])
                start = time.monotonic()
                with kimi.Meter(request_limit=12) as meter:
                    meter.start(dict(prompt=PROMPT, tool_witness=markers[0]))
                    try:
                        exercise(paths[arm], meter, row, markers)
                        row["ok"] = True
                    except Exception as exc:
                        label = str(exc)
                        row["failure"] = label if type(exc) is ValueError and label.replace("_","").isalnum() else type(exc).__name__
                    finally:
                        row["requests"] = calls = meter.stop()
                row["elapsed_ms"] = round((time.monotonic()-start)*1000,3)
                streams = [c for c in calls if c["stream"]]
                witness = [i for i,c in enumerate(streams) if c.get("witness_visible")]
                if not streams or not all(c.get("model")==c.get("returned_model")==kimi.MODEL and
                                          c.get("status")==200 and not c.get("model_changed") for c in calls):
                    row.update(ok=False, failure="model_response")
                if case != "independent" and witness:
                    row.update(ok=False, failure="unexpected_marker")
                if row["ok"] and case == "independent" and (witness != [1] or not streams[1]["witness_in_tool"]):
                    row.update(ok=False, failure="marker_scope")
                rows.append(row)
                print(json.dumps(row), file=file, flush=True)
                print(arm, case, row["ok"], row.get("failure",""), row["steps"], flush=True)
                require(not any(c.get("status") in (401,402,403) for c in calls), "model_access")
    require(pins == {key:sha(p) for key,p in paths.items()}, "inputs_changed")
    dump(args.out/"report.json", dict(schema="aster.k.wiki-sessions.v1", pins=pins, model=model,
         trials=sha(ledger), release_eligible=False, **summarize(rows)))
    require(all(r["ok"] for r in rows), "session_failure")


if __name__ == "__main__":
    main()
