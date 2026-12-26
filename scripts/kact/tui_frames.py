"""Compare synthetic PTY recordings at named checkpoints with the TUI tests' vt100.

Each input is an ordered JSON array. A record such as
{"event":"welcome","rows":24,"columns":80,"bytes_hex":"1b5b324a"}
specifies the size *before* the new output bytes. The recorder must use the
same scripted inputs and event boundaries in both arms. Raw PTY contents and
cell values are deliberately excluded from reports.
"""
import argparse
import hashlib
import json
from pathlib import Path
import struct
import subprocess
import tempfile

from candidate import dump
from contracts import rust_options
from toolchain import EXE, ROOT, sha

SOURCE = ROOT / "k/verification/tui/frames.rs"
MAX_BYTES = 16 * 1024 * 1024


def build_observer(anchor, target):
    deps = {"vt100", "serde_json", "sha2"}
    opts = rust_options(anchor, "aster", dependencies=deps)
    opts.remove("--test")
    if any(sum(arg.startswith(name + "=") for arg in opts) != 1 for name in deps):
        raise ValueError("missing TUI test dependency")
    subprocess.run([*opts, SOURCE, "-o", target], cwd=ROOT, check=True)


def encode(records):
    if not isinstance(records, list) or not 1 <= len(records) <= 128:
        raise ValueError("expected 1 to 128 PTY checkpoints")
    timeline = []
    stream = bytearray()
    total = 0
    for record in records:
        if not isinstance(record, dict) or set(record) != {"event", "rows", "columns", "bytes_hex"}:
            raise ValueError("invalid PTY checkpoint fields")
        name, rows, cols, data = (record[k] for k in ("event", "rows", "columns", "bytes_hex"))
        if (not isinstance(name, str) or not name.strip() or len(name) > 128
                or type(rows) is not int or not 1 <= rows <= 300
                or type(cols) is not int or not 2 <= cols <= 300
                or not isinstance(data, str) or len(data) > 2 * (MAX_BYTES - total)):
            raise ValueError("invalid PTY checkpoint")
        block = bytes.fromhex(data)
        if 2 * len(block) != len(data):
            raise ValueError("expected contiguous hexadecimal PTY bytes")
        total += len(block)
        timeline.append((name, rows, cols))
        stream.extend(struct.pack(">HHI", rows, cols, len(block)))
        stream.extend(block)
    if total == 0:
        raise ValueError("empty PTY recording")
    return timeline, stream


def difference(a, b):
    """Return only the first differing field path, with zero-based coordinates."""
    if isinstance(a, dict) and isinstance(b, dict) and a.keys() == b.keys():
        for key in a:
            if a[key] != b[key]:
                return [key, *difference(a[key], b[key])]
    if isinstance(a, list) and isinstance(b, list):
        for index, (left, right) in enumerate(zip(a, b)):
            if left != right:
                return [index, *difference(left, right)]
        if len(a) != len(b):
            return ["length"]
    return []


def compare(observer, baseline, candidate):
    timeline, left = encode(baseline)
    other, right = encode(candidate)
    if timeline != other:
        raise ValueError("PTY event order, count or dimensions differ")
    frames = []
    with tempfile.TemporaryFile() as a, tempfile.TemporaryFile() as b:
        for data, target in ((left, a), (right, b)):
            subprocess.run([observer], input=data, stdout=target, check=True, timeout=90)
            target.seek(0)
        for (event, rows, columns), fa, fb in zip(timeline, a, b, strict=True):
            item = dict(event=event, rows=rows, columns=columns,
                        baseline_sha256=hashlib.sha256(fa).hexdigest(),
                        candidate_sha256=hashlib.sha256(fb).hexdigest(), equal=fa == fb)
            if not item["equal"]:
                item["difference"] = difference(json.loads(fa), json.loads(fb))
            frames.append(item)
    return dict(schema="aster.k.tui-frames.v1", observer_sha256=sha(observer),
                scope="vt100 observable state at recorded checkpoints", release_eligible=False,
                equal=all(frame["equal"] for frame in frames), frames=frames)


def synchronized(observer, records):
    """Replay every completed synchronized update, keeping the VT state across events."""
    begin, end = b"\x1b[?2026h", b"\x1b[?2026l"
    chunks, owners = [], []
    phases = [[] for _ in records]
    for index, record in enumerate(records):
        data = bytes.fromhex(record["bytes_hex"])
        start = 0
        while (opening := data.find(begin, start)) >= 0:
            closing = data.find(end, opening + len(begin))
            if closing < 0 or begin in data[opening + len(begin):closing]:
                raise ValueError("Incomplete or nested synchronized update")
            stop = closing + len(end)
            chunks.append(record | {"bytes_hex": data[start:stop].hex()})
            owners.append(index)
            start = stop
        if start < len(data):
            # Terminal queries or unsynchronized output still affect the next paint.
            chunks.append(record | {"bytes_hex": data[start:].hex()})
            owners.append(None)
    _, stream = encode(chunks)
    with tempfile.TemporaryFile() as rendered:
        subprocess.run([observer], input=stream, stdout=rendered, check=True, timeout=90)
        rendered.seek(0)
        for index, frame in zip(owners, rendered, strict=True):
            if index is not None:
                phases[index].append(hashlib.sha256(frame).hexdigest())
    return phases


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("anchor", "baseline", "candidate", "out"):
        parser.add_argument("--" + name, type=Path, required=True)
    args = parser.parse_args()
    records = []
    inputs = []
    for path in (args.baseline, args.candidate):
        with path.open("rb") as source:
            data = source.read(MAX_BYTES * 3 + 1)
        if len(data) > MAX_BYTES * 3:
            raise ValueError("recording file limit")
        records.append(json.loads(data.decode("utf-8")))
        inputs.append(hashlib.sha256(data).hexdigest())
    args.out.mkdir(mode=0o700, parents=True)
    with tempfile.TemporaryDirectory() as directory:
        observer = Path(directory) / ("frames" + EXE)
        build_observer(args.anchor, observer)
        report = compare(observer, *records)
    report.update(input_sha256=inputs, source_sha256=sha(SOURCE), anchor_sha256=sha(args.anchor))
    dump(args.out / "report.json", report)
    if not report["equal"]:
        raise SystemExit("PTY frame mismatch")


if __name__ == "__main__":
    main()
