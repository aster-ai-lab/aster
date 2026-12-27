"""Run the original offline TUI/ACP and desktop service cohorts against one pair."""
import argparse
import json
import os
from pathlib import Path
import subprocess
import sys

from candidate import dump
from contracts import reference
from live_cli import identity
from quality import HISTORICAL, original_cases, require
from toolchain import ROOT, EXE, sha

GROUPS = {
    "extra": "account_model_tui_e2e cursor_account_tui_e2e tui_mouse_scroll_recovery_e2e "
             "transport_resilience_e2e session_lock_recovery_e2e unattended_resilience_e2e "
             "account_import_opt_in_stdio codex_account_stdio",
    "extended": "memory_management retrieval_qualification_stdio goal_resilience_e2e unattended_e2e "
                "v912_seam boundary_e2e",
    "main": "protocol_commands_stdio acp_conformance_stdio startup_error local_model_responses_stdio "
            "client_fs_stdio confirmation_timeout_stdio_e2e approval_rules_stdio workspace_layer_trust_stdio "
            "plugin_workspace_stdio memory_canonical_stdio towork_identity_and_ask_user_cap_stdio "
            "tui_913_hermetic shipped_tui_e2e",
}
GOAL = "goal_setup::goal_setup_deadline_returns_control_and_preserves_the_goal"
SERVICES = ("models", "office", "interaction")
DRIVER = HISTORICAL/"desktop.py"
CONTRACTS = Path(__file__).with_name("contracts.py")


def inputs(pair):
    fixtures = ROOT/"docs/evidence/desktop"
    files = [Path(__file__), CONTRACTS, DRIVER, *(fixtures/name for name in (
        "2026-12-23-e2e-models/browser.py", "2026-12-23-e2e-office/office_e2e.py",
        "2026-12-23-cross-client-forms/run.py", "2026-12-24-issue-e2e/mcp.py",
        "2026-12-23-e2e-interaction/run.py", "2026-12-24-issue-e2e/service.mjs",
        "2026-12-23-412-client/client.mjs"))]
    for app in ("desktop", "work"):
        base = ROOT/"apps"/app
        files.append(base/"target/debug"/("aster-client"+EXE))
        web = base/"apps/web/dist"
        require((web/"index.html").is_file(), "missing web build")
        files.extend(p for p in web.rglob("*") if p.is_file())
    return dict(pair=identity(pair/("aster"+EXE)), release_eligible=False,
                files={p.relative_to(ROOT).as_posix(): sha(p) for p in files})


def evidence(out):
    paths = [out/"goal.log", *(out/g/"report.json" for g in GROUPS)]
    for group in SERVICES:
        paths.append(out/(group+".tsv"))
        paths.extend((out/group).glob("*.log"))
    return {p.relative_to(out).as_posix(): sha(p) for p in paths}


def run(pair, out, anchor):
    names = [name for group in GROUPS.values() for name in group.split()]
    expected = {r["id"].split("/")[0] for r in original_cases()} - {"desktop", "work"}
    require(set(names) == expected and len(names) == len(expected), "suite inventory mismatch")
    before = inputs(pair)
    out.mkdir()
    acp, client = pair/("aster-acp"+EXE), pair/("aster"+EXE)
    status = {}
    for group, suites in GROUPS.items():
        result = subprocess.run([sys.executable, CONTRACTS, "--anchor", anchor, "--arm", "B", acp,
            "--arm-client", "B", client, "--output", out/group, "--timeout", "1200", *suites.split()],
            cwd=ROOT)
        status[group] = result.returncode
        require(result.returncode in (0, 1) and (out/group/"report.json").is_file(), "contract harness failed")
    harness = out/"main/B"/("shipped_tui_e2e"+EXE)
    record = json.loads((out/"main/report.json").read_bytes())["arms"]["B"]["suites"]["shipped_tui_e2e"]
    require(sha(harness) == record["harness_sha256"], "isolated goal harness drift")
    with (out/"goal.log").open("xb") as log:
        status["goal"] = subprocess.run([harness, "--ignored", "--exact", GOAL], cwd=ROOT, stdout=log,
            stderr=subprocess.STDOUT, env=dict(os.environ, ASTER_ACP_BIN=str(acp), ASTER_TUI_BIN=str(client)),
            timeout=1200).returncode
    for group in SERVICES:
        with (out/(group+".tsv")).open("xb") as table:
            # Both clients start new sessions in YOLO. Keep the original MCP
            # round trip and receipt assertions without injecting a manual click.
            status[group] = subprocess.run([sys.executable, "-Bu", DRIVER, out/group, acp, group],
                cwd=ROOT, stdout=table, env=dict(os.environ, TEST_CONFIRM="0")).returncode
    require(before == inputs(pair), "history inputs changed during run")
    dump(out/"history.json", dict(inputs=before, codes=status, logs=evidence(out), release_eligible=False))
    print(status, flush=True)
    require(not any(status.values()), "historical suite failed")


def audit(pair, out):
    record = json.loads((out/"history.json").read_bytes())
    require(record == dict(inputs=inputs(pair), codes=dict.fromkeys([*GROUPS, "goal", *SERVICES], 0),
                           logs=evidence(out), release_eligible=False), "failed or stale historical evidence")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pair", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--anchor", type=Path)
    args = parser.parse_args()
    out = args.out.resolve()
    require(out.is_relative_to(ROOT/"target"), "expected output under target")
    run(args.pair.resolve(strict=True), out, args.anchor or reference())
