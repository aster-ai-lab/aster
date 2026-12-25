"""Measure whether an ACP client waits for HTTP EOF after the final real Kimi SSE event."""
import argparse
import json
from pathlib import Path
import secrets
import select
import socket
import tempfile
import time

import kimi
import live_features as live
from candidate import dump
from live_cli import require
from recall_live import summarize
from toolchain import sha

GRACE_MS = 15


class EndProbe(kimi.Handler):
    def send_chunk(self, row, frame):
        if row["stream"] and frame:
            if frame.strip() == b"data: [DONE]":
                row["done_event"] = True
        if row["stream"] and not frame:
            start = time.monotonic()
            ready, _, _ = select.select([self.connection], [], [], GRACE_MS/1000)
            try:
                row["closed_before_end"] = bool(ready) and self.connection.recv(1, socket.MSG_PEEK) == b""
            except ConnectionResetError:
                row["closed_before_end"] = True
            row["wait_ms"] = round((time.monotonic()-start)*1000, 3)
        super().send_chunk(row, frame)


def exercise(binary, arm, repeat):
    marker = secrets.token_hex(6)
    prompt = "Return exactly this string without punctuation, commentary or tools: " + marker
    row = dict(arm=arm, repeat=repeat, utc=live.utc(), ok=False)
    local = dict(arm=arm, processes=[])
    start = time.monotonic()
    with tempfile.TemporaryDirectory(prefix="aster-stream-end-") as tmp, kimi.Meter(request_limit=5) as meter:
        root = Path(tmp).resolve()
        work, env = kimi.isolated(root)
        env["ASTER_CONFIG"] = str(meter.overlay(root))
        meter.RequestHandlerClass = EndProbe
        meter.start(dict(prompt=prompt))
        try:
            with live.launch(binary, env, work, [], "stream_end", local) as wire:
                row["answer"] = wire.prompt(prompt, "finish") == marker
                row["no_tools"] = not wire.row["tools"] and not wire.grants
            row["exit"] = local["processes"][0]["exit"]
        except Exception as err:
            row["failure"] = type(err).__name__
        finally:
            row["requests"] = calls = meter.stop()
    streams = [c for c in calls if c.get("stream")]
    row["elapsed_ms"] = round((time.monotonic()-start)*1000, 3)
    row["ok"] = bool(row.get("answer") and row.get("no_tools") and row.get("exit") == 0 and
                     len(streams) == 1 and streams[0].get("has_prompt") and streams[0].get("done_event") and
                     streams[0].get("closed_before_end") is False and streams[0].get("finish") == "stop" and
                     all(c.get("status")==200 and c.get("model")==c.get("returned_model")==kimi.MODEL and
                         c.get("sent_usage") and c.get("sent_finish") and not c.get("disconnected") and
                         not c.get("model_changed") for c in calls))
    return row


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--live", required=True, action="store_true")
    for name in ("baseline", "candidate", "out"):
        p.add_argument("--"+name, type=Path, required=True)
    args = p.parse_args()
    paths = dict(A=args.baseline.resolve(strict=True), B=args.candidate.resolve(strict=True),
                 runner=Path(__file__), meter=Path(kimi.__file__), client=Path(live.__file__),
                 report=Path(__file__).with_name("recall_live.py"))
    pins = {k:sha(v) for k,v in paths.items()}
    require(pins["A"] != pins["B"], "identical_arms")
    spec = kimi.spec()
    args.out.mkdir(parents=True)
    ledger = args.out/"trials.jsonl"
    rows = []
    with ledger.open("x") as out:
        for repeat, order in enumerate(("AB", "BA")):
            for arm in order:
                require(kimi.spec()==spec, "model_changed")
                row = exercise(paths[arm], arm, repeat)
                print(json.dumps(row), file=out, flush=True)
                rows.append(row)
                print(arm, repeat, row["ok"], [c.get("closed_before_end") for c in row["requests"]
                                              if c.get("stream")], flush=True)
                require(not any(c.get("status") in (401,402,403) for c in row["requests"]), "model_access")
    require(pins == {k:sha(v) for k,v in paths.items()}, "inputs_changed")
    dump(args.out/"report.json", dict(schema="aster.k.stream-end.v1", pins=pins, model=spec,
         wait_ms=GRACE_MS, trials=sha(ledger), release_eligible=False, **summarize(rows)))
    require(all(r["ok"] for r in rows), "stream_eof_failure")


if __name__ == "__main__":
    main()
