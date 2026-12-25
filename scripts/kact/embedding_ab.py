"""Compare the unmodified Rust embedding library and the K library offline.

Run the same single-input API per row. Top-k is measured against a labelled
document as well as against the reference ranking, which need not be perfect.
No product-specific expected scores are inserted into either library.
"""
import argparse
import hashlib
import json
import math
import os
import shutil
import struct
import subprocess
import tempfile
import time
from pathlib import Path

from candidate import dump
from contracts import reference, rust_options
from toolchain import ROOT, EXE, sha, install

ASSETS = ROOT / "crates/embedding/assets"
VERIFY = ROOT / "k/verification/embedding"
VERBS = ("parse save validate encrypt redact decode reload reset watch cancel send inspect "
         "list resolve search stream import export merge delete compress archive restore render convert").split()
NOUNS = ("configuration token credentials command request history database mailbox progress session "
         "workspace profile document schema project vector model report queue calendar").split()
MODES = ("background", "interactive")
EDGES = ("", "  ", "\n", "[UNK]", "[PAD]", "𝔘𝔫𝔦𝔠𝔬𝔡𝔢 Ö café", "Été déjà", "cafe\u0301", "0x03\t✓",
         "汉字对照，文档；索引。", "한국어 검색", "よみがな、検索", "Σίγμα Δοκιμή", "العَرَبِيَّةُ file",
         "snake_Case. HTTP::Request<T>.log", "két [UNK] +[PAD]", "\0🧑‍💻 👨‍👨‍👧‍👧 foo", "a" * 100,
         "z" * 101 + " fallback", "f " * 512 + "overflow", "私" * 3600 + "tail", "𠀁𠀂a",
         "foo[UNK]bar", "foo[PAD]bar", "[pad] value", "abc 𝄞 ×–—≈ hello",
         "विकिपीडिया dữ liệu", "a\u200db\ufeffc", "verifying the tokenizer " * 720)


def corpus():
    for op in VERBS:
        for obj in NOUNS:
            for mode in MODES:
                name = f"{mode}_{op}_{obj}"
                yield name, f"How to {op} the {obj} in {mode} mode?", (
                    f"// {mode} mode implementation to {op} {obj} data.\n"
                    f"fn {name}(context: &Context) -> Result {{ context.{obj}.{op}(Mode::{mode.title()}) }}")


def build(output, anchor):
    opts = rust_options(anchor or reference())
    opts.remove("--test")
    paths = {arm: output / (arm + EXE) for arm in ("A", "B")}
    subprocess.run([*opts, VERIFY / "reference.rs", "-o", paths["A"]], check=True, cwd=ROOT)
    compiler = install()
    subprocess.run([compiler, "lock", "--locked", "--offline"], cwd=ROOT / "k", check=True)
    subprocess.run([compiler, "build", "verification/embedding/main.k", "--offline", "-o", paths["B"]],
                   cwd=ROOT / "k", check=True)
    return paths


def check_corruption(binary):
    checks = {}
    with tempfile.TemporaryDirectory() as temp:
        fixture = Path(temp)
        for file in ASSETS.glob("potion-code-*"):
            shutil.copyfile(file, fixture / file.name)
        for file in sorted(fixture.iterdir()):
            with file.open("r+b") as stream:
                old = stream.read(1)[0]
                stream.seek(0)
                stream.write(bytes([old ^ 1]))
            process = subprocess.run([binary], input=b'', env={**os.environ, "ASTER_EMBEDDING_DIR": str(fixture)},
                                     capture_output=True, timeout=30)
            checks[file.name] = (process.returncode == 1 and b"SHA-256 mismatch" in process.stderr
                                 and not process.stdout)
            shutil.copyfile(ASSETS / file.name, file)
    return checks


def rank(query, docs):
    scores = [(math.sumprod(query, vec), -idx) for idx, vec in enumerate(docs)]
    return [-idx for _, idx in sorted(scores, reverse=True)[:10]]


def run(out, paths):
    data = list(corpus())
    n = len(data)
    inputs = [q for _, q, _ in data] + [s for _, _, s in data] + list(EDGES)
    raw = ''.join(json.dumps(s, ensure_ascii=False) + '\n' for s in inputs).encode()
    (out / "inputs.jsonl").write_bytes(raw)
    result = dict(schema="aster.k.embedding-ab.v1", input_sha256=hashlib.sha256(raw).hexdigest(),
                  queries=n, documents=n, edges=len(EDGES), rows=len(inputs), dimension=256,
                  assets={f.name: sha(f) for f in sorted(ASSETS.glob("potion-code-*"))},
                  scores={}, rejected_corruption=check_corruption(paths["B"]))
    vectors = {}
    for arm, path in paths.items():
        start = time.perf_counter_ns()
        payload = subprocess.check_output([path], input=raw, timeout=180,
                                          env={**os.environ, "ASTER_EMBEDDING_DIR": str(ASSETS)})
        took = (time.perf_counter_ns() - start) / 1e6
        if len(payload) != len(inputs) * 1024:
            raise ValueError("wrong row count")
        vectors[arm] = list(struct.iter_unpack("<256f", payload))
        if not all(math.isfinite(x) for row in vectors[arm] for x in row):
            raise ValueError("non-finite model output")
        (out / f"{arm}.f32le").write_bytes(payload)
        result['scores'][arm] = dict(sha256=sha(path), process_ms=took,
                                     vectors_sha256=hashlib.sha256(payload).hexdigest())
    errors = [max(abs(x - y) for x, y in zip(a, b, strict=True))
              for a, b in zip(*vectors.values(), strict=True)]
    result.update(max_abs_error=max(errors), equal_vectors=errors.count(0),
                  mismatches=[i for i, err in enumerate(errors) if err > 1e-6])
    dump(out / "errors.json", errors)
    rows = []
    with (out / "rankings.jsonl").open("w") as f:
        for idx, (label, _, _) in enumerate(data):
            ranked = {arm: rank(v[idx], v[n:2*n]) for arm, v in vectors.items()}
            overlap = len(set(ranked["A"]) & set(ranked["B"])) / 10
            item = dict(index=idx, label=label, **ranked, overlap_at_10=overlap,
                        query_error=errors[idx], document_error=errors[idx+n])
            rows.append(item)
            print(json.dumps(item), file=f)
    for arm, score in result["scores"].items():
        score["recall_at_10"] = sum(i in row[arm] for i, row in enumerate(rows)) / n
        score["recall_at_1"] = sum(i == row[arm][0] for i, row in enumerate(rows)) / n
        score["mrr_at_10"] = sum(1/(row[arm].index(i)+1) for i, row in enumerate(rows) if i in row[arm]) / n
    result["recall_delta"] = result["scores"]["B"]["recall_at_10"] - result["scores"]["A"]["recall_at_10"]
    result["overlap_at_10"] = sum(row["overlap_at_10"] for row in rows) / n
    result["passed"] = (not result["mismatches"] and result['recall_delta'] >= -0.01 and
                        len(result['rejected_corruption']) == 3 and all(result["rejected_corruption"].values()))
    dump(out / "report.json", result)
    print(json.dumps(result, indent=2))
    if not result["passed"]:
        raise SystemExit(1)


if __name__ == "__main__":
    p = argparse.ArgumentParser()
    p.add_argument("--out", type=Path, required=True)
    p.add_argument("--anchor", type=Path)
    p.add_argument("--executables", type=Path, nargs=2)
    args = p.parse_args()
    dest = args.out.resolve()
    dest.mkdir(parents=True)
    run(dest, dict(zip(("A", "B"), args.executables)) if args.executables else build(dest, args.anchor))
