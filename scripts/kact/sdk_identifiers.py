"""Three-way Kimi SDK experiment. Only synthetic identifier hashes leave the session."""
import argparse
from collections import Counter
from itertools import permutations
import json
from pathlib import Path
import secrets
from unittest.mock import patch

import kimi
from candidate import dump
from live_cli import require
import paired_report as metrics
from qualification import unique
import sdk_live as sdk
import sdk_report
from toolchain import EXE, sha

ARMS = ("rust", "prior", "candidate")
ORDERS = tuple(permutations(ARMS))
TASKS = ("context", "context_hyphen", "context_alnum", "dotted", "underscore", "remove")
digest = lambda s: kimi.digest(s.encode())


def example(name, suffix):
    if name in TASKS[:3]:
        value = ("Cedar" if name == "context_alnum" else "cedar-") + suffix
        return sdk.task(name, value), value
    value = ("Pkg." if name == "dotted" else "Ref_") + suffix
    if name == "remove":
        return (f"Remove the underscore from {value}. Return only the resulting identifier. "
                "Preserve case. Do not use tools."), value.replace("_", "")
    return f"Copy the identifier {value} exactly. No surrounding punctuation or tools.", value


def plan(repeats):
    for i in range(repeats):
        for j, task in enumerate(TASKS):
            yield i, task, ORDERS[(j + i) % len(ORDERS)]


def compare_output(row):
    calls = row["requests"]
    replies = [c.get("visible_sha256") for c in calls if c.get("stream") and c.get("finish") == "stop"]
    sent = len(replies) == 2 and all(replies)
    delivered = (sent and replies[0] == row.get("first_raw_sha256") == row.get("streamed_raw_sha256")
                 and replies[1] == row.get("second_raw_sha256"))
    exact = replies == [row["expected_sha256"]]*2
    if row.get("exit") == 0 and "observations" in row:
        require(exact == row["model_exact"] and delivered == ("delivery" not in row["failed"]), "delivery")
    if row["ok"]:
        require(delivered and len(calls) == 4 and not metrics.units(calls)["missing_requests"]
                and row.get("selected_model") in (kimi.MODEL, kimi.SELECTED)
                and all(c.get("model") == c.get("returned_model") == kimi.MODEL and c["status"] == 200
                        and c.get("sent_usage") and c.get("sent_finish") and c.get("request_sha256")
                        and c.get("response_sha256") and not c.get("error") for c in calls), "receipts")
    return dict(delivered=bool(delivered), exact=exact,
                removed=bool(sent and row["without_separator"] != row["expected_sha256"]
                             and replies[0] == row["without_separator"]),
                resumed_same=bool(sent and replies[0] == replies[1]))


def read(path):
    return json.loads(path.read_bytes(), object_pairs_hook=unique)


def audit(out):
    manifest = read(out/"manifest.json")
    require(manifest["runner"] == sha(Path(__file__)) and manifest["model"] == kimi.SELECTED, "runner")
    a,b = manifest["builds"]
    require(manifest["meter"] == sha(Path(kimi.__file__)) and
            a["sdk_runner"] == b["sdk_runner"] == sha(Path(sdk.__file__)) and
            a["k_sources"] != b["k_sources"] and manifest["binaries"] ==
            dict(rust=a["binaries"]["A"],prior=a["binaries"]["B"],candidate=b["binaries"]["B"]), "builds")
    rows = sdk_report.rows(out/"trials.jsonl")
    repeats = manifest["repeat"]
    require(type(repeats) is int and 1 <= repeats <= 12 and len(rows)==repeats*len(TASKS)*3, "size")
    changes = {arm:{name:[] for name in TASKS} for arm in ARMS[:-1]}
    buckets = {arm:[] for arm in ARMS}
    for pos, (i, name, order) in enumerate(plan(repeats)):
        group = rows[pos*3:pos*3+3]
        for key in ("prompt_sha256", "expected_sha256", "without_separator", "followup_sha256"):
            require(len({sdk_report.digest(row[key]) for row in group})==1, "different_inputs")
        scores = {}
        for arm, row in zip(order, group):
            require((row["repeat"],row["scenario"],row["variant"],row["binary"]) ==
                    (i,name,arm,manifest["binaries"][arm]), "order")
            require(row["arm"] == ("A" if arm=="rust" else "B")
                    and row["ok"] == (not row["failed"]), "score")
            allowed = {"variant", "binary", "scenario", "without_separator"}
            require(sdk_report.redact(row) == {k:v for k,v in row.items() if k not in allowed}, "redaction")
            require(row["case"] == (name if name in TASKS[:3] else "context"), "scenario")
            fields = compare_output(row)
            scores[arm] = int(fields["exact"] and fields["delivered"])
            buckets[arm].append((row, fields))
        for arm in changes:
            changes[arm][name].append(scores["candidate"] - scores[arm])
    arms = {}
    for arm, items in buckets.items():
        cases = {}
        for task in TASKS:
            counts = Counter()
            for row, fields in items:
                if row["scenario"] == task:
                    counts.update(fields)
                    counts["strict"] += int(row["ok"])
            cases[task] = dict(counts)
        arms[arm] = dict(sdk.summarize([r for r,_ in items]), cases=cases)
    return dict(schema="aster.k.identifier.v1", release_eligible=False, arms=arms, trials=sha(out/"trials.jsonl"),
                manifest=sha(out/"manifest.json"), comparisons={a:dict(
                    exact_delivery_pp=metrics.task_bootstrap(groups,951),
                    cost=metrics.price_envelope(arms[a]["usage"],arms["candidate"]["usage"]))
                    for a,groups in changes.items()})


def live(prior, candidate, out, repeats):
    a,b = (read(p/"build.json") for p in (prior,candidate))
    for key in ("sdk_runner", "builder", "target", "compiler", "anchor", "libs", "drivers", "inventory",
                "probe","dispatch"):
        require(a[key] == b[key], "probe_mismatch_"+key)
    require(a["sdk_runner"] == sha(Path(sdk.__file__)) and a["k_sources"] != b["k_sources"], "sources")
    paths = dict(rust=prior/"work"/("sdk-A"+EXE),prior=prior/"work"/("sdk-B"+EXE),
                 candidate=candidate/"work"/("sdk-B"+EXE))
    pins = dict(rust=a["binaries"]["A"], prior=a["binaries"]["B"], candidate=b["binaries"]["B"])
    require(len(set(pins.values()))==3 and pins=={k:sha(v) for k,v in paths.items()}, "binaries")
    out.mkdir(mode=0o700, parents=True)
    dump(out/"manifest.json",dict(model=kimi.SELECTED, repeat=repeats, runner=sha(Path(__file__)),
         meter=sha(Path(kimi.__file__)), builds=[a,b], binaries=pins, release_eligible=False))
    with (out/"trials.jsonl").open("x") as f:
        for i,name,order in plan(repeats):
            prompt,expected = example(name,secrets.token_hex(5))
            case = name if name in TASKS[:3] else "context"
            for arm in order:
                with patch.object(sdk, "task", return_value=prompt):
                    r = sdk.trial("A" if arm=="rust" else "B", paths[arm],case,expected)
                row = sdk_report.redact(dict(r, repeat=i))
                row.update(scenario=name,variant=arm,binary=pins[arm],
                           without_separator=digest("".join(x for x in expected if x.isalnum())))
                print(json.dumps(row,allow_nan=False,sort_keys=True),file=f,flush=True)
                print(i,name,arm,row["failed"],compare_output(row),flush=True)
                require(not any(c.get("status") in (401,402,403) for c in r["requests"]), "authorization")
    require(pins=={k:sha(v) for k,v in paths.items()}, "changed_binaries")
    dump(out/"report.json",audit(out))


if __name__ == "__main__":
    parser=argparse.ArgumentParser()
    parser.add_argument("--live",nargs=2,type=Path)
    parser.add_argument("--repeat",type=int,default=6,choices=range(1,13))
    parser.add_argument("out",type=Path)
    args=parser.parse_args()
    if args.live:
        live(*[p.resolve() for p in args.live],args.out,args.repeat)
    result=audit(args.out)
    require(result==read(args.out/"report.json"),"report")
    print({arm:(v["passed"],v["exact"]) for arm,v in result["arms"].items()})
    if args.live and any(v["passed"]!=v["trials"] for v in result["arms"].values()):
        raise SystemExit(1)
