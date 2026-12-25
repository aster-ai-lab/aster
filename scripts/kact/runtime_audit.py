"""Recalculate Kimi ACP smoke results on Linux and Wine from sanitized trial data."""
import argparse
import hashlib
import json
from pathlib import Path

from feature_report import require
from kimi import MODEL, SELECTED
from live_cli import answer_digests
from paired_report import provider_evidence, reconciled, token_ledger
from paired_tasks import fingerprint, tasks
from qualification import unique
from toolchain import sha


def audit(directory):
    def read(name):
        return json.loads((directory / name).read_bytes(), object_pairs_hook=unique)

    build = read("build.json")
    manifest = read("manifest.json")
    report = read("report.json")
    require(report["manifest"] == sha(directory / "manifest.json") and
            report["trials"] == sha(directory / "trials.jsonl"), "Changed runtime receipt")
    target = manifest["target"]
    wine = target == "win32-x64"
    require(wine or target in {"linux-arm64", "linux-arm64-musl", "linux-x64", "linux-x64-musl"},
            "Unexpected runtime target")
    arch = "arm64" if "arm64" in target else "amd64"
    native = manifest["daemon"] in (("aarch64", "arm64") if arch == "arm64" else ("amd64", "x86_64"))
    require(manifest["platform"] == "linux/" + arch and manifest["translated"] is not native,
            "Incorrect execution architecture")
    if wine:
        require(manifest["schema"] == "aster.k.wine-runtime.v1" and manifest["native_windows"] is False
                and manifest["compatibility"] == "wine64", "Wine cannot attest native Windows")
    else:
        require(manifest["schema"] == "aster.k.linux-runtime.v1", "Unexpected Linux schema")
    k = build["k"]
    digest = hashlib.sha256(json.dumps(k["sources"], sort_keys=True).encode()).hexdigest()
    require(build["schema"] == "aster.k.transport.v1" and build["product"] == "aster-acp"
            and build["target"] == target and build["original_report_sha256"] == manifest["build"]
            and k["sha256"] == manifest["binary"] and manifest["build_id"] == k["build_id"]
            == f"aster-k-candidate-v1:{digest}:{target}" and
            all(x["release_eligible"] is False for x in (build, report, manifest)), "Build identity mismatch")
    model = manifest["model"]
    require(model["identifier"] == SELECTED and model["source"] == "~/.aster/config.acl"
            and model["id"] == MODEL and model["provider"] == SELECTED.split("/")[0]
            and model["mechanism"] == "live_https_streaming_meter" and model["request_body"] == "unaltered"
            and model["tls_verification"] is True, "Unexpected model or meter")
    cases = {t["id"]: t for t in tasks() if t["id"] in ("python-02", "chinese-03", "read_reason-03")}
    rows = [json.loads(line, object_pairs_hook=unique) for line in (directory / "trials.jsonl").read_bytes().splitlines()]
    require(fingerprint() == manifest["dataset"] and manifest["tests"] == list(cases) == [r["task"] for r in rows]
            and report["total"] == len(rows) == 3, "Incomplete runtime suite")
    calls = []
    for row in rows:
        task = cases[row["task"]]
        require(row["ledger"] == token_ledger(row["requests"]) and type(row["ok"]) is bool, "Bad usage ledger")
        calls.extend(row["requests"])
        if not row["ok"]:
            require(bool(row.get("failure")), "Missing runtime failure")
            continue
        require(provider_evidence(row) and row["reconciliation"] == reconciled(row) == "match"
                and row["exit"] == 0 and row["stop"] == "end_turn" and row["correlated"] is True
                and row["extra_frames"] == 0 and not row.get("failure"), "Unverified live response")
        require(row["correct"] is True and row["requires_read"] is bool(task["files"])
                and (not task["files"] or row["read_ok"] is True)
                and row["answer_sha256"] in {answer_digests(a)["answer_sha256"] for a in task["acceptable"]},
                "Answer or read evidence mismatch")
    require(report["passed"] == sum(row["ok"] for row in rows) and report["ledger"] == token_ledger(calls),
            "Runtime totals mismatch")
    return dict(target=target, source=digest, wine=wine, translated=not native, passed=report["passed"],
                total=len(rows), requests=len(calls), usage=report["ledger"]["measured"])


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    print(json.dumps(audit(parser.parse_args().directory)))
