"""Time real PTY symbol trials without recording client prompts or source text."""
import argparse
import json
import os
from pathlib import Path
import time
from unittest.mock import patch

from candidate import dump
import kimi
from live_cli import identity, require
from paired_report import cost_bound, token_ledger, units
from qualification import unique
from toolchain import EXE, sha
import tui_gates

TEST = "tui_capabilities::real_llm_tui_code_symbols_uses_the_language_service"
ORDER = "ABBA"


def timed_forward(handler, response, ctype, row, started):
    row["relay_start_ns"] = started
    try:
        return forward(handler, response, ctype, row, started)
    finally:
        row["relay_end_ns"] = time.monotonic_ns()


forward = kimi.Handler.forward


def gap(calls):
    streams = [c for c in calls if c.get("stream")]
    if [c.get("finish") for c in streams] != ["tool_calls","stop"]:
        return None
    begin, end = streams[0].get("relay_end_ns"), streams[1].get("relay_start_ns")
    if type(begin) is int and type(end) is int:
        return round((end-begin)/1e6,3)
    return None


def read(path):
    return json.loads(path.read_bytes(), object_pairs_hook=unique)


def audit(out):
    manifest = read(out/"manifest.json")
    require(manifest["model"] == kimi.SELECTED and manifest["runner"] == sha(Path(__file__))
            and manifest["tui"] == sha(Path(tui_gates.__file__)) and manifest["meter"] == sha(Path(kimi.__file__)),
            "probe_changed")
    rows = read(out/"trials.json")
    require("".join(r["arm"] for r in rows) == ORDER and all(r["test"] == TEST for r in rows), "order")
    result = {}
    for arm in "AB":
        subset = [r for r in rows if r["arm"] == arm]
        calls = [c for r in subset for c in r["requests"]]
        checks = []
        for r in subset:
            streams = [c for c in r["requests"] if c.get("stream")]
            checks.append(r["passed"] and r["exit"] == 0 and gap(streams) is not None and
                          all(c.get("model")==c.get("returned_model")==kimi.MODEL and c.get("status")==200
                              and c.get("sent_usage") and c.get("sent_finish") and not c.get("error")
                              and c.get("request_sha256") and c.get("response_sha256") for c in streams))
        result[arm] = dict(passed=checks,interval_ms=[gap(r["requests"]) for r in subset],
                           load=[r["load"] for r in subset],usage=token_ledger(calls))
    return dict(schema="aster.k.tui-symbol-timing.v1",release_eligible=False,arms=result,
                manifest=sha(out/"manifest.json"),trials=sha(out/"trials.json"),
                cost=cost_bound(*(units([c for r in rows if r["arm"]==a for c in r["requests"]]) for a in "AB")))


def run(profile,out):
    paths = {k:Path(v).resolve(strict=True) for k,v in read(profile).items()
             if k in ("test","helper","lsp","baseline","candidate")}
    clients = dict(zip("AB",[paths[k]/("aster"+EXE) for k in ("baseline","candidate")]))
    def inputs():
        return dict(model=kimi.SELECTED, test=TEST, runner=sha(Path(__file__)), meter=sha(Path(kimi.__file__)),
                    tui=sha(Path(tui_gates.__file__)),binary=sha(paths["test"]),helper=sha(paths["helper"]),
                    arms={k:identity(v) for k,v in clients.items()},
                    lsp={n:sha(paths["lsp"]/n) for n in ("typescript-language-server","tsserver")})
    out.mkdir(mode=0o700,parents=True)
    manifest = inputs()
    dump(out/"manifest.json",manifest)
    rows = []
    with patch.object(kimi.Handler,"forward",timed_forward):
        for arm in ORDER:
            load = os.getloadavg()[0]
            row = tui_gates.run_test(paths["test"],paths["helper"],clients[arm],TEST,arm,paths["lsp"],2400)
            row["load"] = load
            rows.append(row)
            print(arm,load,row["passed"],gap(row["requests"]),row["failure_types"],flush=True)
            require(not any(c.get("status") in (401,402,403) for c in row["requests"]), "auth")
    require(inputs()==manifest,"changed")
    dump(out/"trials.json",rows)
    dump(out/"report.json",audit(out))


if __name__=="__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--profile",type=Path)
    parser.add_argument("out",type=Path)
    args = parser.parse_args()
    if args.profile:
        run(args.profile,args.out)
    report = audit(args.out)
    require(report==read(args.out/"report.json"),"report")
    if args.profile and not all(all(a["passed"]) for a in report["arms"].values()):
        raise SystemExit(1)
