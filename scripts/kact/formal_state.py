"""Compare the production K decisions to finite oracles and run the independent models."""
import argparse
from itertools import product
import json
from pathlib import Path
import shutil
import subprocess
import tempfile

import formal
import frame_proof
import memory_top_proof
import source_pin_proof
import stream_end_proof
import wiki_retry_proof
from candidate import dump, select_modules, source_identity
from toolchain import EXE, ROOT, TARGET, VERSION, install, sha


PROBE = Path(__file__).with_suffix(".k")
MUTATIONS = {
    "index_complete": ("return !partial && chunks > 0", "return chunks > 0"),
    "recovery_cut": ("if at_request && request <= saved", "if !at_request && request <= saved"),
    "command_stop": ("if cancelled { return -3; }", "if cancelled { return -2; }"),
    "receipt_cancelled": ("if shell && status == -3", "if shell && status == -2"),
    "retry_limited": ("if retried || exhausted || cancelled", "if exhausted || cancelled"),
}


def decisions():
    # Return the observed prefix length, or the invalid/legacy sentinel.
    cuts = []
    for size in range(9):
        for saved, request, rollback in product(range(-2, size + 2), range(size + 2), (False, True)):
            if request not in range(1, size + 1) or saved not in range(-1, size + 1):
                retained = -2
            else:
                retained = min(saved, request) if rollback else saved
            cuts.append(chr(65 + retained))

    # A stop is final once observed. A later token cannot relabel the receipt.
    settled = {-3: "11", -2: "00", 0: "00", 1: "00", 2: "00"}
    receipts = "01" * 7 + "".join(settled.get(code, "01") for code in range(-4, 3))

    # Specify the finite set of recoverable response shapes, independent of
    # branch order in the implementation. Every other combination must stop.
    terminal_limit, accepted, write, text, thought = 8 | 16, 64, 128, 256, 512
    eligible = {(terminal_limit | accepted | thought | w, 0) for w in (0, write)}
    eligible.update((terminal_limit | write | t | h, 1) for t, h in product((0, text), (0, thought)))
    attempts = product(range(1024), [0, 200, 429, 500], [-1, 0, 1, 64], range(-1, 3))
    retries = "".join("1" if status == 200 and budget > 0 and (mask, count) in eligible else "0"
                      for mask, status, budget, count in attempts)
    return dict(index_complete="001110000000", recovery_cut="".join(cuts),
                command_stop="".join(chr(65 + n) for n in [-1, -1, -1, -1, -1, -3, -2, -3]),
                receipt_cancelled=receipts, retry_limited=retries)


def run_probe(compiler, project, binary, output):
    subprocess.run([compiler, "build", "probe.k", "--offline", "--locked", "-o", binary],
                   check=True, cwd=project, timeout=1200)
    result = subprocess.check_output([binary], cwd=project, timeout=30)
    output.write_bytes(result)
    counts, *rows = result.decode("ascii").splitlines()
    # 2**(n-1) partitions for n>0. Each allows every prefix plus a legacy cut.
    if counts.split() != ["256", "1536", "6656"]:
        raise ValueError("Missing journal partitions or transitions")
    return dict(zip(MUTATIONS, rows, strict=True))


def verify_mutants(compiler, project, out):
    # The K compiler refuses to build these mutations. Require a native
    # counterexample per affected contract, never just a nonzero status.
    module = project / formal.POLICY
    source = module.read_text(encoding="utf-8")
    for name, (before, after) in MUTATIONS.items():
        if source.count(before) != 1:
            raise ValueError("Missing or ambiguous mutant for " + name)
        source = source.replace(before, after)
    module.write_text(source, encoding="utf-8", newline="\n")
    subprocess.run([compiler, "lock", "--offline"], cwd=project, check=True)
    check = subprocess.run([compiler, "verify", formal.POLICY, "--offline", "--locked", "--solver", "builtin",
                            "--no-cache", "--json"], cwd=project, stdout=subprocess.PIPE, timeout=300)
    report = json.loads(check.stdout)
    summary = report["summary"]
    if (check.returncode != 1 or report["ok"] is not False or report["solver"] != "builtin"
            or report["escape_hatches"] or any(summary[k] for k in
            ("failed", "unknown", "cached_hits", "bounded_checked", "assumed_ffi", "weak_spec", "vacuous"))):
        raise ValueError("Expected verified native counterexamples")
    failures = {}
    for function in report["functions"]:
        for item in function["obligations"]:
            if item["tier"] == "SMT-Verified":
                continue
            if item["tier"] != "Counterexample" or item["kind"] != "ensures" or item["cached"]:
                raise ValueError("Unexpected mutant verification result")
            failures.setdefault(function["name"].removeprefix("policy::"), []).append(item["clause"])
    expected = {"index_complete": ["no_partial"], "recovery_cut": ["rollback", "preserve"],
                "command_stop": ["cancellation", "timeout"], "receipt_cancelled": ["stopped", "settled"],
                "retry_limited": ["one_attempt"]}
    if failures != expected or set(failures) != set(MUTATIONS) or summary["counterexamples"] != 8:
        raise ValueError(f"Wrong mutated clauses: {failures}")
    (out / "mutant.json").write_bytes(check.stdout)
    return dict(policy=sha(module), observation=sha(out / "mutant.json"), counterexamples=failures)


def cut_projection(compiler, out, sources):
    with tempfile.TemporaryDirectory(dir=out) as scratch:
        project = Path(scratch) / "k"
        for name in ("apps", "packages"):
            shutil.copytree(ROOT / "k" / name, project / name)
        for name in ("k.kcl", "k.lock"):
            shutil.copyfile(ROOT / "k" / name, project / name)
        for name, expected in sources.items():
            if name.startswith(("k/packages/", "k/apps/")) and sha(Path(scratch) / name) != expected:
                raise ValueError("K state probe input changed")
        shutil.copyfile(PROBE, project / "probe.k")
        lock = select_modules(compiler, project, TARGET, False)
        binary = Path(scratch) / ("probe" + EXE)
        live = run_probe(compiler, project, binary, out / "cut.txt")
        expected = decisions()
        if live != expected:
            raise ValueError("Production decisions differ: " + ", ".join(k for k in live if live[k] != expected[k]))

        mutant = verify_mutants(compiler, project, out)
        return dict(journals=256, cuts=1536, transitions=6656, probe=sha(PROBE),
                    binary=sha(binary), target_lock=lock, observation=sha(out / "cut.txt"),
                    cases={k: len(row) for k, row in expected.items()}, mutant=mutant)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path)
    args = parser.parse_args()
    compiler = install()
    subprocess.run([compiler, "lock", "--offline", "--locked"], check=True, cwd=ROOT / "k")
    sources, digest = source_identity()
    checks = {"frame": frame_proof, "stream_end": stream_end_proof,
              "source_pin": source_pin_proof, "wiki_retry": wiki_retry_proof}
    runners = [Path(m.__file__) for m in [formal, memory_top_proof, *checks.values()]]
    pins = {p: sha(p) for p in [Path(__file__), PROBE, compiler, *runners]}
    if args.output:
        out = args.output.resolve()
        out.mkdir(parents=True)
    else:
        out = Path(tempfile.mkdtemp(dir=ROOT / "target", prefix="k-state-"))
    print("State verification", out, flush=True)
    cut = cut_projection(compiler, out, sources)
    print("K cut projection", cut["journals"], "journals,", cut["cuts"], "cuts,", cut["transitions"], "rows")
    print(sum(cut["cases"].values()), "production decisions,", len(cut["mutant"]["counterexamples"]), "mutants detected")
    models = {}
    for name, runner in checks.items():
        runner.verify(out / name)
        models[name] = json.loads((out / name / "report.json").read_bytes())
    original = formal.MODEL
    try:
        formal.MODEL = ROOT / "specs/tla"
        models["btw"] = formal.model_check(out, "BtwSideChannelIsolation", "Two threads, 50 turns")
    finally:
        formal.MODEL = original
    memory = ROOT / "k/packages/aster_core/memory_rank.k"
    memory_top_proof.prove(memory, out / "memory", False)
    memory_top_proof.prove(memory, out / "memory", True)
    if source_identity()[0] != sources or any(sha(p) != h for p, h in pins.items()):
        raise ValueError("Changed state verification inputs")
    distinct = sum(item["distinct"] for item in models.values())
    report = dict(schema="aster.k.state-checks.v1", k_sources=digest, compiler_version=VERSION, target=TARGET,
                  inputs={p.name: h for p, h in pins.items()}, replay_after_cut=cut, models=models,
                  distinct=distinct, memory=json.loads((out / "memory/report.json").read_bytes()),
                  release_eligible=False)
    dump(out / "report.json", report)
    print(distinct, "distinct states in", len(models), "independent bounded models")


if __name__ == "__main__":
    main()
