"""Rehearse standalone ACP packaging from explicit, same-source development builds."""
import hashlib
import json
import os
import shutil
import tarfile
import tempfile
import zipfile
from pathlib import Path

from candidate import checked_notice, dump, output, source_identity
from release import SUFFIX, compare
from toolchain import ROOT, SPEC, engine_version, sha


VERSION = engine_version()


def pack(binary, target, destination):
    suffix = SUFFIX[target]
    name = f"aster-acp-v{VERSION}-{suffix}"
    if target.startswith("win32-"):
        archive = destination / (name + ".zip")
        with zipfile.ZipFile(archive, "x", compression=zipfile.ZIP_DEFLATED) as z:
            z.write(binary, binary.name)
        with zipfile.ZipFile(archive) as z:
            content = z.read(binary.name)
    else:
        archive = destination / (name + ".tar.gz")
        with tarfile.open(archive, "x:gz") as t:
            t.add(binary, arcname=binary.name, recursive=False)
        with tarfile.open(archive) as t:
            content = t.extractfile(binary.name).read()
    if hashlib.sha256(content).hexdigest() != sha(binary):
        raise ValueError("Archive readback mismatch")
    return archive


def stage(paths):
    required = SPEC["products"]["aster-acp"]["targets"]
    head = output("git", "rev-parse", "HEAD")
    expected, digest = source_identity()
    records = {}
    binaries = {}
    for folder in paths:
        report = json.loads((folder / "build.json").read_text("utf-8"))
        target = report["target"]
        if target not in required or target in records:
            raise ValueError("Unexpected or duplicate ACP target")
        if (report["schema"] != "aster.k.transport.v1" or report["product"] != "aster-acp"
                or report["source_head"] != head or report["scope"] != "development"
                or report["release_eligible"] is not False):
            raise ValueError("Invalid candidate provenance")
        binary = folder / ("aster-acp.exe" if target.startswith("win32") else "aster-acp")
        info = report["k"]
        if binary.is_symlink() or sha(binary) != info["sha256"]:
            raise ValueError(f"Changed binary for {target}")
        checked_notice(binary)
        if not info.get("bundled_embedding") or info["sources"] != expected or info["build_id"] != f"aster-k-candidate-v1:{digest}:{target}":
            raise ValueError("Mixed K source sets")
        records[target] = info
        binaries[target] = binary
    if set(records) != set(required):
        raise ValueError(f"Missing ACP builds: {sorted(set(required) - set(records))}")
    run = Path(tempfile.mkdtemp(dir=ROOT / "target", prefix="acp-rehearsal-"))
    folder = run / "stage"
    folder.mkdir()
    sums = []
    for target, binary in binaries.items():
        archive = pack(binary, target, folder)
        sums.append(f"{sha(archive)}  ./{archive.name}\n")
    (folder / "SHA256SUMS").write_bytes("".join(sorted(sums)).encode())
    mirror = run / "local-copy"
    shutil.copytree(folder, mirror)
    receipt = compare("aster-acp", VERSION, folder, mirror)
    receipt.update(builds=records, source_head=head, scope="local packaging rehearsal only")
    dump(run / "receipt.json", receipt)
    print("Local rehearsal only. No upload or channel change.", run)


if __name__ == "__main__":
    stage([Path(p) for p in os.environ["ASTER_ACP_RUNS"].split(os.pathsep)])
