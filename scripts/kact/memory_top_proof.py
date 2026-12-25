"""Bounded proof for memory::offer, conditional on an ordered input prefix.

A document's key is descending finite f32 score then ascending unique ID.
p counts existing keys preceding the new key. The solver checks every p,
length and allowed limit, with row identities independent of key values.
This model does not prove the comparator, scoring, or K compiler.
"""
import argparse
import json
from pathlib import Path
import shutil
import subprocess

from toolchain import sha


SOURCE = "e1d7e1a4e00beefcfd6f3fe11b0fc1410bfaf906470a120b00505eb8a6fd27b2"


def obligation(limit, n):
    if not 0 <= n <= limit <= 12 or limit == 0:
        raise ValueError("illegal prefix size")
    lines = ["(reset)", "(set-logic QF_LIA)", "(declare-const p Int)",
             f"(assert (and (<= 0 p) (<= p {n})))", "(check-sat)"]
    def define(name, value, sort="Int"):
        lines.append(f"(define-fun {name} () {sort} {value})")
    # p <= i iff the new key precedes old row i.
    define("skip", f"(= p {n})" if n == limit else "false", "Bool")
    define("lo0", 0)
    define("hi0", n)
    invariants = []
    for t in range(4):
        lo, hi, mid = f"lo{t}", f"hi{t}", f"mid{t}"
        define(mid, f"(div (+ {lo} {hi}) 2)")
        invariants.append(f"(=> (< {lo} {hi}) (and (<= 0 {mid}) (< {mid} {n})))")
        define(f"lo{t+1}", f"(ite (and (< {lo} {hi}) (> p {mid})) (+ {mid} 1) {lo})")
        define(f"hi{t+1}", f"(ite (and (< {lo} {hi}) (<= p {mid})) {mid} {hi})")
    size = min(limit, n+1)
    invariants += ["(= lo4 hi4)", "(= lo4 p)", f"(=> (not skip) (and (<= 0 lo4) (< lo4 {size})))"]
    # Old rows have identities 0..n-1. Use n for the new row.
    # A push when n < limit writes n at the new last position.
    for i in reversed(range(size)):
        shifted = f"(ite (> {i} lo4) {i-1} {i})" if i else "0"
        define(f"row{i}", f"(ite skip {i} (ite (= lo4 {i}) {n} {shifted}))")
        # Independent specification: the rank of every retained old identity
        # increases by one iff the inserted key is earlier.
        invariants.append(f"(=> (= p {i}) (= row{i} {n}))")
    for i in range(n):
        invariants.append(f"(=> (> p {i}) (= row{i} {i}))")
        if i+1 < size:
            invariants.append(f"(=> (<= p {i}) (= row{i+1} {i}))")
    lines += ["(assert (not (and "+" ".join(invariants)+")))", "(check-sat)"]
    return "\n".join(lines)+"\n"


def prove(source, out, audit):
    if sha(source) != SOURCE:
        raise ValueError("review changed memory_rank.k before modeling it")
    blocks = [(k,n) for k in range(1,13) for n in range(k+1)]
    program = "".join(obligation(*x) for x in blocks).encode()
    z3 = shutil.which("z3")
    if not z3:
        raise RuntimeError("z3 required")
    result = subprocess.run([z3, "-in"], input=program, capture_output=True, check=True, timeout=120)
    if result.stderr or result.stdout.splitlines() != [b"sat", b"unsat"] * len(blocks):
        raise ValueError("unsatisfied assumption, counterexample or incomplete solver output")
    if not audit:
        out.mkdir(parents=True)
        (out/"offer.smt2").write_bytes(program)
        (out/"answers.txt").write_bytes(result.stdout)
    if (out/"offer.smt2").read_bytes() != program or (out/"answers.txt").read_bytes() != result.stdout:
        raise ValueError("changed proof evidence")
    report = dict(schema="aster.k.memory-top.v1", source=SOURCE, runner=sha(Path(__file__)),
                  input=sha(out/"offer.smt2"), answers=sha(out/"answers.txt"),
                  obligations=len(blocks), positions=sum(n+1 for _,n in blocks),
                  assumptions=["ordered prefix", "total order on distinct documents"],
                  release_eligible=False)
    if audit:
        old = json.loads((out/"report.json").read_bytes())
        if old.pop("solver", None) is None or old != report:
            raise ValueError("changed proof report")
    else:
        report["solver"] = subprocess.check_output([z3,"--version"], text=True).strip()
        (out/"report.json").write_text(json.dumps(report,indent=2)+"\n")
    print(report["obligations"], "prefix sizes verified,", report["positions"], "insertion positions")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path)
    parser.add_argument("out", type=Path)
    parser.add_argument("--audit", action="store_true")
    args = parser.parse_args()
    prove(args.source, args.out, args.audit)
