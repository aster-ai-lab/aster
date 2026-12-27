"""Offline local packages. Foreign builds require separate native qualification."""
import argparse
import shutil
import tempfile
from pathlib import Path

from candidate import dump
from cli_archive import TARGETS
from cli_matrix import identity, prepare, space
from linux_archive import archive_tools
from release_acp import build_archive
from stage_cli import checked, name_for, read
from toolchain import ROOT, TARGET, sha


def targets(selection):
    if selection == "native":
        selection = TARGET
    if selection in ("standard", "all"):
        return [t for t in TARGETS if selection == "all" or not t.endswith("-musl")]
    checked(selection in TARGETS or selection == "kylin-x64", "Unknown build target")
    return [selection]


def run(selection, product):
    matrix = targets(selection)
    checked(product in ("acp", "cli", "both"), "Unknown product")
    checked(selection != "kylin-x64" or product == "cli", "Kylin alias is CLI only")
    before = identity()
    out = Path(tempfile.mkdtemp(prefix="k-dist-", dir=ROOT/"target"))
    print("Local build", out, flush=True)
    records = {}
    for label in matrix:
        target = "linux-x64" if label == "kylin-x64" else label
        space()
        checked(identity() == before, "Source drift")
        if product != "cli":
            native = target == TARGET or target == TARGET + "-musl"
            with archive_tools(target):
                path = build_archive(target, out/"acp"/target, native=native)
            records[path.relative_to(out).as_posix()] = dict(target=target, native=native, sha256=sha(path))
        if product != "acp":
            prepare(target, out, None, before["digest"])
            folder = out/"archives"/target
            receipt = read(folder/"receipt.json")
            path = folder/name_for(target)
            if label != target:
                path = shutil.copyfile(path, folder/name_for(label))
            records[path.relative_to(out).as_posix()] = dict(target=label, native=receipt["runtime"]["runner"]["native"],
                                                            sha256=receipt["archive"]["sha256"])
    checked(identity() == before, "Source drift")
    for name, row in records.items():
        checked(sha(out/name) == row["sha256"], "Archive changed")
    (out/"SHA256SUMS").write_text("".join(f"{r['sha256']}  {n}\n" for n, r in records.items()), encoding="utf-8")
    dump(out/"manifest.json", dict(source=before, archives=records, release_eligible=False))
    print("Local archives verified", len(records), out)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("selection")
    parser.add_argument("product")
    args = parser.parse_args()
    run(args.selection, args.product)
