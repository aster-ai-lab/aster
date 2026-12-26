"""Exercise one persistent, isolated K ACP session offline for 24 hours."""
import argparse
import json
import math
from pathlib import Path
import subprocess
import sys
import tempfile
import time

from candidate import dump
from quality import inputs
from quality_external import acp_check, require
from session_contracts import Peer
from toolchain import ROOT, sha

DAY = 86400
INTERVAL = 2
ACTIONS = ("health", "scope", "mode", "reject-mode", "history", "cost", "help", "tools")


def validate(records, seconds):
    elapsed = peak = slowest = count = busy = 0
    for count, record in enumerate(records, 1):
        current, duration = record["elapsed"], record["batch_ms"]
        gap = current - elapsed
        require(record["batch"] == count and 0 < gap <= 60 and
                math.isfinite(duration) and 0 < duration <= gap * 1000, "incomplete or stalled soak")
        busy += duration / 1000
        require((count == 1 or gap >= INTERVAL) and current >= busy + (count-1)*INTERVAL,
                "soak timing excludes the inter-batch interval")
        elapsed = current
        slowest = max(slowest, duration)
        peak = max(peak, record["rss_kib"] or 0)
    require(count and elapsed >= seconds, "insufficient elapsed time")
    return dict(batches=count, actions=count*len(ACTIONS), elapsed=elapsed, max_batch_ms=slowest,
                peak_sampled_rss_kib=peak or None, completed_24h=elapsed >= DAY, release_eligible=False)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument("out", type=Path)
    parser.add_argument("--seconds", type=int, default=DAY)
    args = parser.parse_args()
    binary, out = args.binary.resolve(strict=True), args.out.resolve()
    require(out.is_relative_to(ROOT/"target") and args.seconds > 0, "invalid output or duration")
    before = inputs("acp", binary)
    driver = sha(Path(__file__))
    out.mkdir(parents=True)
    path = out/"samples.jsonl"
    with tempfile.TemporaryDirectory() as tmp, Peer(binary, Path(tmp).resolve()) as peer, \
            path.open("x", encoding="utf-8") as records:
        sid = peer.rpc("session/new", dict(cwd=str(peer.workspace), mcpServers=[]))["result"]["sessionId"]
        start = time.monotonic()
        previous = start
        i = 0
        while True:
            offset = i % len(ACTIONS)
            t = time.monotonic()
            for action in ACTIONS[offset:] + ACTIONS[:offset]:
                acp_check(peer, sid, action)
            duration = (time.monotonic() - t)*1000
            rss = None
            if i % 20 == 0 and sys.platform in ("darwin", "linux"):
                rss = int(subprocess.check_output(["ps", "-o", "rss=", "-p", str(peer.proc.pid)], timeout=5))
            current = time.monotonic()
            row = dict(batch=i+1, elapsed=current-start, batch_ms=duration, rss_kib=rss)
            print(json.dumps(row), file=records, flush=True)
            require(current - previous <= 60, "ACP heartbeat gap exceeded 60 seconds")
            if current - start >= args.seconds:
                break
            previous = current
            i += 1
            time.sleep(INTERVAL)
    require(peer.proc.returncode == 0 and before == inputs("acp", binary), "process or input drift")
    require(driver == sha(Path(__file__)), "soak driver changed during execution")
    with path.open(encoding="utf-8") as records:
        report = validate(map(json.loads, records), args.seconds)
    dump(out/"report.json", dict(**report, inputs=before, samples_sha256=sha(path), driver=driver))
    print(report)


if __name__ == "__main__":
    main()
