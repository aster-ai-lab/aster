"""Compare the production K and Rust search ranking and result windows offline."""
import argparse
from collections import Counter
import hashlib
import json
import math
from pathlib import Path
import random
import subprocess
import tempfile
import time

from candidate import dump
from contracts import reference, rust_options
from toolchain import ROOT, EXE, install, sha

ADAPTERS = ROOT / "k/verification/search"
ENGINES = [("ddg", "DuckDuckGo"), ("wiki", "Wikipedia"), ("brave", "Brave"), ("bing", "Bing"),
           ("360", "360 Search"), ("bing_cn", "Bing China"), ("sogou", "Sogou")]
SEED = 0xA57E
COUNT = 1200


def corpus():
    rng = random.Random(SEED)
    for i in range(COUNT):
        hosts = rng.randint(1, 9)
        keys = rng.randint(1, 17)
        catalog = [(f"h{rng.randrange(hosts)}.example.org", str(k)) for k in range(keys)]
        sources = []
        for engine, name in rng.sample(ENGINES, 1 + i % len(ENGINES)):
            rows = []
            for _ in range(rng.randint(0, 10)):
                host, path = rng.choice(catalog)
                scheme = rng.choice(("http://", "https://"))
                prefix = rng.choice(("", "www."))
                suffix = rng.choice(("", "/"))
                url = f"{scheme}{prefix}{host}/{path}{suffix}"
                rows.append(dict(url=url, title=f"例 {path} {name}", content="条" * rng.randrange(1, 6) + engine))
            sources.append(dict(name=name, engine=engine, rows=rows))
        yield dict(sources=sources, limit=1 + i % 10)


def weighted_corpus():
    # Replay the exact same URLs, source order and limits under different weights.
    weights = (0.0, 0.5, 1.25, 2.0, 2.5, 0.25, 1.0)
    for i, packet in enumerate(corpus()):
        for j, source in enumerate(packet["sources"]):
            source["weight"] = weights[(i + j) % len(weights)]
        yield packet


def build(out, anchor):
    linked = rust_options(anchor, dependencies={"serde_json", "aster_core"})
    core = Path(next(x for x in linked if x.startswith("aster_core=")).split("=", 1)[1])
    fp = core.parent.parent / ".fingerprint"
    name = core.stem.replace("libaster_core-", "aster-core-")
    deps = json.loads((fp / name / "lib-aster_core.json").read_text())["deps"]
    checksum, = [x[3].to_bytes(8, "little").hex() for x in deps if x[1] == "aster_search"]
    path, = [p for p in fp.glob("aster-search-*/lib-aster_search") if p.read_text().strip() == checksum]
    search = core.parent / f'libaster_search-{path.parent.name.split("-")[-1]}.rlib'
    linked.remove("--test")
    binaries = {arm: out / (arm + EXE) for arm in "AB"}
    subprocess.run([*linked, "--extern", "aster_search=" + str(search), ADAPTERS / "reference.rs",
                    "-o", binaries["A"]], cwd=ROOT, check=True)
    compiler = install()
    subprocess.run([compiler, "lock", "--locked", "--offline"], cwd=ROOT / "k", check=True)
    subprocess.run([compiler, "build", "verification/search/main.k", "--offline", "-o", binaries["B"]],
                   cwd=ROOT / "k", check=True)
    return binaries, sha(search)


def differences(a, b):
    issues = set()
    for key in ("health", "met"):
        if a[key] != b[key]:
            issues.add(key)
    if len(a["items"]) != len(b["items"]):
        issues.add("window")
    for x, y in zip(a["items"], b["items"]):
        for key in ("url", "title", "content", "engines"):
            if x[key] != y[key]:
                issues.add(key)
        if not math.isclose(x["score"], y["score"], abs_tol=1e-6):
            issues.add("score")
    return sorted(issues)


def compare(out, anchor):
    source = {str(p.relative_to(ROOT)): sha(p) for p in
              [Path(__file__).resolve(), ADAPTERS / "main.k", ADAPTERS / "reference.rs", ROOT / "k/k.lock",
               *sorted((ROOT / "k/packages/aster_web").glob("*.k"))]}
    binaries, lib = build(out, anchor)
    return all([compare_corpus(out, anchor, source, binaries, lib, "default", corpus()),
                compare_corpus(out / "weighted", anchor, source, binaries, lib, "weighted", weighted_corpus())])


def compare_corpus(out, anchor, source, binaries, lib, mode, packets):
    out.mkdir(exist_ok=True)
    data = "".join(json.dumps(packet, ensure_ascii=False) + "\n" for packet in packets).encode()
    spec = dict(schema="aster.k.search-ab.v1", seed=SEED, mode=mode, total=COUNT, sources=source, rust_lib=lib,
                anchor=sha(anchor), release_eligible=False, external_requests=False,
                inputs=hashlib.sha256(data).hexdigest(), arms={k:sha(v) for k, v in binaries.items()})
    dump(out / "manifest.json", spec)
    results, timing = {}, {}
    for arm, binary in binaries.items():
        start = time.perf_counter_ns()
        response = subprocess.run([binary], input=data, stdout=subprocess.PIPE, timeout=300, check=True).stdout
        timing[arm] = (time.perf_counter_ns() - start) / 1e6
        rows = [json.loads(line) for line in response.splitlines()]
        if len(rows) != COUNT or sha(binary) != spec["arms"][arm]:
            raise ValueError("Incomplete response or changed adapter")
        results[arm] = rows
    failed, reasons = [], Counter()
    raw = out / "trials.jsonl"
    with raw.open("x", encoding="utf-8") as handle:
        for i, (a, b) in enumerate(zip(results["A"], results["B"])):
            issues = differences(a, b)
            if issues:
                failed.append(i)
                reasons.update(issues)
            print(json.dumps(dict(n=i, A=a, B=b, differences=issues), ensure_ascii=False), file=handle)
    if any(sha(ROOT / k) != v for k, v in source.items()):
        raise ValueError("Changed ranking source")
    report = dict(manifest=sha(out / "manifest.json"), trials=sha(raw), total=COUNT, passed=COUNT-len(failed),
                  mismatches=reasons, failed=failed, corpus_ms=timing, release_eligible=False)
    dump(out / "report.json", report)
    print("Search windows", mode, report["passed"], "/", COUNT, "differences", dict(reasons))
    return not failed


if __name__ == "__main__":
    p = argparse.ArgumentParser()
    p.add_argument("--anchor", type=Path)
    p.add_argument("--out", type=Path)
    args = p.parse_args()
    if args.out:
        args.out.mkdir(parents=True, exist_ok=False)
    output = args.out.resolve() if args.out else Path(tempfile.mkdtemp(dir=ROOT / "target", prefix="k-search-ab-"))
    print("Evidence", output, flush=True)
    raise SystemExit(int(not compare(output, args.anchor or reference())))
