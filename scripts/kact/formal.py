"""Fail-closed production K proof, independent SMT replay and bounded TLA+ checks."""
import argparse
import json
import os
import re
import shutil
import subprocess
import tempfile
from pathlib import Path

from candidate import dump, source_identity
from toolchain import CONFIG, ROOT, SPEC, VERSION, install, sha

PROJECT = ROOT / "k"
MODEL = PROJECT / "verification"
POLICY = Path("packages/aster_core/policy.k")
LOCK = Path("verification/policy.lock")
DEADLINE = Path("packages/aster_web/deadline.k")
DEADLINE_LOCK = Path("verification/deadline.lock")
TOOLS = ROOT / "target/aster-formal-tools"
TLC_SHA = "936a262061c914694dfd669a543be24573c45d5aa0ff20a8b96b23d01e050e88"


def failure_summary(result):
    problems = []
    for fn in result.get("functions", []):
        for item in fn.get("obligations", []):
            if item.get("tier") not in ("Compiler-Proved", "SMT-Verified"):
                problems.append(dict(function=fn.get("name"), line=item.get("line"),
                                     clause=item.get("clause"), tier=item.get("tier"),
                                     detail=str(item.get("detail", ""))[:300]))
    return json.dumps(dict(summary=result.get("summary"), problems=problems[:8],
                           problem_count=len(problems)), ensure_ascii=False)


def check_json(cmd, *, project=PROJECT, timeout=300, failure=None):
    completed = subprocess.run(cmd, cwd=project, text=True, capture_output=True, timeout=timeout)
    try:
        result = json.loads(completed.stdout)
    except json.JSONDecodeError as exc:
        raise ValueError(completed.stderr[-2000:] or completed.stdout[-2000:] or "Empty proof output") from exc
    if completed.returncode or result.get("ok") is not True:
        if failure is not None:
            dump(failure, result)
        raise ValueError(f"Verification failed ({completed.returncode}) {cmd[:3]} "
                         f"{failure_summary(result)} {completed.stderr[-1000:]}")
    return result


def replay_smt(z3, smt, count):
    rows = []
    for script in sorted(smt.glob("*.smt2")):
        # K emits a diagnostic get-value for counterexamples even after UNSAT.
        # Omit only this model query. Keep every declaration, assertion and check.
        data = script.read_text()
        if data.count("(check-sat)") != 3:
            raise ValueError(f"Unexpected SMT export {script.name}")
        audit = "\n".join(line for line in data.splitlines() if not line.startswith("(get-value "))
        answer = subprocess.run([z3, "-in", "-smt2"], input=audit, text=True, capture_output=True,
                                check=True, timeout=15).stdout.splitlines()
        if answer != ["K_WITNESS", "sat", "K_MUTANT", "sat", "K_PROOF", "unsat"]:
            raise ValueError(f"Independent replay failed: {script.name} {answer}")
        rows.append(dict(file=script.name, source_sha256=sha(script), witness=answer[1],
                         mutant=answer[3], proof=answer[5]))
    if len(rows) != count:
        raise ValueError("Missing SMT export")
    return rows


def clauses(report, preconditions=None):
    checked = []
    for fn in report["functions"]:
        for o in fn["obligations"]:
            if o["kind"] == "requires" and o["tier"] == "Compiler-Proved" and preconditions is not None:
                preconditions.append({"name": fn["name"], **o})
            elif o["kind"] == "ensures" and o["tier"] == "SMT-Verified":
                checked.append((fn["name"], o["clause"], o["expr"], o["tier"]))
            else:
                raise ValueError(f"Unexpected obligation in {fn['name']}: {o}")
    return sorted(checked)


def prove(compiler, out, policy=POLICY, lock=LOCK, prefix="policy::", *, project=PROJECT):
    z3 = shutil.which("z3")
    if not z3:
        raise SystemExit("z3 is required for independent verification")
    proof = out / "proof.cert"
    smt = out / "smt"
    options = ["--json", "--no-cache", "--solver", "builtin", "--locked", "--offline"]
    native = check_json([compiler, "verify", policy, *options, "--check-freeze", lock],
                        project=project, failure=out / "failed-builtin.json")
    dump(out / "builtin.json", native)
    result = check_json([compiler, "verify", policy, *options, "--cross-check",
                         "--check-freeze", lock, "--emit-smt2", smt, "--proof-cert", proof],
                        project=project, failure=out / "failed-proof.json")
    dump(out / "k-proof.json", result)
    summary = result["summary"]
    for report in (native, result):
        if any(report["summary"][k] != 0 for k in ["counterexamples", "unknown", "failed", "weak_spec",
                                                   "vacuous", "assumed_ffi", "cached_hits", "bounded_checked"]):
            raise ValueError("Unproved or assumed policy obligations")
        if report["escape_hatches"] or not report["summary"]["freeze_ok"]:
            raise ValueError("Unexpected escape hatch or changed proof contract")
    count = summary["cross_checked"]
    if (not count or count != summary["smt_verified"] or count != summary["smt2_emitted"]
            or count != native["summary"]["smt_verified"] or summary["cross_disagreements"]):
        raise ValueError("Proof and cross-check counts differ")
    verified = check_json([compiler, "verify", policy, "--json", "--verify-cert", proof], project=project)
    if not verified["cert_verified"]:
        raise ValueError("Certificate verification failed")
    dump(out / "certificate.json", verified)
    dump(out / "z3.json", replay_smt(z3, smt, count))
    expected = clauses(result)
    if len(expected) != count or clauses(native) != expected:
        raise ValueError("Native and cross-checked clauses differ")

    # K runtime FFI assumptions must be visible separately for each entry.
    def check_entry(entry, name):
        # Whole-program checking includes compilation of each entry and its dependencies.
        app = check_json([compiler, "verify", entry, *options, "--only", prefix, "--cross-check"],
                         project=project, timeout=1200, failure=out / ("failed-" + name))
        dump(out / name, app)
        preconditions = []
        totals = app["summary"]
        if (clauses(app, preconditions) != expected or totals["cross_checked"] != count
                or totals["smt_verified"] != count):
            raise ValueError(f"Policy differs between the isolated production module and {entry}")
        if len(preconditions) != totals["compiler_proved"] or any(totals[key] for key in (
                "counterexamples", "unknown", "failed", "weak_spec", "vacuous", "bounded_checked",
                "cached_hits", "cross_disagreements")):
            raise ValueError(f"Unproved or unaccounted application contract in {entry}")
        return preconditions, totals["assumed_ffi"]

    preconditions, assumptions = check_entry("apps/aster-acp/main.k", "linked.json")
    sdk, sdk_assumptions = check_entry("verification/sdk/main.k", "linked-sdk.json")
    protocol, protocol_assumptions = check_entry("verification/protocol/live.k", "linked-protocol.json")
    return dict(protocol_preconditions=protocol, protocol_ffi_assumptions=protocol_assumptions,
                protocol_probe_sha256=sha(MODEL / "protocol/live.k"), contracts_sha256=verified["contracts_sha256"], source_sha256=sha(project / policy),
                lock_sha256=sha(project / lock), summary=summary, builtin=native["summary"], independent_z3=count,
                linked_preconditions=preconditions,
                z3_version=subprocess.check_output([z3, "--version"], text=True).strip(),
                application_ffi_assumptions=assumptions, sdk_preconditions=sdk,
                sdk_ffi_assumptions=sdk_assumptions, sdk_probe_sha256=sha(MODEL / "sdk/main.k"),
                sdk_dispatch_sha256=sha(MODEL / "sdk/dispatch.k"))


def tlc_counts(log):
    # Progress lines use thousands separators. Only the final, ungrouped
    # summary after successful completion reports authoritative counters.
    _, completed, summary = log.partition("Model checking completed. No error has been found.")
    totals = re.findall(r"^(\d+) states generated, (\d+) distinct states found, 0 states left on queue\.$",
                        summary, re.MULTILINE)
    depths = re.findall(r"^The depth of the complete state graph search is (\d+)\.$", summary, re.MULTILINE)
    if not completed or len(totals) != 1 or len(depths) != 1:
        raise ValueError("Missing or ambiguous TLC summary")
    generated, distinct = map(int, totals[0])
    depth = int(depths[0])
    if not generated >= distinct >= depth > 0:
        raise ValueError("Invalid TLC graph counts")
    return dict(generated=generated, distinct=distinct, depth=depth)


def model_check(out, source, scope):
    default = TOOLS / "temurin/Contents/Home/bin/java"
    java = os.environ.get("ASTER_JAVA", str(default) if default.exists() else "java")
    jar = Path(os.environ.get("ASTER_TLA_JAR", TOOLS / "tla2tools-1.7.4.jar")).resolve(strict=True)
    if sha(jar) != TLC_SHA:
        raise ValueError("Unexpected TLA+ tools archive")
    primary = source == "TurnQueue"
    model = out / ("model" if primary else source)
    model.mkdir()
    files = {}
    for name in [source+".tla", source+".cfg"]:
        shutil.copyfile(MODEL / name, model / name)
        files[name] = sha(model / name)
    # TLC extracts standard modules by name and deletes them on JVM exit.
    # Parallel proof runs must never share those paths.
    command = [java, f"-Djava.io.tmpdir={model.resolve()}", "-XX:+UseParallelGC", "-Xmx512m",
               "-cp", str(jar), "tlc2.TLC", "-workers", "2",
               "-config", source+".cfg", source+".tla"]
    tlc = subprocess.run(command, cwd=model, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=240, text=True)
    (out / ("tlc.log" if primary else source + ".log")).write_text(tlc.stdout)
    if tlc.returncode:
        raise ValueError("TLC did not complete successfully")
    return dict(files=files, tla_sha256=sha(jar), scope=scope, **tlc_counts(tlc.stdout))


def artifacts(out):
    paths = list(out.glob("*.log"))
    for folder in (out, out / "deadline"):
        paths.extend(folder / name for name in ("builtin.json", "k-proof.json", "proof.cert", "certificate.json",
                                                "z3.json", "linked.json", "linked-sdk.json", "linked-protocol.json"))
        paths.extend((folder / "smt").glob("*.smt2"))
    return {path.relative_to(out).as_posix(): sha(path) for path in sorted(paths)}


def rc_project(out, compiler, version):
    project = out / "rc-project"
    project.mkdir()
    for directory in ("apps", "packages", "verification", "third_party"):
        shutil.copytree(PROJECT / directory, project / directory)
    manifest = (PROJECT / "k.kcl").read_text(encoding="utf-8")
    pin = 'toolchain { version = "' + VERSION + '" }'
    if manifest.count(pin) != 1:
        raise ValueError("Expected a single stable K pin")
    # K's project_graph.k compares the numeric core only, even on a prerelease.
    # The full tag is pinned separately by archive digest and --version.
    (project / "k.kcl").write_bytes(manifest.replace(pin, pin.replace(VERSION, version.split("-")[0])).encode("utf-8"))
    subprocess.run([compiler, "lock", "--offline"], cwd=project, check=True)
    stable = (PROJECT / "k.lock").read_text(encoding="utf-8").splitlines()
    candidate = (project / "k.lock").read_text(encoding="utf-8").splitlines()
    if (stable[0] != candidate[0] or stable[1].rsplit("\t", 1)[0] != candidate[1].rsplit("\t", 1)[0]
            or stable[2:-1] != candidate[2:-1]):
        raise ValueError("RC changed the locked dependency graph")
    return project


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--output", type=Path)
    parser.add_argument("--rc", action="store_true", help="Check the pinned prerelease in a separate project")
    args = parser.parse_args()
    version = SPEC["klang-rc"] if args.rc else VERSION
    compiler = install(rc=args.rc)
    if subprocess.check_output([compiler, "--version"], text=True).split()[:2] != ["k", "v"+version]:
        raise ValueError("Unexpected K compiler version")
    out = args.output.resolve() if args.output else Path(tempfile.mkdtemp(prefix="k-proof-", dir=ROOT / "target"))
    if args.output:
        out.mkdir(parents=True)
    print("Verification results", out, flush=True)
    before, digest = source_identity()
    contract_sources = {p: sha(p) for p in [
        PROJECT / LOCK, PROJECT / DEADLINE_LOCK, *MODEL.glob("sdk/*.k"), MODEL / "protocol/live.k",
        *MODEL.glob("*.tla"), *MODEL.glob("*.cfg"), Path(__file__), CONFIG / f"klang-v{version}.sha256", compiler,
    ]}
    project = rc_project(out, compiler, version) if args.rc else PROJECT
    subprocess.run([compiler, "lock", "--offline", "--locked"], check=True, cwd=project)
    lock_digest = sha(project / "k.lock")
    (out / "deadline").mkdir()
    deadline = prove(compiler, out / "deadline", DEADLINE, DEADLINE_LOCK, "web::engine_", project=project)
    formal = prove(compiler, out, project=project)
    tlc = model_check(out, "TurnQueue", "Single-session TurnQueue with weak fairness for Start and Settle")
    children = model_check(out, "ChildSettlement",
                           "Two foreground branches and one detached branch with quorum one and weakly fair settlement")
    recovery = model_check(out, "ReceiptRecovery",
                           "Three strict turns, one possible non-replayable mutation per turn, cancellation, crash, "
                           "acknowledgement, external write and explicit verification with weakly fair progress")
    priority = model_check(out, "PromptPriority",
                           "Four normal or urgent admissions, capacity three, at most two model calls per run, "
                           "session-wide cancellation and weakly fair service")
    controls = model_check(out, "ControlReceipts",
                           "Two runs with two turns each, three request keys, queue capacity two, "
                           "late notifications and weakly fair settlement")
    windows = model_check(out, "RunWindows",
                          "Two owners, four interleaved events with up to one oversized record per insertion, "
                          "a two-record window and a three-unit byte budget")
    packages = model_check(out, "PackageDispatch",
                           "Two sessions and two binding generations with single-use approval, "
                           "private response mailboxes, invalid results, expiry and weakly fair settlement")
    protocol = model_check(out, "ProtocolReplay",
                           "One bound host, three runs, two prompt identities, cancellation, "
                           "checkpoint recovery, conflicting replay and weakly fair settlement")
    moli = model_check(out, "MoliCache",
                       "Two installers, exclusive lock, pinned archive validation, separate binary and receipt "
                       "publication, abort and one binary corruption under a trusted receipt directory")
    cascade = model_check(out, "SearchCascade",
                          "All 15 distinct ordered subsets of API, HTTP and browser tiers, budgets zero through seven, "
                          "abstract sufficiency, cancellation and weakly fair completion")
    circuit = model_check(out, "SearchCircuit",
                          "One engine, two concurrent request slots, four admissions, abstract retry deadlines, "
                          "generation isolation, exclusive probes and weakly fair drain")
    usage_receipts = model_check(out, "UsageReceipts",
                                 "Two session epochs with up to four receipts each, absent and explicit zero "
                                 "cache reports and unit cache reads and writes")
    diagnostics = model_check(out, "DiagnosticDelivery",
                              "One peer for a version-1 document with two abstract ticks per budget, "
                              "version filtering, cancellation, expiry and cached delivery liveness check")
    scope_tree = model_check(out, "ScopeTree",
                             "Bounded subtask scope tree (depth 3, 3 nodes) with LIFO right-edge folding, "
                             "kernel-bound effect digests, fail-closed unsafe-obligation guards, compaction "
                             "lineage barriers, crash-replay equivalence and weakly fair settlement")
    if args.rc:
        copied = {ROOT / path: h for path, h in before.items()}
        for name, expected in (copied | contract_sources).items():
            if not name.is_relative_to(PROJECT) or name.name in ("k.kcl", "k.lock"):
                continue
            if sha(project / name.relative_to(PROJECT)) != expected:
                raise ValueError("RC inputs diverged from the production sources")
        subprocess.run([compiler, "lock", "--offline", "--locked"], check=True, cwd=project)
    if (before != source_identity()[0] or sha(project / "k.lock") != lock_digest
            or any(sha(p) != h for p, h in contract_sources.items())):
        raise ValueError("Product changed during formal verification")
    report = dict(schema="aster.k.proofs.v1", k_sources=digest, compiler_sha256=sha(compiler),
                  lane="rc" if args.rc else "stable", compiler_version=version, project_lock_sha256=lock_digest,
                  runner_sha256=sha(Path(__file__)), artifacts=artifacts(out),
                  proof=formal, deadline=deadline, tlc=tlc, child_settlement=children, recovery=recovery, priority=priority,
                  controls=controls, windows=windows, packages=packages, protocol=protocol, moli=moli, cascade=cascade, circuit=circuit, usage_receipts=usage_receipts, diagnostic_delivery=diagnostics, scope_tree=scope_tree, release_eligible=False)
    dump(out / "report.json", report)
    models = (tlc, children, recovery, priority, controls, windows, packages, protocol, moli, cascade, circuit, usage_receipts, diagnostics, scope_tree)
    print(formal["independent_z3"] + deadline["independent_z3"], "SMT obligations verified and replayed,",
          sum(m["distinct"] for m in models), "TLA+ states in", len(models), "bounded models")


if __name__ == "__main__":
    main()
