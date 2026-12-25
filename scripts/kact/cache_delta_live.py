"""Replay real Kimi usage at different native event boundaries. Never synthesize a final count."""
import argparse
import json
from pathlib import Path
import tempfile
from unittest.mock import patch

import kimi
import paired_report as metrics
import paired_run
import paired_tasks
import provider_kimi as provider
import provider_wire as wire
from candidate import dump
from live_cli import require
from qualification import unique
from toolchain import sha

NATIVE = wire.native_events
MODES = ("start", "late", "cache_late")
TASKS = ("python-02","read_file-01")
ORDER = [(mode,task,arm) for i,mode in enumerate(MODES) for j,task in enumerate(TASKS)
         for arm in ("AB" if (i+j)%2==0 else "BA")]
COUNTERS = ("inputTokens","outputTokens","cachedReadTokens","cacheCreationTokens","totalTokens","modelCalls")


def events(mode, protocol, text, calls, usage):
    require(protocol=="anthropic" and mode in MODES,"protocol")
    deferred = {}
    for event in NATIVE(protocol,text,calls,usage):
        if event["type"]=="message_start":
            first = event["message"]["usage"]
            if mode=="late":
                deferred["input_tokens"] = first["input_tokens"]
                first["input_tokens"] = 0
            if mode!="start" and "cache_read_input_tokens" in first:
                deferred["cache_read_input_tokens"] = first.pop("cache_read_input_tokens")
        if event["type"]=="message_delta":
            event["usage"].update(deferred)
        yield event


def trial(binary, arm, mode, task, order):
    gateway = provider.Gateway("anthropic",kimi.Meter(request_limit=8))
    with tempfile.TemporaryDirectory(prefix="usage-") as tmp, patch.object(
            wire,"native_events",lambda *args: events(mode,*args)):
        row = paired_run.run(arm,binary,task,1,order,mode+"-"+task["id"],gateway,Path(tmp).resolve(),120)
    usage = row.get("usage") or {}
    return dict(arm=arm,mode=mode,task=task["id"],utc=row["utc"],binary=sha(binary),
                answer=kimi.digest(row.get("answer","").encode()),completed=row["completed"],
                correct=row["correct"],read=row.get("read_ok"),exit=row.get("exit"),
                selected=row.get("selected_model")==kimi.SELECTED,errors=gateway.errors,
                requests=row["requests"],frames=gateway.traces,usage={k:usage.get(k) for k in COUNTERS})


def assess(row):
    calls,frames = row["requests"],row["frames"]
    expected = len(calls)==len(frames)>0 and not row["errors"] and row["selected"] and all(
        c.get("status")==200 and c.get("model")==kimi.MODEL==c.get("returned_model")
        and not c.get("model_changed") and c.get("stream") and c.get("sent_finish") and c.get("sent_usage")
        and not c.get("error") and f.get("protocol")=="anthropic"
        and f.get("native_reply_sha256") and f.get("native_sha256")
        and f.get("model_reply_sha256")==c.get("response_sha256") and c.get("response_sha256")
        and f.get("upstream_sha256")==c.get("request_sha256") and c.get("request_sha256")
        for c,f in zip(calls,frames,strict=True))
    if row["task"]=="read_file-01":
        expected = expected and row["read"] and any(f["calls"] for f in frames) and any(f["results"] for f in frames)
    delivered = bool(expected and row["exit"]==0 and row["completed"] and row["correct"])
    ledger = metrics.token_ledger(calls)
    complete = ledger["complete_totals"] and not ledger["missing_split"]
    amounts = ledger["measured"]
    total_input = amounts["uncached_input"]+amounts["cached_input"]
    output = amounts["output"]
    counts = dict(inputTokens=total_input,outputTokens=output,totalTokens=total_input+output,
                  cachedReadTokens=amounts["cached_input"],cacheCreationTokens=0,modelCalls=len(calls))
    mismatches = [k for k in COUNTERS if type(row["usage"].get(k)) is not int or row["usage"][k]!=counts[k]]
    return dict(delivered=delivered,complete=complete,disagreements=mismatches if complete else None,
                passed=bool(delivered and complete and not mismatches))


def audit(out):
    rows = json.loads((out/"trials.json").read_bytes(),object_pairs_hook=unique)
    require([(r["mode"],r["task"],r["arm"]) for r in rows]==ORDER,"schedule")
    arms = [{r["binary"] for r in rows if r["arm"]==a} for a in "AB"]
    require(all(len(v)==1 for v in arms) and arms[0]!=arms[1],"arms")
    calls = {a:[c for r in rows if r["arm"]==a for c in r["requests"]] for a in "AB"}
    return dict(schema="aster.k.cache-delta.v1",model=kimi.SELECTED,protocol="anthropic",
                vendor_verified=False,transcoded=True,release_eligible=False,trials=sha(out/"trials.json"),
                sources={p.name:sha(p) for p in map(Path,[__file__,kimi.__file__,provider.__file__,wire.__file__,
                    paired_run.__file__,paired_tasks.__file__,metrics.__file__])},
                checks=[assess(r) for r in rows],usage={a:metrics.token_ledger(c) for a,c in calls.items()},
                cost=metrics.cost_bound(*(metrics.units(calls[a]) for a in "AB")))


if __name__=="__main__":
    p = argparse.ArgumentParser()
    p.add_argument("--live",nargs=2,type=Path)
    p.add_argument("out",type=Path)
    args = p.parse_args()
    if args.live:
        args.out.mkdir(mode=0o700,parents=True)
        tasks = {t["id"]:t for t in paired_tasks.tasks() if t["id"] in TASKS}
        rows = []
        for i,(mode,task,arm) in enumerate(ORDER):
            row = trial(args.live[arm=="B"].resolve(strict=True),arm,mode,tasks[task],i%2+1)
            rows.append(row)
            print(mode,task,arm,assess(row),flush=True)
            require(not any(c.get("status") in (401,402,403) for c in row["requests"]),"auth")
        dump(args.out/"trials.json",rows)
        dump(args.out/"report.json",audit(args.out))
    r = audit(args.out)
    require(r==json.loads((args.out/"report.json").read_bytes(),object_pairs_hook=unique),"changed_report")
    print([v["passed"] for v in r["checks"]],r["cost"]["upper_B_over_A"])
    if args.live and not all(v["passed"] for v in r["checks"]):
        raise SystemExit(1)
