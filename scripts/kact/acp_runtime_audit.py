"""Join local ACP readback metadata to independently replayed Kimi receipts."""
import argparse
import json
from pathlib import Path
import re
import tempfile

import acp_readback
import feature_report
from feature_report import require
from qualification import unique
from release import SUFFIX
import runtime_audit
from stage_acp import VERSION
from toolchain import SPEC, sha


def read(path):
    return json.loads(path.read_bytes(), object_pairs_hook=unique)


def inventory(r):
    spec = SPEC["products"]["aster-acp"]
    tag = spec["tag"] + VERSION
    require(r["schema"] == "aster.k.acp-readback.v1" and r["product"] == "aster-acp"
            and r["tag"] == tag and r["readback_checked"] is True
            and r["release_eligible"] is False and r["remote_readback"] is False
            and r["runner"] == sha(Path(acp_readback.__file__))
            and set(r["targets"]) == set(spec["targets"]), "Unexpected readback scope")
    files = {"SHA256SUMS"}
    digests = [r["original_receipt"], r["source"], *r["files"].values()]
    for target, item in r["targets"].items():
        win = target.startswith("win32")
        name = tag + "-" + SUFFIX[target] + (".zip" if win else ".tar.gz")
        require(item["archive"] == name and item["member"] == ("aster-acp.exe" if win else "aster-acp"),
                "Wrong archive mapping")
        files.add(name)
        digests.extend([item["binary"], item["build"]])
    require(files == set(r["files"]) and all(re.fullmatch("[0-9a-f]{64}", s) for s in digests)
            and re.fullmatch("[0-9a-f]{40}", r["source_head"]), "Malformed inventory")


def audit(root, baseline):
    r = read(root / "readback.json")
    inventory(r)
    host = "darwin-arm64"
    folder = root / host
    m = read(folder / "manifest.json")
    require(m["cases"] == ["memory", "retention"] and m["arms"]["A"]["sha256"] == baseline
            and m["arms"]["A"]["build"].startswith("aster-cli-pair-v1:")
            and m["arms"]["B"]["sha256"] == r["targets"][host]["binary"]
            and m["arms"]["B"]["build"] == f"aster-k-candidate-v1:{r['source']}:{host}",
            "Native pair mismatch")
    with tempfile.TemporaryDirectory() as tmp:
        caps = feature_report.compare(folder, Path(tmp))
        for name in ("capabilities.json", "capabilities.csv", "requests.csv"):
            require(sha(Path(tmp)/name) == sha(folder/name), "Changed native report")
    guest = {}
    for target, item in r["targets"].items():
        if target == host:
            continue
        folder = root / target
        result = runtime_audit.audit(folder)
        build = read(folder / "build.json")
        manifest = read(folder / "manifest.json")
        require(result["target"] == target and result["source"] == r["source"]
                and build["source_head"] == r["source_head"] and manifest["binary"] == item["binary"]
                and manifest["build"] == item["build"] and manifest["model"] == m["model"],
                "Guest provenance mismatch")
        guest[target] = result
    native = {a: {k: caps[a][k] for k in ("passed", "n", "token_ledger")} for a in "AB"}
    return dict(schema="aster.k.acp-runtime-audit.v1", readback=sha(root/"readback.json"),
                source=r["source"], baseline=baseline, native=native, guests=guest,
                relative_price_envelope=caps["relative_price_envelope"], release_eligible=False)


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("root", type=Path)
    p.add_argument("baseline_sha256")
    args = p.parse_args()
    print(json.dumps(audit(args.root, args.baseline_sha256), indent=2))
