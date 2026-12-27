"""Reconcile observed client results, preserving all failures and inventory gaps."""
import argparse
from collections import Counter
import csv
import json
from pathlib import Path
import re

from candidate import dump
from contracts import suite_sources
from live_cli import identity
from quality import original_cases, require
from quality_history import GOAL, audit as audit_history
from toolchain import EXE, ROOT, sha


def check_desktop_transitions(root, pair):
    client = identity(pair/("aster"+EXE))
    hosts = {app:sha(ROOT/"apps"/app/"target/debug"/("aster-client"+EXE)) for app in ("desktop","work")}
    expected = {
        "recovery": [dict(app=app, host=host, restarted=restart, prompts=1, observations=1, resumes=1,
                          draft_preserved=True) for restart in (False, True) for app, host in hosts.items()],
        "model-switch": [dict(app=app, host=host, events=["held","guarded","released","confirmed","resume"])
                         for app, host in hosts.items()],
    }
    for scenario, results in expected.items():
        actual = json.loads((root/(scenario+".json")).read_bytes())
        require(actual == dict(pair=client, results=results, release_eligible=False),
                "missing, incomplete or stale desktop transition: " + scenario)


def add(results, key, status, path):
    require(key not in results, "duplicate case " + key)
    require(path.is_file() and path.stat().st_size and not path.is_symlink(), "missing evidence " + key)
    results[key] = (status, sha(path))


def read_contracts(directory, client, results):
    report = json.loads((directory/"report.json").read_bytes())
    arm = report["arms"]["B"]
    require(arm["client"]["matched"] is True and arm["client"]["sha256"] == client["client_sha256"]
            and arm["sha256"] == client["acp_sha256"], "wrong contract pair")
    for name, record in arm["suites"].items():
        log = directory/"B"/(name+".log")
        require(name.isidentifier() and report["sources"][name] == suite_sources(name), "contract drift")
        require(sha(log) == record["log_sha256"] and record["accounted"] is True, "changed log")
        body = log.read_text(encoding="utf-8")
        observed = re.findall(r"^test (\S+) \.\.\. (ok|FAILED|ignored)", body, re.M)
        require(len(observed) == len(record["cases"]) and dict(observed) == record["cases"],
                "invalid contract receipt")
        counts = Counter(status for _, status in observed)
        summary = re.search(r"^test result: (?:ok|FAILED)\. (\d+) passed; (\d+) failed; (\d+) ignored;", body, re.M)
        require(summary and tuple(map(int, summary.groups())) ==
                (counts["ok"], counts["FAILED"], counts["ignored"]) and
                record["returncode"] == (101 if counts["FAILED"] else 0), "invalid test exit or counts")
        for case, status in observed:
            add(results, name+"/"+case, status, log)


def read_services(root, results, *, partial=False):
    for group in ("models", "office", "interaction"):
        table = root/(group+".tsv")
        if partial and not table.exists():
            continue
        for line in table.read_text(encoding="utf-8").splitlines():
            app, case, rc, seconds = line.split()
            require(app in ("desktop", "work") and re.fullmatch("[a-z0-9_-]+", case)
                    and 0 <= float(seconds) < float("inf"), "bad service record")
            add(results, "/".join((app,group,case)), "ok" if int(rc) == 0 else "FAILED",
                root/group/(app+"-"+case+".log"))


def read_goal(goal, results):
    text = goal.read_text(encoding="utf-8")
    tests = re.findall(r"^test (\S+) \.\.\. (\w+)$", text, re.M)
    require(tests in ([(GOAL, "ok")], [(GOAL, "FAILED")]), "missing isolated goal")
    verdict = tests[0][1]
    counts = "ok. 1 passed; 0 failed" if verdict == "ok" else "FAILED. 0 passed; 1 failed"
    summary = re.findall(r"^test result: (.*)$", text, re.M)
    require(len(summary) == 1 and summary[0].startswith(counts+"; 0 ignored; 0 measured;"),
            "isolated goal count mismatch")
    key = "shipped_tui_e2e/"+GOAL
    require(results.pop(key)[0] == "ignored", "duplicate isolated goal")
    add(results, key, verdict, goal)


def read_clients(root, pair):
    results = {}
    client = identity(pair/("aster"+EXE))
    for group in ("main", "extra", "extended"):
        read_contracts(root/group, client, results)
    read_goal(root/"goal.log", results)
    read_services(root, results)
    native = root.parent/"native"
    for line in (native/"native.tsv").read_text(encoding="utf-8").splitlines():
        app, rc = line.split()
        path = native/("native-"+app+".log")
        text = path.read_text(encoding="utf-8")
        for name in ("idle", "waiting", "running"):
            ok = int(rc) == 0 and name+" passed" in text
            add(results, app+"/native/"+name, "ok" if ok else "FAILED", path)
    return results


def reconcile(rows, results):
    expected = {r["id"] for r in rows}
    require(len(rows) == len(expected) and expected == results.keys(),
            "inventory mismatch " + str(sorted(expected ^ results.keys())))
    require({r["id"] for r in rows if r["original_skip"]} ==
            {k for k, (v, _) in results.items() if v == "ignored"}, "changed skip set")
    counts = Counter(v for v, _ in results.values())
    require(set(counts) <= {"FAILED","ok","ignored"}, "unknown verdict")
    return dict(counts)


def append_recheck(first, latest, repeated):
    require(repeated and repeated.keys() <= first.keys(), "unregistered recheck")
    for key, (status, _) in repeated.items():
        require((status == "ignored") == (first[key][0] == "ignored"), "recheck changed skip")
    latest.update(repeated)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--pair", type=Path, required=True)
    args = parser.parse_args()
    inventory = json.loads((args.out/"feature-inventory.json").read_bytes())
    rows = original_cases()
    require(inventory["historical"] == rows, "original inventory drift")
    results = read_clients(args.out/"full", args.pair)
    first_counts = reconcile(rows, results)
    latest = results.copy()
    attempts = {}
    for folder in sorted((args.out/"full/rechecks").glob("*")):
        repeated = {}
        read_contracts(folder, identity(args.pair/("aster"+EXE)), repeated)
        append_recheck(results, latest, repeated)
        attempts["contract/" + folder.name] = repeated
    for folder in sorted((args.out/"full/service-rechecks").glob("*")):
        repeated = {}
        read_services(folder, repeated, partial=True)
        append_recheck(results, latest, repeated)
        attempts["service/" + folder.name] = repeated
    counts = reconcile(rows, latest)
    with (args.out/"coverage.csv").open("w", encoding="utf-8", newline="") as handle:
        writer = csv.writer(handle, lineterminator="\n")
        columns = [field for name in attempts for field in (name, name+"_sha256")]
        require(len(columns) == len(set(columns)), "ambiguous recheck columns")
        writer.writerow(("id", "first", "first_sha256", *columns, "verdict", "log_sha256"))
        for row in rows:
            key = row["id"]
            extra = [v for trial in attempts.values() for v in trial.get(key, ("", ""))]
            writer.writerow((key, *results[key], *extra, *latest[key]))
    report = dict(historical=counts, first=first_counts, release_eligible=False,
         coverage_sha256=sha(args.out/"coverage.csv"), registered_tools=len(inventory["tools"]),
         sdk_operation_references=sum(map(len, inventory["sdk"].values())),
         sdk_operation_names=len({op for group in inventory["sdk"].values() for op in group}))
    print(counts)
    accepted = False
    try:
        audit_history(args.pair, args.out/"full")
        require(not first_counts.get("FAILED") and not counts.get("FAILED") and
                all(v != "FAILED" for trial in attempts.values() for v, _ in trial.values()),
                "client failures recorded, including rechecks")
        accepted = True
    finally:
        dump(args.out/"quality.json", dict(report, accepted=accepted))


if __name__ == "__main__":
    main()
