"""Exercise the ACP actually shipped in a locally staged Linux or Windows CLI archive."""
import argparse
import json
from pathlib import Path
import tempfile

import cli_archive
import kimi
import linux_runtime as runtime
from candidate import dump, output, source_identity
from live_cli import require
from paired_report import token_ledger
from paired_tasks import fingerprint, tasks
from stage_cli import TAG, name_for, read, target_of
from toolchain import sha


def identify(data, head, digest):
    target = data["target"]
    stamp = data["build_id"]
    require(target in ("win32-x64","linux-x64","linux-arm64","linux-x64-musl","linux-arm64-musl")
            and data["schema"] == "aster.k.cli-archive.v1" and data["profile"] == "release-dist"
            and data["release_eligible"] is False and data["tag"] == TAG
            and data["source_head"] == head and data["k_digest"] == digest
            and stamp.startswith("aster-cli-pair-v1:") and target_of(stamp) == target
            and data["archive"]["name"] == name_for(target), "archive_identity")
    probes = data["runtime"]["probes"]
    require(set(probes) == set(cli_archive.binaries(target))
            and all(p["build-id"] == stamp for p in probes.values()), "unmatched_probes")
    return target


def run(folder, out):
    receipt = folder/"receipt.json"
    data = read(receipt)
    target = identify(data, output("git","rev-parse","HEAD"), source_identity()[1])
    path = folder/name_for(target)
    require(path.is_file() and not path.is_symlink(), "unsafe_archive")
    names = cli_archive.binaries(target)
    hashes = {key:data["archive"]["members"][key]["sha256"] for key in names}
    arch = "arm64" if "arm64" in target else "amd64"
    daemon = output("docker","info","--format","{{.Architecture}}")
    selected = [t for t in tasks() if t["id"] in ("python-02","read_reason-03","chinese-03")]
    require(len(selected) == 3, "changed_fixtures")
    spec = dict(schema="aster.k.packaged-runtime.v1", receipt=sha(receipt), target=target,
                build_id=data["build_id"], binary=hashes[names[1]], dataset=fingerprint(),
                tests=[t["id"] for t in selected], model=kimi.spec(), daemon=daemon, platform="linux/"+arch,
                translated=daemon not in (("aarch64","arm64") if arch=="arm64" else ("x86_64","amd64")),
                userspace=runtime.IMAGE, runner=sha(Path(__file__)), transport=sha(Path(runtime.__file__)),
                meter=sha(Path(kimi.__file__)), relay=sha(runtime.RELAY), release_eligible=False)
    if target == "win32-x64":
        spec.update(compatibility="wine64", native_windows=False, userspace=runtime.wine_image(),
                    recipe=sha(runtime.WINE))
    out.mkdir(mode=0o700, parents=True)
    with tempfile.TemporaryDirectory(dir=out) as tmp:
        installed = Path(tmp).resolve()/"installed"
        actual = cli_archive.inspect(path,target,spec["build_id"],hashes,installed)
        require(actual == data["archive"], "archive_readback")
        binary = installed/names[1]
        require(not binary.is_symlink() and sha(binary) == spec["binary"], "agent_identity")
        (out/"receipt.json").write_bytes(receipt.read_bytes())
        require(sha(out/"receipt.json") == spec["receipt"],"changed_receipt")
        dump(out/"manifest.json",spec)
        rows = []
        with (out/"trials.jsonl").open("x") as stream:
            for task in selected:
                row = runtime.trial(task,binary,spec)
                rows.append(row)
                stream.write(json.dumps(row,allow_nan=False)+"\n")
                stream.flush()
                print(target,row["task"],row["ok"],row.get("failure",""),flush=True)
                require(not any(c.get("status") in (401,402,403) for c in row.get("requests",[])), "access")
        require(all(sha(installed/name) == value for name,value in hashes.items())
                and sha(path) == actual["sha256"] and read(receipt) == data, "changed_artifact")
    require(all(sha(p) == spec[k] for k,p in (("runner",Path(__file__)),("transport",Path(runtime.__file__)),
              ("meter",Path(kimi.__file__)),("relay",runtime.RELAY))), "changed_runner")
    dump(out/"report.json",dict(manifest=sha(out/"manifest.json"),trials=sha(out/"trials.jsonl"),
         passed=sum(row["ok"] for row in rows),total=len(rows),release_eligible=False,
         ledger=token_ledger(c for row in rows for c in row.get("requests",[]))))
    require(all(row["ok"] for row in rows), "runtime_failure")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--live", required=True, action="store_true")
    parser.add_argument("--archive", required=True, type=Path)
    parser.add_argument("--out", required=True, type=Path)
    args = parser.parse_args()
    run(args.archive, args.out)
