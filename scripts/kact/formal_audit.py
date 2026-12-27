"""Audit stable and RC formal runs against the checked-out sources and pinned compilers."""
import argparse
import json
from pathlib import Path
import subprocess
import tempfile

import formal
from candidate import source_identity
from toolchain import SPEC, VERSION, install, sha

MODELS = {
    "tlc": "TurnQueue", "child_settlement": "ChildSettlement", "recovery": "ReceiptRecovery",
    "priority": "PromptPriority", "controls": "ControlReceipts", "windows": "RunWindows",
    "packages": "PackageDispatch", "protocol": "ProtocolReplay", "moli": "MoliCache",
    "cascade": "SearchCascade", "circuit": "SearchCircuit", "usage_receipts": "UsageReceipts",
    "diagnostic_delivery": "DiagnosticDelivery", "scope_tree": "ScopeTree",
}


def read(path):
    return json.loads(path.read_bytes())


def require(value, detail):
    if not value:
        raise ValueError(detail)


def check_model(out, name, record):
    primary = name == "TurnQueue"
    model = out / ("model" if primary else name)
    files = [name + ".tla", name + ".cfg"]
    pins = {file: sha(formal.MODEL / file) for file in files}
    require(record["tla_sha256"] == formal.TLC_SHA and record["files"] == pins
            and all(sha(model / f) == pins[f] for f in files), "Changed model " + name)
    log = (out / ("tlc.log" if primary else name + ".log")).read_text(encoding="utf-8")
    counts = formal.tlc_counts(log)
    require(all(record[k] == n for k, n in counts.items()), "Changed TLC result " + name)
    return counts["distinct"]


def check_report(data, count, *, native=False, linked=False):
    s = data["summary"]
    require(data["ok"] is True and not data["escape_hatches"] and s["freeze_ok"] is True
            and s["smt_verified"] == count and count > 0 and not any(s[k] for k in
                ("unknown", "weak_spec", "vacuous", "cached_hits", "counterexamples", "failed", "bounded_checked")),
            "Failed, incomplete, cached or assumed proof")
    require(s["assumed_ffi"] == len(data["assumed_ffi"]) and (linked or s["assumed_ffi"] == 0), "FFI drift")
    if native:
        require(data["solver"] == "builtin", "Not a native K proof")
    else:
        require(data["solver"] == "cross-check:builtin+z3" and s["cross_checked"] == count
                and s["cross_disagreements"] == 0, "Solver disagreement")


def check_proof(folder, record, compiler, project, source, lock):
    native, cross = read(folder / "builtin.json"), read(folder / "k-proof.json")
    count = record["independent_z3"]
    for pin, file in (("protocol_probe", "protocol/live.k"), ("sdk_probe", "sdk/main.k"),
                      ("sdk_dispatch", "sdk/dispatch.k")):
        require(record[pin + "_sha256"] == sha(formal.MODEL / file) == sha(project / "verification" / file),
                "Changed linked probe " + file)
    require(record["source_sha256"] == sha(project / source) == sha(formal.PROJECT / source)
            and record["lock_sha256"] == sha(project / lock) == sha(formal.PROJECT / lock),
            "Changed K source or proof lock")
    check_report(native, count, native=True)
    check_report(cross, count)
    require(native["summary"] == record["builtin"] and cross["summary"] == record["summary"]
            and count == cross["summary"]["smt2_emitted"], "Discrepant proof inventory")
    cert = read(folder / "certificate.json")
    verified = formal.check_json([compiler, "verify", source, "--verify-cert", folder / "proof.cert", "--json"],
                                 project=project)
    require(verified["cert_verified"] is True and cert["cert_verified"] is True
            and verified["contracts_sha256"] == record["contracts_sha256"]
            and all(verified[k] == cert[k] for k in ("certificate_sha256", "source_sha256", "contracts_sha256")),
            "Invalid proof certificate")
    # Re-emit from the frozen production module before evaluating any supplied SMT.
    with tempfile.TemporaryDirectory() as tmp:
        smt = Path(tmp) / "smt"
        fresh = formal.check_json([compiler, "verify", source, "--solver", "builtin", "--no-cache",
                                   "--check-freeze", lock, "--locked", "--offline", "--json", "--emit-smt2", smt],
                                  project=project)
        check_report(fresh, count, native=True)
        expected = {p.name: sha(p) for p in smt.glob("*.smt2")}
        require(len(expected) == count and expected == {p.name: sha(p) for p in (folder / "smt").glob("*.smt2")},
                "Original SMT differs from fresh export")
    clauses = formal.clauses(fresh)
    require(len(clauses) == count and clauses == formal.clauses(native) == formal.clauses(cross), "Clause drift")
    require(read(folder / "z3.json") == formal.replay_smt("z3", folder / "smt", count), "Invalid solver transcript")
    for name, key, ffi in (("linked", "linked", "application"), ("linked-sdk", "sdk", "sdk"),
                           ("linked-protocol", "protocol", "protocol")):
        linked = read(folder / (name + ".json"))
        check_report(linked, count, linked=True)
        preconditions = []
        require(formal.clauses(linked, preconditions) == clauses and preconditions == record[key+"_preconditions"]
                and len(preconditions) == linked["summary"]["compiler_proved"]
                and linked["summary"]["assumed_ffi"] == record[ffi+"_ffi_assumptions"], "Changed " + name)
    return count


def check_lane(out, rc, digest):
    report = read(out / "report.json")
    lane = "rc" if rc else "stable"
    version = SPEC["klang-rc"] if rc else VERSION
    require(report["schema"] == "aster.k.proofs.v1" and report["release_eligible"] is False
            and report["k_sources"] == digest and report["compiler_version"] == version
            and report["lane"] == lane and report["runner_sha256"] == sha(Path(formal.__file__)),
            "Wrong K source, runner or lane")
    require(report["artifacts"] == formal.artifacts(out), "Changed formal artifacts")
    compiler = install(rc=rc)
    project = out / "rc-project" if rc else formal.PROJECT
    require(sha(compiler) == report["compiler_sha256"] and sha(project / "k.lock") == report["project_lock_sha256"]
            and subprocess.check_output([compiler, "--version"], text=True).split()[:2] == ["k", "v" + version],
            "Wrong compiler or project lock")
    if rc:
        with tempfile.TemporaryDirectory() as tmp:
            expected = formal.rc_project(Path(tmp), compiler, version)
            def hashes(base):
                return {p.relative_to(base): sha(p) for folder in ("packages", "apps", "verification")
                        for p in (base / folder).rglob("*.k")}

            require(hashes(expected) == hashes(project), "RC source drift")
            for name in ("k.kcl", "k.lock"):
                require(sha(expected / name) == sha(project / name), "Different RC lock")
    subprocess.run([compiler, "lock", "--locked", "--offline"], cwd=project, check=True)
    states = {key: check_model(out, name, report[key]) for key, name in MODELS.items()}
    policy = check_proof(out, report["proof"], compiler, project, formal.POLICY, formal.LOCK)
    deadline = check_proof(out / "deadline", report["deadline"], compiler, project, formal.DEADLINE, formal.DEADLINE_LOCK)
    return dict(policy=policy, deadline=deadline, states=states,
                contracts={key: report[key]["contracts_sha256"] for key in ("proof", "deadline")})


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("stable_dir", type=Path)
    parser.add_argument("rc_dir", type=Path)
    args = parser.parse_args()
    digest = source_identity()[1]
    stable = check_lane(args.stable_dir.resolve(), False, digest)
    rc = check_lane(args.rc_dir.resolve(), True, digest)
    require(stable == rc and source_identity()[1] == digest, "Source or result changed between lanes")
    print(json.dumps(dict(k_sources=digest, stable=VERSION, rc=SPEC["klang-rc"], proofs_per_lane=stable["policy"] +
                          stable["deadline"], distinct_per_lane=sum(stable["states"].values()),
                          models_per_lane=len(MODELS), release_eligible=False)))


if __name__ == "__main__":
    main()
