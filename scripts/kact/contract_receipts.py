"""Check complete offline replay matrix receipts. Does not regrade trial contents."""
import argparse
import gzip
import hashlib
import json
from pathlib import Path
import re

from qualification import require, unique, SCRIPTS
from replay_matrix import GROUPS, closure
from toolchain import sha

SWAPS = ("AA", "AB", "BA", "BB")
PAIRS = {"A.json", "B.json"}
PAIR_EVENTS = {f"{a}-{b}.json" for a,b in SWAPS}
STREAM = {"manifest.json", "report.json", "trials.jsonl"}
FILES = {
    "entrypoints": {"report.json", "trials.json"},
    "wire_contracts": STREAM, "session_transitions": STREAM, "agent_contracts": STREAM,
    "command_contracts": {"report.json"},
    "config_contracts": {"manifest.json", "summary.json", "trials.jsonl"},
    "provider_contracts": PAIRS | {"summary.json"},
    "session_contracts": PAIRS, "history_contracts": PAIRS,
    "goal_contracts": PAIR_EVENTS, "goal_events": PAIR_EVENTS, "review_contracts": PAIR_EVENTS,
    "worktree_contracts": {f"{pair}-{mode}.json" for pair in SWAPS for mode in ("truncate", "wal")},
    "tool_contracts": {"report.json", "trials.jsonl"},
    "memory_contracts": {f"{pair}.json" for pair in SWAPS} | {"ranking-A.json","ranking-B.json","report.json"},
    "plugin_contracts": set(),
}


def ledger_digest(file):
    compressed = file.with_suffix(".jsonl.gz")
    require(not file.is_symlink() and not compressed.is_symlink()
            and file.is_file() != compressed.is_file(), "expected_one_ledger")
    if file.is_file():
        require(file.stat().st_size > 0, "empty_ledger")
        return sha(file)
    digest = hashlib.sha256()
    with gzip.open(compressed, "rb") as stream:
        for block in iter(lambda: stream.read(65536), b""):
            digest.update(block)
        require(stream.tell() > 0, "empty_ledger")
    return digest.hexdigest()


def audit(folder):
    def read(name):
        return json.loads((folder/name).read_bytes(), object_pairs_hook=unique)

    manifest = read("manifest.json")
    report = read("report.json")
    group = manifest["group"]
    require(manifest["schema"] == "aster.k.replay-matrix.v1" and group in GROUPS, "matrix_schema")
    suites = GROUPS[group]
    require(all(x["live"] is False and x["release_eligible"] is False for x in (manifest, report)),
            "offline_only")
    require(report["manifest"] == sha(folder/"manifest.json") and manifest["scripts"] == closure(suites),
            "manifest_or_scripts_changed")
    arms = manifest["arms"]
    require(set(arms) == {"A","B"} and arms["A"] != arms["B"] and
            all(re.fullmatch("[a-f0-9]{64}", x) for x in [*arms.values(), manifest["profile"]]), "pins")
    require(set(report["results"]) == set(suites) and report["passed"] is True, "incomplete_matrix")
    count = 0
    for name in suites:
        r = report["results"][name]
        log = folder/(name+".log")
        require(type(r["exit"]) is int and r["exit"] == 0 and r["passed"] is True and
                not log.is_symlink() and sha(log) == r["log"], "suite_failed_or_log_changed")
        expected = {name+"/"+file for file in FILES[name]}
        require(not (folder/name).is_symlink() and
                {f.relative_to(folder).as_posix().removesuffix(".gz") if f.name.endswith(".jsonl.gz")
                 else f.relative_to(folder).as_posix() for f in (folder/name).glob("*.json*")} == expected,
                "unexpected_evidence_files")
        if name == "plugin_contracts":
            text = log.read_text()
            declared = re.findall(r"^    def (test_\w+)\(", (SCRIPTS/(name+".py")).read_text(), re.M)
            require(declared and "skipped=" not in text and f"Ran {len(declared)} tests in " in text
                    and all(test+" (" in text for test in declared) and text.rstrip().endswith("OK"),
                    "plugin_checks_incomplete")
            expected.add(log.name)
        require(set(r["evidence"]) == expected, "missing_receipt")
        for path in expected:
            file = folder/path
            if path.endswith(".jsonl"):
                digest = ledger_digest(file)
            else:
                require(not file.is_symlink() and file.stat().st_size > 0, "empty_receipt")
                digest = sha(file)
            require(digest == r["evidence"][path], "changed_receipt")
        count += len(expected)
    return dict(group=group, suites=len(suites), receipts=count, arms=arms, release_eligible=False)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("folder", type=Path)
    print(json.dumps(audit(parser.parse_args().folder)))
