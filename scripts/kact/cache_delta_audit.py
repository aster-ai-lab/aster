"""Recompute ACP usage errors and verify Kimi tool chains for a cache-delta run."""
import argparse
from collections import Counter
import json
from pathlib import Path

import cache_delta_live as delta
import kimi
import live_report
import paired_tasks
from live_cli import require
from qualification import unique
from toolchain import sha


def verify_delivery(row, task):
    require(row["answer"] in {kimi.digest(s.encode()) for s in task["acceptable"]},"unexpected_answer")
    live_report.check_bindings(dict(requests=row["requests"],transformations=row["frames"],
                               transcoded=True,protocol="anthropic"),
                               page=False,native=True,reads=bool(task["files"]))


def audit(root):
    report = delta.audit(root)
    require(report==json.loads((root/"report.json").read_bytes(),object_pairs_hook=unique),"summary")
    tasks = {t["id"]:t for t in paired_tasks.tasks()}
    rows = json.loads((root/"trials.json").read_bytes(),object_pairs_hook=unique)
    arms = {}
    for arm in "AB":
        chosen = [(r,c) for r,c in zip(rows,report["checks"],strict=True) if r["arm"]==arm]
        observed = Counter()
        projected = Counter()
        mismatches = []
        for row,check in chosen:
            if check["delivered"]:
                verify_delivery(row,tasks[row["task"]])
            if not check["complete"]:
                continue
            for field,wire in (("inputTokens","input_tokens"),("outputTokens","output_tokens"),
                               ("cachedReadTokens","cached_tokens")):
                actual = sum(c[wire] for c in row["requests"])
                value = row["usage"].get(field)
                observed[field] += actual
                if type(value) is int:
                    projected[field] += value
                if value!=actual:
                    mismatches.append(dict(mode=row["mode"],task=row["task"],field=field,wire=actual,acp=value))
        arms[arm] = dict(trials=len(chosen),delivered=sum(c["delivered"] for _,c in chosen),
                         complete=sum(c["complete"] for _,c in chosen),passed=sum(c["passed"] for _,c in chosen),
                         wire_on_complete=observed,acp_on_complete=projected,mismatches=mismatches)
    return dict(schema="aster.k.cache-delta-audit.v1",source=sha(root/"report.json"),arms=arms,
                release_eligible=False,transcoded=True,model=kimi.SELECTED)


if __name__=="__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root",type=Path)
    result = audit(parser.parse_args().root)
    print(json.dumps(result,indent=2,allow_nan=False))
