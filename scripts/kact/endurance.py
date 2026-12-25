"""Sustained ACP availability on two persistent processes with periodic live Kimi turns."""
import argparse
from contextlib import ExitStack, contextmanager
import json
import math
import os
from pathlib import Path
import subprocess
import tempfile
import time

import kimi
from candidate import dump
from paired_report import distribution, price_envelope, token_ledger
from paired_run import Wire, finish, fixture, ms, now, utc
from qualification import inputs, pairs, require
from toolchain import EXE, sha


DURATION = 72 * 3600
PERIOD = 60
LIVE_PERIOD = 2 * 3600


def sample_rss(pid):
    value = subprocess.check_output(["ps", "-p", str(pid), "-o", "rss="], timeout=10)
    return int(value.strip()) * 1024


@contextmanager
def persistent(binary, root, summary):
    root.mkdir()
    with kimi.Meter(request_limit=96) as meter:
        dummy = dict(prompt="", files={})
        work, env = fixture(root, dummy, meter)
        meter.start(dummy)
        try:
            proc = subprocess.Popen([binary, "--cwd", work, "--model", kimi.SELECTED], env=env, cwd=work,
                                    stdin=-1, stdout=-1, stderr=subprocess.DEVNULL, start_new_session=True)
            try:
                wire = Wire(proc, {}, 180)
                init, _ = wire.call("initialize", dict(protocolVersion=1, clientCapabilities={}))
                require(init["protocolVersion"] == 1 and init["_meta"]["asterCode"] is True and
                        init["_meta"]["modelState"]["currentModelId"] == kimi.SELECTED, "initialize")
                opened, _ = wire.call("session/new", dict(cwd=str(work), mcpServers=[],
                                                          _meta={"aster/modelId": kimi.SELECTED}))
                require(opened["models"]["currentModelId"] == kimi.SELECTED, "session_model")
                wire.session = opened["sessionId"]
                yield wire, meter
            finally:
                finish(proc, summary, 30)
                proc.stdout.close()
        finally:
            rows = meter.stop()
            summary.update(attempts=len(rows), tokens=token_ledger(rows), requests=rows)


def live_turn(wire, meter, tick):
    label = f"endurance-{tick}"
    expected = f"ORBIT-{tick:06}"
    meter.prompt = f"Reply exactly {expected}. No tools, no punctuation, no other text."
    wire.text.clear()
    wire.row.pop("ttft_ms", None)
    before = len(meter.rows)
    response, end = wire.call("session/prompt", dict(sessionId=wire.session, _meta={"promptId":label},
                                                   prompt=[dict(type="text", text=meter.prompt)]))
    # Retention can start at the end of a successful ACP response. The
    # process remains alive, so the usual EOF barrier cannot drain it.
    # Keep the response time above independent of this accounting period.
    until = time.monotonic()+35
    idle = None
    while True:
        with meter.lock:
            calls = [dict(row) for row in meter.rows[before:]]
        if calls and all("model_ms" in r or r.get("error") for r in calls):
            if idle is None or idle[0] != len(calls):
                idle = (len(calls), time.monotonic())
            if time.monotonic()-idle[1] >= .5:
                break
        else:
            idle = None
        if time.monotonic() >= until:
            break
        time.sleep(.05)
    require(not any(row.get("status") in (401, 402, 403) for row in calls), "authorization_or_quota")
    correct = (response.get("stopReason") == "end_turn" and response.get("_meta", {}).get("promptId") == label
               and "".join(wire.text).strip() == expected and not wire.calls and not wire.row["approvals"])
    verified = (any(r.get("stream") and r.get("has_prompt") for r in calls)
                and all(r.get("model") == kimi.MODEL and not r.get("model_changed") and r.get("status") == 200
                        and r.get("finish") and not r.get("error") for r in calls))
    return dict(correct=correct, live_confirmed=verified, prompt_ms=ms(wire.prompt_start, end),
                ttft_ms=wire.row.get("ttft_ms"), requests=calls)


def check(pair, arm, tick, start, live):
    wire, meter = pair
    t0 = now()
    health, _ = wire.call("_aster/health", {})
    info, t1 = wire.call("_aster/session/info", dict(sessionId=wire.session))
    require(health == {"ok":True} and info["result"]["model"] == kimi.SELECTED and
            info["result"]["sessionId"] == wire.session, "continuity")
    turn = live_turn(wire, meter, tick) if live else None
    return dict(arm=arm, tick=tick, utc=utc(), elapsed_ms=ms(start), health_ms=ms(t0,t1),
                rss_bytes=sample_rss(wire.proc.pid), turn=turn,
                ok=turn is None or (turn["live_confirmed"] and turn["correct"]))


def timing(seconds):
    count = math.ceil(seconds/PERIOD)
    for tick in range(count+1):
        yield tick, min(seconds, tick*PERIOD), (tick*PERIOD % LIVE_PERIOD == 0 or tick == count)


def run(profile, seconds):
    paths = inputs(profile, "smoke")
    out = paths["out"].parent / "endurance"
    out.mkdir(parents=True, mode=0o700)
    manifest = dict(schema="aster.k.endurance.v1", seconds=seconds, period=PERIOD, live_period=LIVE_PERIOD,
                    arms=pairs(paths), model=kimi.spec(), started=utc(), runner=sha(Path(__file__)),
                    required_seconds=DURATION, release_eligible=False)
    dump(out / "manifest.json", manifest)
    raw = out/"samples.jsonl"
    arms = {"A":{}, "B":{}}
    t0 = now()
    failure = None
    try:
        with ExitStack() as stack:
            root = Path(stack.enter_context(tempfile.TemporaryDirectory())).resolve()
            workers = {arm:stack.enter_context(persistent(paths[folder]/("aster-acp"+EXE), root/arm, arms[arm]))
                       for arm,folder in zip("AB", ("baseline", "candidate"))}
            t0 = now()
            with raw.open("x", encoding="utf8") as log:
                for tick, offset, live in timing(seconds):
                    time.sleep(max(0, offset-ms(t0)/1000))
                    # A manual stop must still reap both workers, drain final
                    # receipts and leave the duration gate closed.
                    require(not (out/"stop").exists(), "interrupted")
                    require(ms(t0)/1000 < offset+PERIOD, "probe_deadline_missed")
                    if live:
                        require(kimi.spec() == manifest["model"], "model_changed")
                    for arm in ("AB" if (tick + offset//LIVE_PERIOD) % 2 == 0 else "BA"):
                        record = check(workers[arm], arm, tick, t0, live)
                        print(json.dumps(record, separators=(",", ":")), file=log, flush=True)
                        if live or not record["ok"]:
                            print(arm, tick, record["ok"], record["rss_bytes"], flush=True)
                    os.fsync(log.fileno())
    except Exception as exc:
        failure = str(exc) if type(exc) is ValueError and str(exc) in {
            "authorization_or_quota", "model_changed", "probe_deadline_missed", "continuity", "interrupted"
        } else type(exc).__name__
    elapsed = ms(t0)
    trials = [json.loads(line) for line in raw.read_text().splitlines()] if raw.exists() else []
    ok = not failure and pairs(paths) == manifest["arms"] and sha(Path(__file__)) == manifest["runner"]
    for arm, metrics in arms.items():
        items = [trial for trial in trials if trial["arm"] == arm]
        calls = [turn for turn in items if turn["turn"]]
        metrics.update(samples=len(items), passed=sum(t["ok"] for t in items), live=len(calls),
                       live_passed=sum(t["ok"] for t in calls),
                       health_ms=distribution(t["health_ms"] for t in items),
                       rss_bytes=distribution(t["rss_bytes"] for t in items),
                       rss_change_bytes=items[-1]["rss_bytes"]-items[0]["rss_bytes"] if items else None)
        ok &= (metrics.get("exit") == 0 and not metrics.get("shutdown_timeout") and
               metrics["samples"] == metrics["passed"] == len(list(timing(seconds))) and
               metrics.get("attempts") == sum(len(t["turn"]["requests"]) for t in calls))
    bound = price_envelope(*[a["tokens"] for a in arms.values()]) if all("tokens" in a for a in arms.values()) else None
    report = dict(inputs=sha(out/"manifest.json"), samples=sha(raw) if raw.exists() else None, failure=failure,
                  arms=arms, completed=ok, elapsed_ms=elapsed, finished=utc(), price_envelope=bound,
                  duration_passed=ok and seconds >= DURATION and elapsed >= DURATION*1000, release_eligible=False)
    dump(out/"report.json", report)
    print("Endurance windows", len(trials), ok, failure, report["duration_passed"])
    return ok


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--profile", type=Path, required=True)
    parser.add_argument("--live", action="store_true", required=True)
    parser.add_argument("--seconds", type=int, default=DURATION)
    args = parser.parse_args()
    if not PERIOD <= args.seconds <= DURATION or os.name != "posix":
        parser.error("Choose a POSIX run between 60 seconds and 72 hours")
    raise SystemExit(int(not run(args.profile, args.seconds)))
