"""Measure production K journal indexing and scope projection on synthetic logs."""
import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

from candidate import dump, select_modules, source_identity
from paired_report import distribution, percentile
from toolchain import EXE, ROOT, TARGET, VERSION, install, sha

PROBE = Path(__file__).with_suffix(".k")
MIB = 1 << 20
ROW_SIZE = 16 << 10
SAMPLES = 30


def fact(seq, kind, payload):
    record = dict(type=kind, seq=seq, key=f"{kind}:{seq}", cause=None, payload=payload)
    return json.dumps(record, ensure_ascii=False, separators=(",", ":")).encode("utf-8") + b"\n"


def fixture(folder, size):
    count = size // ROW_SIZE
    def opened(seq, index):
        return fact(seq, "scope.open", dict(schema="aster.code.scope-open.v1", scope_id=f"s_{index}",
                    parent_id="root", depth=1, summary="合成回放", open_seq=seq))

    def closed(seq, index):
        return fact(seq, "scope.close", dict(schema="aster.code.scope-close.v1", scope_id=f"s_{index}",
                    memory=f"scope-memory-{index}" + "摘要" * 100, changed_paths=[], failed_receipts=[],
                    effect_digest="", verified=True))

    last = closed(count, 8)
    prefix = folder / "prefix.jsonl"
    full = folder / "scope.jsonl"
    with prefix.open("wb") as handle:
        for index in range(1, 8):
            handle.write(opened(2 * index - 1, index))
            handle.write(closed(2 * index, index))
        handle.write(opened(15, 8))
        for seq in range(16, count):
            kind = "user.message" if seq % 2 == 0 else "model.turn"
            payload = {} if seq % 2 == 0 else dict(kind="text", tool_effect_protocol=1)
            size_left = size - len(last) - handle.tell() if seq == count - 1 else ROW_SIZE
            padding = size_left - len(fact(seq, kind, dict(payload, text="")))
            handle.write(fact(seq, kind, dict(payload, text="x" * padding)))
    shutil.copyfile(prefix, full)
    with full.open("ab") as handle:
        handle.write(last)
    if full.stat().st_size != size:
        raise ValueError("Wrong journal size")
    return {p.name: sha(p) for p in (prefix, full)}


def metrics(observations):
    values = sorted(observations)
    if len(values) != SAMPLES or values[0] <= 0:
        raise ValueError("Missing or invalid latency")
    # Preserve the repository's sample-size limits for reporting tail latency.
    # These supplementary ranks describe this one sample, not population tails.
    return dict(distribution=distribution(values), observed_rank_29=percentile(values, .95),
                observed_rank_30=percentile(values, .99))


def load():
    return os.getloadavg() if hasattr(os, "getloadavg") else None


def measure(binary, folder, size):
    files = fixture(folder, size)
    before = load()
    output = subprocess.check_output([binary], cwd=folder, text=True, encoding="utf-8", timeout=1200)
    after = load()
    samples = {}
    snapshots = set()
    for line in output.splitlines():
        total, rows, index, project, update, snapshot = map(int, line.split())
        if total != size or rows != size // ROW_SIZE or snapshot <= 0:
            raise ValueError("Unexpected K scope projection")
        snapshots.add(snapshot)
        for key, value in (("inspect", index), ("full_projection", project), ("initial", index + project),
                           ("one_event_projection", update)):
            samples.setdefault(key, []).append(value)
    if len(snapshots) != 1 or any(sha(folder / name) != h for name, h in files.items()):
        raise ValueError("Unstable scope fixture or output")
    return dict(bytes=size, rows=size // ROW_SIZE, snapshot_bytes=snapshots.pop(), files=files,
                load_before=before, load_after=after, ns=samples,
                stats_ns={key: metrics(values) for key, values in samples.items()})


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, required=True)
    out = parser.parse_args().out.resolve()
    out.mkdir(parents=True)
    compiler = install()
    sources, digest = source_identity()
    pins = {p: sha(p) for p in (compiler, Path(__file__), PROBE)}
    with tempfile.TemporaryDirectory(dir=out) as scratch:
        project = Path(scratch) / "k"
        for folder in ("apps", "packages", "third_party"):
            shutil.copytree(ROOT / "k" / folder, project / folder)
        for name in ("k.kcl", "k.lock"):
            shutil.copyfile(ROOT / "k" / name, project / name)
        for path, expected in sources.items():
            if path.startswith("k/") and sha(Path(scratch) / path) != expected:
                raise ValueError("K source drift during copy")
        shutil.copyfile(PROBE, project / PROBE.name)
        lock = select_modules(compiler, project, TARGET, False)
        binary = Path(scratch) / ("probe" + EXE)
        subprocess.run([compiler, "build", PROBE.name, "--offline", "--locked", "-o", binary],
                       cwd=project, check=True, timeout=1200)
        results = []
        for size in (1, 16, 64):
            with tempfile.TemporaryDirectory(dir=scratch, prefix="scope 合成 ") as work:
                result = measure(binary, Path(work), size * MIB)
            results.append(result)
            print(size, "MiB", result["stats_ns"]["initial"], flush=True)
        if source_identity()[0] != sources or any(sha(p) != h for p, h in pins.items()):
            raise ValueError("Benchmark inputs changed")
        dump(out / "report.json", dict(schema="aster.k.scope-benchmark.v1", offline=True, release_eligible=False,
            k_sources=digest, compiler_version=VERSION, target=TARGET, target_lock=lock,
            inputs={p.name: h for p, h in pins.items()}, binary=sha(binary), logical_cpus=os.cpu_count(),
            samples_per_size=SAMPLES, results=results))


if __name__ == "__main__":
    main()
