"""Bind local Desktop, CLI and metered ACP receipts to one candidate source digest."""
import argparse
import json
from pathlib import Path
import tempfile

from candidate import dump
from cli_archive import binaries
from live_cli import require
from package_live_audit import audit as guest
from paired_report import compare, verify
from stage_cli import read, SPECIFICATION, name_for
from toolchain import sha

DESKTOP = ("darwin-arm64", "win32-x64")


def bind_desktop(receipt, desktop):
    target = receipt["target"]
    agent = binaries(target)[1]
    pin = receipt["archive"]["members"][agent]["sha256"]
    require(desktop["companion"] == dict(target=target, sha256=pin, k_digest=receipt["k_digest"],
            build_id=receipt["build_id"]) and desktop["files"][agent] == pin and
            desktop["probes"]["probes"] == receipt["runtime"]["probes"] and
            desktop["release_eligible"] is False, "desktop_companion_mismatch")


def check_file(root, name, digest):
    path = root/name
    require(name == path.name and not path.is_symlink() and path.is_file()
            and sha(path) == digest, "artifact_mismatch")


def audit(prefix, matrix, mac, windows):
    folder = lambda part: prefix.with_name(prefix.name+"-"+part)
    dist = folder("dist")
    m = read(dist/"matrix.json")
    rec = read(dist/"rehearsal.json")
    targets = set(SPECIFICATION["targets"])
    require(m == read(matrix/"matrix.json") and rec == read(matrix/"rehearsal/receipt.json")
            and set(m["targets"]) == set(rec["builds"]) == targets and
            all(t["ok"] is True for t in m["targets"].values()) and m["release_eligible"] is False
            and rec["release_eligible"] is False and rec["readback_checked"] is True
            and rec["remote_readback"] is False and rec["source_head"] == m["source"]["head"], "matrix")
    require(len(rec["files"]) == len(targets)+2, "inventory")
    for sub in ("stage","local-copy"):
        root = matrix/"rehearsal"/sub
        require(set(f.name for f in root.iterdir())==set(rec["files"]), "inventory")
        for name, digest in rec["files"].items():
            check_file(root,name,digest)
    products = {}
    source = m["source"]["digest"]
    for target in sorted(targets):
        path = dist/(target+".json")
        item = read(path)
        archive = item["archive"]
        link = read(folder("linkage")/path.name)
        acp = archive["members"][binaries(target)[1]]["sha256"]
        require(item == rec["builds"][target] == read(matrix/"archives"/target/"receipt.json")
                and item["target"] == link["target"] == target and item["source_head"] == rec["source_head"]
                and item["k_digest"] == link["k_digest"] == source and link["receipt"] == sha(path)
                and link["agent"] == acp and archive["name"] == name_for(target)
                and rec["files"][archive["name"]] == archive["sha256"] and
                item["release_eligible"] is False and link["release_eligible"] is False, "cli_identity")
        check_file(matrix/"archives"/target, archive["name"], archive["sha256"])
        entry = dict(agent=acp, archive=archive["sha256"], receipt=sha(path), build=item["build_id"])
        if target in DESKTOP:
            install = mac if target == "darwin-arm64" else windows
            desktop = read(folder("desktop-package")/target/"receipt.json")
            require(desktop == read(install/"receipt.json"), "desktop_receipt")
            bind_desktop(item,desktop)
            check_file(install, desktop["artifact"], desktop["sha256"])
            entry["desktop"] = desktop["sha256"]
        if target != "darwin-arm64":
            entry["guest"] = guest(folder("packaged")/target, path)
        products[target] = entry
    smoke = folder("smoke")
    spec,pairs = verify(smoke)
    with tempfile.TemporaryDirectory() as temp:
        report = compare(spec,pairs,Path(temp))
        for f in ("report.json","pairs.csv"):
            require(sha(smoke/f)==sha(Path(temp)/f), "smoke_replay")
    primary = products["darwin-arm64"]
    require(report["build"]["B"] == dict(binary_sha256=primary["agent"], build=primary["build"])
            and report["pairs"] == 3, "smoke_identity")
    return dict(schema="aster.k.package-set.v1", source=source, targets=products,
        native_smoke=report["counts"], inventory=rec["files"], release_eligible=False,
        complete_probes=all(v["guest"]["passed"]==3 for v in products.values() if "guest" in v)
                        and report["counts"].get("both_pass")==3)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    for name in ("prefix","matrix","mac","windows","out"):
        parser.add_argument(name, type=Path)
    args = parser.parse_args()
    summary = audit(args.prefix,args.matrix,args.mac,args.windows)
    if args.out.exists():
        require(summary==read(args.out), "changed_report")
    else:
        dump(args.out,summary)
    print(summary["source"], len(summary["targets"]), "targets", len(summary["inventory"]), "staged files")
    if not summary["complete_probes"]:
        raise SystemExit(1)
