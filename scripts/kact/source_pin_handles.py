"""Observe actual POSIX file lifetimes across atomic snapshot replacements."""
import argparse
import json
from pathlib import Path
import subprocess
import tempfile

from memory_contracts import document, fixture, manifest, open_owner
from toolchain import sha


def handles(pid):
    out = subprocess.run(["lsof", "-nP", "-p", str(pid), "-Ffi"], check=True,
                         timeout=30, text=True, stdout=subprocess.PIPE).stdout
    result = {}
    fd = None
    for line in out.splitlines():
        if line.startswith("f"):
            fd = int(line[1:]) if line[1:].isdigit() else None
        if line.startswith("i") and fd is not None:
            result[fd] = int(line[1:])
    return result


def verify(binary, builder):
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp).resolve()
        directory = fixture(builder, root, 80)
        _, layer = manifest(directory)
        with open_owner(binary, root) as owner:
            def read():
                assert owner.read("record-3")["content"] == document(3)

            pid = owner.peer.proc.pid
            read()
            cold = handles(pid)
            counts = []
            for step in range(65):
                read()
                old = layer.stat().st_ino
                if step % 8 == 0:
                    hot = handles(pid)
                    assert old in hot.values(), "no pinned snapshot"
                    counts.append(len(hot) - len(cold))
                    assert 1 <= counts[-1] <= 8
                new = directory / "replacement"
                new.write_bytes(layer.read_bytes())
                new.replace(layer)
                assert layer.stat().st_ino != old
                read()
                if step % 8 == 0:
                    released = handles(pid)
                    assert old not in released.values(), "stale snapshot remained open"
                    assert len(released) == len(cold), "unexpected retained descriptors"
    return dict(schema="aster.k.pin-handles.v1", binary=sha(binary), fixture=sha(builder),
                runner=sha(Path(__file__)), replacements=65, stride=8, hot_minus_cold=counts,
                released_to_cold=len(counts), release_eligible=False)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for arg in ("binary", "fixture", "out"):
        parser.add_argument("--" + arg, type=Path, required=True)
    args = parser.parse_args()
    report = verify(args.binary.resolve(strict=True), args.fixture.resolve(strict=True))
    with args.out.open("x") as output:
        print(json.dumps(report, indent=2), file=output)
    print(report)
