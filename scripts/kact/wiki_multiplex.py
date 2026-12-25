"""Measure session routing during a second session/new and a subsequent lookup."""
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


class RoutedHost(wiki_sessions.Host):
    def new_session(self):
        self.pending = []
        self.opening = True
        prior = self.session
        super().new_session()
        self.opening = False
        require(self.session and self.session != prior, "session_reused")
        if prior:
            self.prior = prior
        for packet, when in self.pending:
            self.route(packet, when, True)
        self.pending.clear()

    def process(self, packet, when):
        if self.opening and "id" not in packet and packet.get("params", {}).get("sessionId"):
            self.pending.append((packet, when))
            return
        self.route(packet, when, False)

    def route(self, packet, when, early):
        params = packet.get("params") or {}
        sid = params.get("sessionId")
        update = params.get("update") or {}
        method = packet.get("method")
        kind = update.get("sessionUpdate") if method == "session/update" else method
        if sid is not None:
            require(sid == self.session or sid == self.prior, "unknown_session")
            current = sid == self.session
            other = self.markers[0] if sid == self.second or (self.prior and current) else self.markers[1]
            require(other not in json.dumps(packet), "wrong_notification_marker")
            if early or not current:
                allowed = {"usage_update","session_info_update","available_commands_update","current_mode_update",
                           "config_option_update","_aster/session_notification","_aster/queue/changed"}
                self.route_log.append(dict(during_open=early, owner="current" if current else "prior",
                                           kind=kind if kind in allowed else "other"))
                require("id" not in packet and kind in allowed, "unexpected_routed_event")
                if not current:
                    return
        super().process(packet, when)


def run(binary, row, meter, markers):
    with tempfile.TemporaryDirectory(prefix="aster-wiki-mux-") as tmp:
        root = Path(tmp).resolve()
        work, env = kimi.isolated(root)
        env["ASTER_CONFIG"] = str(meter.overlay(root))
        overlay = root/"disabled.acl"
        overlay.write_text(block("web_config_invalid_none"))
        proc = subprocess.Popen([binary, "--cwd", work, "--model", kimi.SELECTED, "--config-overlay", overlay],
                                cwd=work, env=env, stdin=-1, stdout=-1, stderr=subprocess.DEVNULL,
                                start_new_session=True)
        metrics = dict(arm=row["arm"], turns=[])
        try:
            host = RoutedHost(proc, metrics, 125, "wiki-sessions", work)
            host.opening, host.prior, host.second = False, None, None
            host.markers, host.route_log = markers, row["routing"]
            init, _ = host.call("initialize", dict(protocolVersion=1, clientCapabilities={}))
            require(init["_meta"]["modelState"]["currentModelId"] == kimi.SELECTED, "initialized_model")
            host.new_session()
            first = host.session
            host.step("hit", markers[0], "first", row)
            host.new_session()
            host.second = host.session
            host.step("hit", markers[1], "second", row)
            for i, session in enumerate((first, host.second)):
                data = live.history.facts_path(work, session).read_bytes()
                require(markers[i].encode() in data and markers[1-i].encode() not in data, "mixed_history")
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
                 host=Path(wiki_sessions.__file__), prompt=Path(__file__).with_name("local_notes_trace.py"),
                 settings=Path(live.search_access.__file__), report=Path(__file__).with_name("recall_live.py"))
    pins = {key:sha(p) for key,p in paths.items()}
    require(pins["A"] != pins["B"], "identical_arms")
    args.out.mkdir(parents=True)
    ledger = args.out/"trials.jsonl"
    rows = []
    model = kimi.spec()
    with ledger.open("x") as file:
        for repeat, order in enumerate(("AB","BA")):
            markers = ["fern-"+secrets.token_hex(5) for _ in range(2)]
            for arm in order:
                require(kimi.spec() == model, "model_changed")
                row = dict(arm=arm, repeat=repeat, utc=live.utc(), ok=False, steps=[], routing=[])
                start = time.monotonic()
                with kimi.Meter(request_limit=12) as meter:
                    meter.start(dict(prompt=wiki_sessions.PROMPT, tool_witness=markers[0]))
                    try:
                        run(paths[arm], row, meter, markers)
                        row["ok"] = True
                    except Exception as exc:
                        label = str(exc)
                        row["failure"] = label if type(exc) is ValueError and label.replace("_","").isalnum() else type(exc).__name__
                    finally:
                        row["requests"] = calls = meter.stop()
                row["elapsed_ms"] = round((time.monotonic()-start)*1000,3)
                streams = [c for c in calls if c["stream"]]
                if not streams or not all(c.get("model")==c.get("returned_model")==kimi.MODEL and
                                          c.get("status")==200 and not c.get("model_changed") for c in calls):
                    row.update(ok=False, failure="model_response")
                if row["ok"] and ([i for i,c in enumerate(streams) if c.get("witness_visible")] != [1]
                                  or not streams[1]["witness_in_tool"]):
                    row.update(ok=False, failure="marker_scope")
                rows.append(row)
                print(json.dumps(row), file=file, flush=True)
                print(arm, repeat, row["ok"], row.get("failure",""), row["routing"], flush=True)
                require(not any(c.get("status") in (401,402,403) for c in calls), "model_access")
    require(pins == {key:sha(p) for key,p in paths.items()}, "inputs_changed")
    dump(args.out/"report.json", dict(schema="aster.k.wiki-multiplex.v1", pins=pins, model=model,
         trials=sha(ledger), release_eligible=False, **summarize(rows)))
    require(all(r["ok"] for r in rows), "routing_failure")


if __name__ == "__main__":
    main()
