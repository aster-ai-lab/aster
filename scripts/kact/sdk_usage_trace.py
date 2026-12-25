"""Observe cache counters in provider packets without retaining content or changing SDK grades."""
from collections import Counter
from contextlib import contextmanager
import argparse
import json
from pathlib import Path
import sys
from unittest.mock import patch

import kimi
import sdk_live
import sdk_report
from candidate import dump
from live_cli import require
from qualification import unique
from toolchain import sha

DETAILS = ("prompt_tokens_details", "input_tokens_details")
TOP = ("prompt_tokens", "input_tokens", "completion_tokens", "output_tokens", "cached_tokens",
       "cache_read_input_tokens", "prompt_cache_hit_tokens", "prompt_cache_miss_tokens")
HITS = ("prompt_tokens_details.cached_tokens", "input_tokens_details.cached_tokens",
        "cached_tokens", "cache_read_input_tokens", "prompt_cache_hit_tokens")
FIELDS = set(TOP) | set(DETAILS) | set(HITS) | {"other_cache_fields"}


def measure(n):
    if n is None:
        return "null"
    return n if type(n) is int and 0<=n<=10**10 else "invalid"


def shape(usage):
    # Neither arbitrary field names nor provider strings enter the diagnostic.
    frame = {k:measure(usage[k]) for k in TOP if k in usage}
    others = sum("cache" in k.lower() and k not in TOP for k in usage)
    for name in DETAILS:
        if name not in usage:
            continue
        details = usage[name]
        if not isinstance(details,dict):
            frame[name] = "null" if details is None else "invalid"
            continue
        frame[name] = "object"
        if "cached_tokens" in details:
            frame[name+".cached_tokens"] = measure(details["cached_tokens"])
        others += sum("cache" in k.lower() and k!="cached_tokens" for k in details)
    frame["other_cache_fields"] = others
    return frame


@contextmanager
def trace():
    original = kimi.observe

    def record(packet, row):
        if isinstance(packet,dict) and isinstance(packet.get("usage"),dict):
            row.setdefault("usage_frames",[]).append(shape(packet["usage"]))
        return original(packet,row)

    with patch.object(kimi,"observe",record):
        yield


def classify(call, frames):
    if not frames:
        return "no_usage_packet"
    for frame in frames:
        require(isinstance(frame,dict) and set(frame)<=FIELDS and "other_cache_fields" in frame,"usage_keys")
        for key,value in frame.items():
            if key in DETAILS:
                require(value in ("object","null","invalid"),"detail_shape")
            else:
                require((type(value) is int and 0<=value<=10**10) or
                        (key!="other_cache_fields" and value in ("null","invalid")),"usage_value")
    for name,local in (("prompt_tokens","input_tokens"),("completion_tokens","output_tokens")):
        observed = [f[name] for f in frames if type(f.get(name)) is int]
        require((observed[-1] if observed else None)==call.get(local),"meter_total_disagrees")
    hits = {f[k] for f in frames for k in HITS if type(f.get(k)) is int}
    if len(hits)>1 or any(v>call.get("input_tokens",-1) for v in hits):
        return "conflicting_hit"
    if "cached_tokens" in call:
        require(hits=={call["cached_tokens"]},"meter_hit_disagrees")
        return "reported_zero" if call["cached_tokens"]==0 else "reported_positive"
    if hits:
        return "unparsed_hit"
    if any(f["other_cache_fields"] or "prompt_cache_miss_tokens" in f for f in frames):
        return "other_cache_field"
    if any(any(k in f for k in HITS) or any(f.get(k) in ("invalid","null") for k in DETAILS) for f in frames):
        return "null_or_invalid"
    return "no_cache_counter"


def summarize(rows, entries):
    counts = {arm:Counter() for arm in "AB"}
    exceptions = []
    calls = [(row,i,c) for row in rows for i,c in enumerate(row["requests"])]
    require(len(entries)==len(calls),"usage_request_count")
    for (row,i,c),entry in zip(calls,entries,strict=True):
        expected = dict(arm=row["arm"],case=row["case"],repeat=row["repeat"],index=i,
                        request=c.get("request_sha256"),response=c.get("response_sha256"))
        require(isinstance(entry.get("frames"),list) and entry==dict(expected,frames=entry["frames"]),"usage_binding")
        status = classify(c,entry["frames"])
        counts[row["arm"]][status] += 1
        if not status.startswith("reported_"):
            exceptions.append(dict(**expected,status=status,delivered=c.get("sent_usage") is True,
                                   input=c.get("input_tokens"),output=c.get("output_tokens")))
    return dict(arms=counts,exceptions=exceptions)


def audit(dest):
    sdk_report.audit(dest)
    entries = sdk_report.rows(dest/"usage.jsonl")
    data = summarize(sdk_report.rows(dest/"trials.jsonl"),entries)
    return dict(schema="aster.k.sdk-usage-trace.v1",release_eligible=False,model=kimi.SELECTED,
                trace=sha(Path(__file__)),meter=sha(Path(kimi.__file__)),driver=sha(Path(sdk_live.__file__)),
                metrics=sha(dest/"metrics.json"),usage=sha(dest/"usage.jsonl"),**data)


def export(root,dest):
    manifest = json.loads((root/"manifest.json").read_bytes(),object_pairs_hook=unique)
    for p in (Path(kimi.__file__),Path(sdk_live.__file__)):
        require(manifest["runners"][p.name]==sha(p),"changed_sdk_runner")
    require((root/"trace.sha256").read_text().strip()==sha(Path(__file__)),"changed_trace")
    sdk_report.export(root,dest)
    data = sdk_report.rows(root/"trials.jsonl")
    entries = [dict(arm=row["arm"],case=row["case"],repeat=row["repeat"],index=i,
                    request=c.get("request_sha256"),response=c.get("response_sha256"),
                    frames=c.get("usage_frames",[])) for row in data for i,c in enumerate(row["requests"])]
    summarize(sdk_report.rows(dest/"trials.jsonl"),entries)
    with (dest/"usage.jsonl").open("x") as f:
        for item in entries:
            print(json.dumps(item,sort_keys=True,separators=(",",":")),file=f)
    dump(dest/"usage.json",audit(dest))


if __name__=="__main__":
    if "--live" in sys.argv:
        dest = Path(sys.argv[sys.argv.index("--out")+1])
        require(not dest.exists(),"existing_run")
        digest = sha(Path(__file__))
        with trace():
            try:
                sdk_live.main()
            finally:
                if (dest/"report.json").is_file():
                    require(sha(Path(__file__))==digest,"trace_modified")
                    with (dest/"trace.sha256").open("x") as f:
                        print(digest,file=f)
    else:
        parser = argparse.ArgumentParser()
        parser.add_argument("--run",type=Path)
        parser.add_argument("dest",type=Path)
        args = parser.parse_args()
        if args.run:
            export(args.run,args.dest)
        result = audit(args.dest)
        require(result==json.loads((args.dest/"usage.json").read_bytes(),object_pairs_hook=unique),"trace_summary")
        print(result["arms"])
