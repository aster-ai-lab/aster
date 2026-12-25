"""Compare the K ranking implementation with the linked Rust search library."""
import argparse
import json
from pathlib import Path
import random
import subprocess

from contracts import rust_options
from search_ab import SEED, compare_corpus, corpus, weighted_corpus
from toolchain import ROOT, EXE, install, sha

ADAPTERS = ROOT / "k/verification/rank_fusion"


def calibrated():
    rng = random.Random(SEED)
    for i, packet in enumerate(weighted_corpus()):
        packet["constant"] = (0, 0.5, 42, 60, 1000000, -1, 1000001)[i % 7]
        packet["native"] = (0, 0.1, 1, 0.2, -0.1, 1.1)[i % 6]
        for source in packet["sources"]:
            for row in source["rows"]:
                score = rng.choice([None, -1, 0, 0.2, 0.2, 0.35, 0.9, 1, 2])
                if score is not None:
                    row["relevance_score"] = score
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
    subprocess.run([compiler, "build", "verification/rank_fusion/main.k", "--offline", "-o", binaries["B"]],
                   cwd=ROOT / "k", check=True)
    return binaries, sha(search)


def compare(out, anchor):
    source = {str(p.relative_to(ROOT)): sha(p) for p in
              [Path(__file__).resolve(), Path(__file__).resolve().with_name("search_ab.py"), ADAPTERS / "main.k", ADAPTERS / "reference.rs", ROOT / "k/k.lock",
               *sorted((ROOT / "k/packages/aster_web").glob("*.k"))]}
    binaries, lib = build(out, anchor)
    return all([compare_corpus(out, anchor, source, binaries, lib, "default", corpus()),
                compare_corpus(out / "weighted", anchor, source, binaries, lib, "weighted", weighted_corpus()),
                compare_corpus(out / "calibrated", anchor, source, binaries, lib, "calibrated", calibrated())])


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--anchor", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    args.out.mkdir(parents=True)
    raise SystemExit(int(not compare(args.out.resolve(), args.anchor.resolve(strict=True))))
