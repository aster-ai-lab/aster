"""Observe failed Desktop RPC method names without retaining IDs, parameters or errors."""
import argparse
from collections import Counter
import json
from pathlib import Path
from unittest.mock import patch

import client_trials
import live_desktop
from candidate import dump
from toolchain import sha

METHODS = frozenset("""
app.hello app.setBadge app.presence spirits prefs.get prefs.set agents.list projects.list settings.get
voice.status threads.list threads.active threads.open agents.options threads.start workspace.worktrees
workspace.gitStatus app.checkUpdate
""".split())


class Tracker:
    def __init__(self, counts):
        self.pending = {}
        self.counts = counts

    def observe(self, raw, sent):
        try:
            packet = json.loads(raw)
        except (TypeError,ValueError):
            return
        if not isinstance(packet,dict):
            return
        key = packet.get("id")
        if type(key) not in (int,str):
            if not sent and packet.get("error"):
                self.counts["unmatched"] += 1
            return
        if sent:
            name = packet.get("method")
            self.pending[key] = name if isinstance(name,str) and name in METHODS else "other"
        elif not packet.get("event"):
            method = self.pending.pop(key,"unmatched")
            if packet.get("error"):
                self.counts[method] += 1


def trace(args):
    observed = {}
    original = live_desktop.Monitor.watch

    def watch(monitor, ws):
        row = monitor.row
        # A reload opens a new socket. Its request IDs may start from one again.
        key = row["task"]+"/"+row["arm"]
        tracker = Tracker(observed.setdefault(key,Counter()))
        ws.on("framesent",lambda data:tracker.observe(data,True))
        ws.on("framereceived",lambda data:tracker.observe(data,False))
        original(monitor,ws)

    args.client = "desktop"
    args.size = [1320,850]
    args.seed = 20261222
    args.resume = False
    with patch.object(live_desktop.Monitor,"watch",watch):
        passed = client_trials.run(args)
    rows = [json.loads(line) for line in (args.out/"trials.jsonl").read_text().splitlines()]
    for row in rows:
        key = row["task"]+"/"+row["arm"]
        if sum(observed.get(key,{}).values())!=row.get("rpc_errors",0):
            raise ValueError("unreconciled_rpc_errors")
    dump(args.out/"diagnostic.json",dict(schema="aster.k.desktop-rpc.v1",diagnostic_only=True,
         observer=sha(Path(__file__)),seal=sha(args.out/"sealed.json"),errors=observed,all_passed=passed))
    return passed


if __name__=="__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--live",action="store_true",required=True)
    for field in ("baseline","candidate","host","out"):
        parser.add_argument("--"+field,type=Path,required=True)
    parser.add_argument("--cases",nargs="+",required=True)
    if not trace(parser.parse_args()):
        raise SystemExit(1)
