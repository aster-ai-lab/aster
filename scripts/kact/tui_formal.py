"""Verify the K pair at both pinned compiler versions and check its bounded state models."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import json
from pathlib import Path
import subprocess
import sys

from candidate import dump, source_identity
from live_cli import require
from toolchain import ROOT, TARGET, sha
from tui_matrix import validate_pair
from tui_proof import MUTATIONS
import tui_state


def check_client(proofs, state, digest, lock, anchor):
    require(set(proofs) == {"stable", "rc"}, "Missing proof lane")
    for lane, report in proofs.items():
        require(report["lane"] == lane and report["k_digest"] == digest
                and report["client_lock_sha256"] == lock, "Different client build inputs")
        count = report["independent_z3"]
        require(count > 0 and count == report["summary"]["smt_verified"]
                and report["summary"]["assumed_ffi"] == 0
                and set(report["negative_controls"]) == set(MUTATIONS), "Unverified TUI obligations")
        for name, record in report["negative_controls"].items():
            require(record["counterexamples"] == 1 and record["function"] == "tuipolicy::" + name
                    and record["clause"] == MUTATIONS[name][0], "Unexpected TUI counterexample")
    for field in ("contracts_sha256", "source_sha256", "lock_sha256", "independent_z3", "ktui_sha256"):
        require(proofs["stable"][field] == proofs["rc"][field], "TUI contract drift")
    require(state["passed"] is True and state["k"]["k_digest"] == digest
            and state["k"]["lock_sha256"] == lock and state["rust_editor"]["anchor_sha256"] == anchor,
            "Unmatched state probe")
    require(state["routing"]["binary_sha256"] == state["k"]["binary_sha256"],
            "Routing replay used a different K probe")
    for record in (state["k"], state["rust_editor"], state["routing"]):
        require(record["matched"] == record["prefixes"] > 0 and record["mismatch_count"] == 0,
                "Incomplete state refinement")
    return dict(obligations_per_lane=count, bounded_models=len(state["models"]),
                k_prefixes=state["k"]["matched"], rust_editor_prefixes=state["rust_editor"]["matched"],
                routing_prefixes=state["routing"]["matched"],
                entry_ffi_assumptions={key: value["application_ffi_assumptions"] for key, value in proofs.items()})


def execute(out, name, script, *args):
    with (out / (name + ".log")).open("xb") as log:
        subprocess.run([sys.executable, "-B", Path(__file__).with_name(script + ".py"), *args],
                       cwd=ROOT, check=True, stdout=log, stderr=subprocess.STDOUT)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("out", "anchor", "candidate"):
        parser.add_argument("--" + name, type=Path, required=True)
    args = parser.parse_args()
    out = args.out.resolve()
    out.mkdir(parents=True)
    with ThreadPoolExecutor(max_workers=2) as pool:
        jobs = [pool.submit(execute, out, lane, "formal", "--output", out / lane, *flags)
                for lane, flags in (("stable", []), ("rc", ["--rc"]))]
        for lane, flags in (("stable", []), ("rc", ["--rc"])):
            execute(out, "tui-" + lane, "tui_proof", "--out", out / ("tui-" + lane), *flags)
        execute(out, "backend-state", "formal_state", "--output", out / "backend-state")
        execute(out, "tui-state", "tui_state", "--out", out / "tui-state", "--anchor", args.anchor)
        for job in jobs:
            job.result()
    execute(out, "audit", "formal_audit", out / "stable", out / "rc")
    summarize(out, args.candidate, args.anchor)


def summarize(out, candidate, anchor):
    result = assess(out, candidate, anchor)
    dump(out / "report.json", result)
    print(json.dumps(result))


def assess(out, candidate, anchor):
    pair = candidate.resolve(strict=True).parent
    manifest = pair / "cli-input.json"
    sources, digest = source_identity()
    receipt, _ = validate_pair(TARGET, pair, sources, digest)
    inputs = json.loads(manifest.read_bytes())
    require(candidate.samefile(pair / "bin") and inputs["client_lock_sha256"] == sha(pair / "client.lock"),
            "Stale formal verification target")
    reports = {name: out / name / "report.json"
               for name in ("stable", "rc", "tui-stable", "tui-rc", "backend-state", "tui-state")}
    docs = {name: json.loads(path.read_bytes()) for name, path in reports.items()}
    proofs = {name: docs["tui-" + name] for name in ("stable", "rc")}
    for lane, report in proofs.items():
        require(report["artifacts"] and all(sha(out / ("tui-" + lane) / name) == pin
                for name, pin in report["artifacts"].items()), "Changed client proof artifact")
    state = docs["tui-state"]
    require(set(state["models"]) == {*tui_state.MODELS, tui_state.MODEL, tui_state.ROUTING}
            and state["mutation"]["exit_code"] == 12 and state["mutation"]["violated"] == "NoDuplication"
            and state["mutation"]["counterexample"] and state["projection"]["bound"] == tui_state.BOUND,
            "Unverified TUI model or negative control")
    routing = state["routing"]
    control = state["routing_mutation"]
    require(control["exit_code"] == 12 and control["violated"] == "NoCrossDelivery"
            and control["counterexample"] in {"HNCHR", "HNCQR", "QNCHR", "QNCQR"}
            and routing["model"] == tui_state.ROUTING and routing["keys"] == tui_state.ROUTE_KEYS
            and routing["fields"] == list(tui_state.ROUTE_FIELDS) and routing["bound"] == tui_state.BOUND
            and routing["prefixes"] == state["models"][tui_state.ROUTING]["distinct"],
            "Unverified agent routing projection or negative control")
    for name, model in state["models"].items():
        folder = tui_state.VERIFY if name in (tui_state.MODEL, tui_state.ROUTING) else tui_state.LEGACY
        require(model["tla_sha256"] == sha(folder / (name + ".tla"))
                and model["cfg_sha256"] == sha(folder / (name + ".cfg")) and model["distinct"] > 0,
                "Changed TUI model")
    for key, alphabet in (("k", tui_state.KEYS), ("rust_editor", tui_state.EDITOR),
                          ("routing", tui_state.ROUTE_KEYS)):
        expected = sum(len(alphabet) ** n for n in range(tui_state.BOUND + 1))
        require(state[key]["prefixes"] == expected, "Incomplete input language")
    client = check_client(proofs, state, digest, inputs["client_lock_sha256"], sha(anchor))
    # The compiler and dependency resolver print diagnostics before the audit JSON.
    backend = json.loads((out / "audit.log").read_bytes().splitlines()[-1])
    require(backend["k_sources"] == docs["backend-state"]["k_sources"] == digest
            and backend["proofs_per_lane"] > 0, "Stale backend proofs")
    result = dict(schema="aster.k.tui-formal.v1", passed=True, release_eligible=False, build_id=receipt["build_id"],
                  reports={name: sha(path) for name, path in reports.items()}, backend=backend,
                  backend_state_distinct=docs["backend-state"]["distinct"], client=client)
    return result


if __name__ == "__main__":
    main()
