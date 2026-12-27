"""Verify the production ACP guards in the isolated K/KTUI candidate graph."""
import argparse
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

import formal
from candidate import dump, output, source_identity
from formal_audit import check_report, require
from ktui_source import SHA256
from toolchain import CONFIG, ROOT, SPEC, TARGET, VERSION, install, sha

POLICY = Path("packages/aster_acp_client/policy.k")
LOCK = Path("verification/tui/policy.lock")
ENTRY = Path("apps/aster/main.k")
OPTIONS = ["--json", "--no-cache", "--solver", "builtin", "--locked", "--offline"]


def retarget(project, compiler, version):
    # K checks only the numeric version in k.kcl. The binary pin includes the RC suffix.
    manifest = project / "k.kcl"
    text = manifest.read_text("utf-8")
    pin = f'toolchain {{ version = "{VERSION}" }}'
    require(text.count(pin) == 1, "Expected one stable K pin")
    manifest.write_bytes(text.replace(pin, pin.replace(VERSION, version.split("-")[0])).encode("utf-8"))
    lock = project / "k.lock"
    stable = lock.read_text("utf-8").splitlines()
    subprocess.run([compiler, "lock", "--offline"], cwd=project, check=True)
    candidate = lock.read_text("utf-8").splitlines()
    require(stable[0] == candidate[0] and stable[1].rsplit("\t", 1)[0] == candidate[1].rsplit("\t", 1)[0]
            and stable[2:-1] == candidate[2:-1], "RC changed the locked KTUI dependency graph")


def check_proofs(project, native, cross, linked):
    expected = formal.clauses(native)
    count = len(expected)
    require(len({(fn, clause) for fn, clause, _, _ in expected}) == count, "Duplicate TUI obligation")
    for report in (native, cross, linked):
        check_report(report, count, native=report is native, linked=report is linked)
        require(report["summary"]["compiler_proved"] == 0 and formal.clauses(report) == expected,
                "TUI obligations differ by solver or main entry")
        for fn in report["functions"]:
            require(fn["name"].startswith("tuipolicy::") and fn["obligations"]
                    and (project / fn["file"]).resolve() == project / POLICY, "Unexpected TUI proof source")
            require(all(o["solver"] == report["solver"] and o["cached"] is False for o in fn["obligations"]),
                    "Unexpected solver or cached TUI result")
    require(cross["summary"]["smt2_emitted"] == count, "Missing TUI SMT export")
    return count


# Each isolated mutation must violate exactly the intended frozen clause.
MUTATIONS = {
    "can_select": ("current", b"return has_id && same_id &&", b"return has_id &&"),
    "input_wait": ("yield_batch", b"if used <= 0 || used >= 5000", b"if used <= 0 || used > 5000"),
    "multiline_input": ("literal_lines", b"return crlf || (keys >= 3", b"return crlf || (keys > 3"),
    "mode_allowed": ("bypass_pin", b"(mode == 3 && bypass_enabled)", b"(mode == 3 && auto_enabled)"),
    "setting_reply": ("exact_control", b"pending <= issued && received == pending;",
                      b"pending <= issued && received >= pending;"),
    "form_reply": ("same_request", b"active && pending && has_id && matches;",
                   b"active && pending && has_id;"),
    "form_step": ("at_end", b"return if wrap { 0 } else { position };",
                  b"return if wrap { 1 } else { position };"),
    "confirmation_remaining": ("running", b"return timeout - elapsed;", b"return timeout;"),
    "confirmation_expiry": ("correlated_tool", b"request_matches && has_tool && tool_matches;",
                            b"request_matches && has_tool;"),
    "resume_work": ("no_active_or_uncertain_work", b"requested && !running && !unresolved && !stopping && attempts",
                    b"requested && !running && !stopping && attempts"),
}


def negative_control(compiler, project, out, count, name):
    clause, guard, replacement = MUTATIONS[name]
    source = (project / POLICY).read_bytes()
    require(source.count(guard) == 1, f"Missing or ambiguous {name} guard")
    mutant = LOCK.with_name("mutant.k")
    (project / mutant).write_bytes(source.replace(guard, replacement))
    run = subprocess.run([compiler, "verify", mutant, *OPTIONS, "--cross-check", "--check-freeze", LOCK],
                         cwd=project, capture_output=True, timeout=300)
    data = json.loads(run.stdout)
    dump(out / f"mutant-{name}.json", data)
    totals = data["summary"]
    failures = [(fn["name"], o["clause"]) for fn in data["functions"] for o in fn["obligations"]
                if o["tier"] == "Counterexample"]
    require(run.returncode == 1 and data["ok"] is False and totals["freeze_ok"] is True
            and not data["escape_hatches"] and totals["cross_checked"] == count and not totals["cross_disagreements"]
            and totals["smt_verified"] == count - 1 and totals["counterexamples"] == 1
            and failures == [("tuipolicy::" + name, clause)], f"Unexpected {name} mutation result")
    return dict(source_sha256=sha(project / mutant), counterexamples=1, function=failures[0][0], clause=failures[0][1])


def prove(compiler, project, out, z3):
    def verify(name, entry, *options):
        data = formal.check_json([compiler, "verify", entry, *options], project=project, timeout=1200,
                                 failure=out / ("failed-" + name))
        dump(out / name, data)
        return data

    proof, smt = out / "proof.cert", out / "smt"
    frozen = [*OPTIONS, "--check-freeze", LOCK]
    native = verify("builtin.json", POLICY, *frozen)
    cross = verify("k-proof.json", POLICY, *frozen, "--cross-check", "--emit-smt2", smt, "--proof-cert", proof)
    cert = verify("certificate.json", POLICY, "--json", "--locked", "--offline", "--verify-cert", proof)
    require(cert["cert_verified"] is True and cert["contracts_sha256"] == sha(project / LOCK),
            "Certificate does not match frozen TUI contracts")
    # The entry also imports native terminal and OS calls. Account for their
    # assumptions separately from the zero-FFI, frozen module.
    linked = verify("linked.json", ENTRY, *OPTIONS, "--only", "tuipolicy::", "--cross-check")
    count = check_proofs(project, native, cross, linked)
    replay = formal.replay_smt(z3, smt, count)
    dump(out / "z3.json", replay)
    return dict(summary=cross["summary"], builtin=native["summary"], linked=linked["summary"],
                predicates=len(native["functions"]), independent_z3=len(replay),
                application_ffi_assumptions=linked["summary"]["assumed_ffi"],
                z3_version=output(z3, "--version"), z3_sha256=sha(Path(z3)),
                contracts_sha256=cert["contracts_sha256"], certificate_sha256=cert["certificate_sha256"],
                source_sha256=sha(project / POLICY), lock_sha256=sha(project / LOCK),
                entry_sha256=sha(project / ENTRY),
                negative_controls={name: negative_control(compiler, project, out, count, name) for name in MUTATIONS})


def run(out, rc):
    from tui_pair import PAGER_ASSETS, prepare

    z3 = shutil.which("z3")
    require(z3, "z3 is required for independent TUI verification")
    out.mkdir(parents=True)
    stable = install()
    version = SPEC["klang-rc"] if rc else VERSION
    compiler = install(rc=True) if rc else stable
    require(output(compiler, "--version").split()[:2] == ["k", "v" + version], "Unexpected K compiler")
    sources, digest = source_identity()
    for path in (*PAGER_ASSETS, "k/packages/aster_js/.gitignore", "k/" + LOCK.as_posix()):
        sources[path] = sha(ROOT / path)
    inputs = [Path(__file__), Path(formal.__file__), CONFIG / f"klang-v{version}.sha256", compiler, Path(z3)]
    pins = {path: sha(path) for path in inputs}
    with tempfile.TemporaryDirectory(dir=out) as tmp:
        project = Path(tmp) / "k"
        client_lock = prepare(project, stable, sources)
        if rc:
            retarget(project, compiler, version)
        subprocess.run([compiler, "lock", "--offline", "--locked"], cwd=project, check=True)
        project_lock = sha(project / "k.lock")
        proof = prove(compiler, project, out, z3)
        subprocess.run([compiler, "lock", "--offline", "--locked"], cwd=project, check=True)
        require(sha(project / "k.lock") == project_lock and source_identity()[1] == digest
                and all(sha(ROOT / path) == pin for path, pin in sources.items())
                and all(sha(path) == pin for path, pin in pins.items()), "TUI proof inputs changed")
    artifacts = {p.relative_to(out).as_posix(): sha(p) for p in sorted(out.rglob("*")) if p.is_file()}
    report = dict(schema="aster.k.tui-proof.v1", lane="rc" if rc else "stable", target=TARGET,
                  k_digest=digest, ktui_sha256=SHA256, client_lock_sha256=client_lock,
                  project_lock_sha256=project_lock, compiler_version=version, compiler_sha256=sha(compiler),
                  runner_sha256=sha(Path(__file__)), artifacts=artifacts, release_eligible=False, **proof)
    dump(out / "report.json", report)
    print(report["lane"], report["independent_z3"], "TUI obligations verified and replayed,",
          report["application_ffi_assumptions"], "application FFI assumptions")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, required=True, help="New directory for proof evidence")
    parser.add_argument("--rc", action="store_true", help="Use the pinned K prerelease")
    args = parser.parse_args()
    if sys.version_info < (3, 11):
        require(shutil.which("uv"), "K builds require Python 3.11+")
        python = output("uv", "python", "find", "--offline", ">=3.11")
        sys.exit(subprocess.call([python, *sys.argv]))
    run(args.out.resolve(), args.rc)
