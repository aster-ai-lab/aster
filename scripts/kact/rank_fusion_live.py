"""Deliver the actual search library's ranked rows to Kimi via the corresponding ACP read tool."""
import argparse
import json
import math
from pathlib import Path
import secrets
import subprocess
import tempfile
import time

import kimi
import live_features as live
from candidate import dump
from live_cli import require
from recall_live import summarize
from toolchain import sha


PROMPT = ("Call read exactly once on data/ranked.json. The file contains an array of ranked results. "
          "Return only the title of the first item, preserving case. No other tools.")
CASES = [(0, 1), (60, 1), (60, 0), (0.5, 0.2)]


def packet(index, titles):
    constant, native = CASES[index]
    rows = [dict(title=t, content="fixture", url=f"https://r{i}.example.org/", relevance_score=value)
            for i, (t, value) in enumerate(zip(titles, [0.1, 0.9, 0.5], strict=True))]
    return dict(sources=[dict(name="Wikipedia",engine="wiki",rows=rows)],limit=3,
                constant=constant,native=native)


def expected(index):
    constant, native = CASES[index]
    scores = [(constant+1)/(constant+i+1)*(1+native*offset) for i,offset in enumerate([-.5,.5,0])]
    return sorted(range(3),key=lambda i:-scores[i]),scores


def ranked(driver,index,titles):
    data = json.dumps(packet(index,titles)).encode()+b"\n"
    items = json.loads(subprocess.check_output([driver],input=data,timeout=30))["items"]
    order,scores = expected(index)
    require([r["title"] for r in items] == [titles[i] for i in order],"rank_order")
    require(all(math.isclose(r["score"],scores[i],abs_tol=1e-6)
                for r,i in zip(items,order,strict=True)),"rank_scores")
    return items


def confirmed(row):
    calls = row["requests"]
    stream = [c for c in calls if c["stream"]]
    order,scores = expected(row["repeat"])
    return (row.get("read") is True and row.get("answer") == row["titles"][order[0]]
            and row["order"] == order and len(row["scores"]) == 3
            and all(math.isclose(s,scores[i],abs_tol=1e-6) for s,i in zip(row["scores"],order))
            and [c.get("finish") for c in stream] == ["tool_calls","stop"]
            and stream[0].get("has_prompt") and stream[0].get("witness_visible") is False
            and stream[1].get("witness_in_tool") is True and stream[-1].get("visible_sha256")==row["answer"]
            and all(c.get("model")==c.get("returned_model")==kimi.MODEL and c.get("status")==200
                    and not c.get("error") and not c.get("model_changed") and c.get("sent_usage")
                    and c.get("sent_finish") for c in calls))


def exercise(binary,index,titles,items,row):
    with tempfile.TemporaryDirectory(prefix="rank-live-") as tmp, kimi.Meter(request_limit=6) as meter:
        root = Path(tmp).resolve()
        work,env = kimi.isolated(root)
        env["ASTER_CONFIG"] = str(meter.overlay(root))
        (work/"data").mkdir(exist_ok=True)
        (work/"data/ranked.json").write_text(json.dumps(items))
        meter.start(dict(prompt=PROMPT,tool_witness=items[0]["title"]))
        try:
            local = dict(arm=row["arm"],processes=[])
            with live.launch(binary,env,work,[],"read",local) as wire:
                answer = wire.prompt(PROMPT,"rank")
                row["answer"] = kimi.digest(answer.encode())
                row["read"] = (wire.row["read_ok"] and not wire.grants and not wire.row["denied"]
                               and [(t["name"],t["status"]) for t in wire.row["tools"]]==[("read","completed")])
        finally:
            row["requests"] = meter.stop()


def audit(folder):
    r = json.loads((folder/"report.json").read_bytes())
    path = folder/"trials.jsonl"
    require(sha(path)==r["trials"] and r["pins"]["runner"]==sha(Path(__file__))
            and r["model"]["identifier"]==kimi.SELECTED and r["cases"]==[list(x) for x in CASES],
            "rank_inputs")
    rows = list(map(json.loads,path.read_bytes().splitlines()))
    require([(x["arm"],x["repeat"]) for x in rows]==[(a,i) for i in range(4) for a in ("AB","BA")[i%2]],
            "rank_allocation")
    for a,b in zip(rows[::2],rows[1::2],strict=True):
        require(a["titles"]==b["titles"] and len(set(a["titles"]))==3,"rank_pair")
    for row in rows:
        require(row["ok"] is bool(confirmed(row) and "failure" not in row),"rank_grade")
    summary = summarize(rows)
    require(all(r[k]==v for k,v in summary.items()),"rank_summary")
    print(summary)


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--audit",type=Path)
    ap.add_argument("--live",action="store_true")
    for name in ("baseline","candidate","drivers","out"):
        ap.add_argument("--"+name,type=Path)
    args = ap.parse_args()
    if args.audit:
        return audit(args.audit)
    require(args.live,"live_opt_in")
    inputs = dict(A=args.baseline.resolve(strict=True),B=args.candidate.resolve(strict=True),
                  runner=Path(__file__),meter=Path(kimi.__file__),client=Path(live.__file__),
                  driver_A=args.drivers/"A",driver_B=args.drivers/"B",
                  manifest=args.drivers/"calibrated/manifest.json")
    pins = {k:sha(v) for k,v in inputs.items()}
    m = json.loads(inputs["manifest"].read_bytes())
    require(pins["A"]!=pins["B"] and all(m["arms"][a]==pins["driver_"+a] for a in "AB"),"driver_pins")
    args.out.mkdir(parents=True)
    model = kimi.spec()
    ledger = args.out/"trials.jsonl"
    rows = []
    with ledger.open("x") as sink:
        for i in range(len(CASES)):
            titles = [secrets.token_hex(6) for _ in range(3)]
            for arm in ("AB","BA")[i%2]:
                require(kimi.spec()==model,"model_changed")
                items = ranked(inputs["driver_"+arm],i,titles)
                row = dict(arm=arm,repeat=i,utc=live.utc(),titles=[kimi.digest(t.encode()) for t in titles],
                           order=[titles.index(x["title"]) for x in items],scores=[x["score"] for x in items],
                           requests=[],ok=False)
                start = time.monotonic()
                try:
                    exercise(inputs[arm],i,titles,items,row)
                    row["ok"] = bool(confirmed(row))
                except Exception as e:
                    row["failure"] = type(e).__name__
                row["elapsed_ms"] = round((time.monotonic()-start)*1000,3)
                rows.append(row)
                print(json.dumps(row),file=sink,flush=True)
                print(arm,i,row["order"],row["ok"],row.get("failure",""),flush=True)
                require(not any(c.get("status") in (401,402,403) for c in row["requests"]),"model_access")
    require(pins=={k:sha(v) for k,v in inputs.items()},"inputs_changed")
    dump(args.out/"report.json",dict(schema="aster.k.rank-fusion-live.v1",pins=pins,cases=CASES,model=model,
         release_eligible=False,trials=sha(ledger),**summarize(rows)))
    audit(args.out)
    require(all(r["ok"] for r in rows),"failed_rank_trial")


if __name__ == "__main__":
    main()
