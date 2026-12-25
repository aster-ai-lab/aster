"""Recompute packaged-agent results from saved receipts without network or model access."""
import argparse
import json
from pathlib import Path

from cli_archive import binaries
from kimi import SELECTED, MODEL
from live_cli import answer_digests, require
from package_live import identify
from paired_report import provider_evidence, reconciled, token_ledger
from paired_tasks import fingerprint, tasks
from qualification import unique
from stage_cli import read
from toolchain import sha


def bind(receipt, manifest):
    acp = binaries(receipt["target"])[1]
    require(manifest["target"] == receipt["target"] and manifest["build_id"] == receipt["build_id"]
            and manifest["binary"] == receipt["archive"]["members"][acp]["sha256"], "identity_mismatch")


def audit(root, reference):
    manifest, report, receipt = [read(root/name) for name in ("manifest.json","report.json","receipt.json")]
    require(manifest["schema"] == "aster.k.packaged-runtime.v1" and manifest["receipt"] == sha(root/"receipt.json")
            and report["manifest"] == sha(root/"manifest.json") and report["trials"] == sha(root/"trials.jsonl")
            and manifest["release_eligible"] is False and report["release_eligible"] is False, "changed_record")
    pinned = read(reference)
    target = identify(receipt,pinned["source_head"],pinned["k_digest"])
    bind(receipt,manifest)
    for key in ("target","build_id","cli_manifest_sha256"):
        require(receipt[key] == pinned[key],"changed_release_identity")
    require(receipt["archive"]["members"] == pinned["archive"]["members"], "changed_members")
    arch = "arm64" if "arm64" in target else "amd64"
    native = manifest["daemon"] in (("arm64","aarch64") if arch=="arm64" else ("amd64","x86_64"))
    wine = target == "win32-x64"
    require(manifest["platform"] == "linux/"+arch and manifest["translated"] is not native, "execution_platform")
    if wine:
        require(manifest["compatibility"] == "wine64" and manifest["native_windows"] is False, "native_claim")
    else:
        require("compatibility" not in manifest,"unexpected_wine")
    model = manifest["model"]
    require(model["identifier"] == SELECTED and model["source"] == "~/.aster/config.acl" and model["id"] == MODEL
            and model["provider"] == SELECTED.split("/")[0] and model["mechanism"] == "live_https_streaming_meter"
            and model["request_body"] == "unaltered" and model["tls_verification"] is True, "model_identity")
    rows = [json.loads(line,object_pairs_hook=unique) for line in (root/"trials.jsonl").read_bytes().splitlines()]
    cases = {t["id"]:t for t in tasks() if t["id"] in ("python-02","chinese-03","read_reason-03")}
    require(manifest["dataset"] == fingerprint() and manifest["tests"] == list(cases) == [r["task"] for r in rows]
            and report["total"] == len(rows) == 3, "case_identity")
    for row in rows:
        require(row["ledger"] == token_ledger(row["requests"]) and type(row["ok"]) is bool, "usage")
        if not row["ok"]:
            require(bool(row.get("failure")), "missing_failure")
            continue
        case = cases[row["task"]]
        require(provider_evidence(row) and row["reconciliation"] == reconciled(row) == "match"
                and row["exit"] == 0 and row["stop"] == "end_turn" and row["correlated"] is True
                and row["extra_frames"] == 0 and not row.get("failure"), "bad_exchange")
        require(row["correct"] is True and row["requires_read"] is bool(case["files"])
                and (not case["files"] or row["read_ok"] is True)
                and row["answer_sha256"] in {answer_digests(s)["answer_sha256"] for s in case["acceptable"]},
                "bad_answer")
    ledger = token_ledger(c for r in rows for c in r["requests"])
    require(report["ledger"] == ledger and report["passed"] == sum(r["ok"] for r in rows), "totals")
    return dict(target=target, wine=wine, translated=not native, passed=report["passed"], ledger=ledger)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory",type=Path)
    parser.add_argument("receipt",type=Path)
    args = parser.parse_args()
    print(json.dumps(audit(args.directory,args.receipt)))
