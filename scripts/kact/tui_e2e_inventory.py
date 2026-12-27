"""Reviewed Cargo integration targets and libtest exceptions for the fixed replay."""
import json
import subprocess
from pathlib import Path

from live_cli import require
from quality_history import GOAL, GROUPS
from toolchain import ROOT, SYSTEM, TARGET

CLI = ROOT / "apps/aster"
ACP = ROOT / "crates/code/acp"
LIVE = "tui_913_real_llm"
CLI_FIXED = "cli_completions cli_mcp cli_p0 cli_update env_manager tui_one_agent workspace windows_stack".split() + [LIVE]
ACP_SUITES = [name for group in GROUPS.values() for name in group.split()]
# Mixed targets include ordinary offline Rust tests via #[path] modules.
EXTRA = ("consumer_deny shell_bypass_learning deloop_generalization_real_llm deloop_real_llm "
         "long_horizon_contracts long_horizon_preflight long_horizon_real_llm "
         "long_horizon_fresh_goal_real_llm long_horizon_rust_stdio").split()
SEPARATE = {
    "approval_learning_probe": "provider",
    "aster_tui_live_e2e": "provider",
    "cursor_native_tools_live": "cursor-account",
    "full_index_rebuild": "resource-intensive",
    "goal_flow_probe": "provider",
    "live_interactive_dialogue_real_llm": "provider",
    "live_real_llm_acp_eval": "provider",
    "live_shared_prompt_real_llm": "deepseek-account",
    "live_tui_prompt": "provider",
    "perf_probe": "provider",
    "reasoning_live": "account-profile",
    "release_smoke": "provider",
}

UNIX = ("account_import_opt_in_stdio acp_conformance_stdio deloop_generalization_real_llm deloop_real_llm "
        "long_horizon_real_llm plugin_workspace_stdio protocol_commands_stdio session_lock_recovery_e2e "
        "shipped_tui_e2e transport_resilience_e2e tui_mouse_scroll_recovery_e2e workspace_layer_trust_stdio").split()
MAC_ARM = ("long_horizon_fresh_goal_real_llm", "long_horizon_rust_stdio")
PLATFORM = set(UNIX if SYSTEM == "win32" else ["windows_stack"])
if TARGET != "darwin-arm64":
    PLATFORM.update(MAC_ARM)
CLI_SUITES = [name for name in CLI_FIXED if name not in PLATFORM]
SUITES = CLI_SUITES + [name for name in ACP_SUITES + EXTRA if name not in PLATFORM]

GUEST = {
    "fixture::tests::guest_oracle_accepts_additional_legitimate_module_tests": "compiler-vm",
    "fixture::tests::guest_oracle_rejects_baseline_current_wrong_bytes_and_protected_changes": "retired-oci",
    "fixture::tests::retained_rust_delivery_passes_the_strengthened_guest_oracle": "archived-delivery",
} if TARGET == "darwin-arm64" else {}
FIXTURE = {**GUEST, "native_fixture::tests::export_native_file_workflow_fixture": "fixture-export"}
KIMI = {
    "real_llm_tui_cli_model_outranks_workspace_default_model",
    "real_llm_tui_long_task_repairs_and_quotes_the_check",
    "real_llm_tui_turns_fix_the_diagnosed_bug",
    "real_llm_tui_v951_turns_fix_the_diagnosed_bug",
}
if SYSTEM == "darwin":
    KIMI.update({
        "real_llm_tui_turn_shows_assistant_text",
        "tui_capabilities::real_llm_tui_code_symbols_uses_the_language_service",
        "tui_capabilities::real_llm_tui_plan_update_reaches_the_current_tool",
        "tui_capabilities::real_llm_tui_program_reads_and_refuses_an_unlisted_write",
        "tui_capabilities::real_llm_tui_skill_returns_its_unprompted_body",
        "tui_capabilities::real_llm_tui_task_child_reads_the_source",
        "tui_capabilities::real_llm_tui_web_fetch_returns_bounded_public_content",
        "tui_capabilities::real_llm_tui_web_search_returns_actual_candidates",
        "tui_read::real_llm_tui_tl01_01_reads_random_utf8_with_source",
        "tui_read::real_llm_tui_tl01_02_respects_range_without_suffix_leak",
        "tui_read::real_llm_tui_tl01_03_preserves_batch_member_errors",
        "tui_read::real_llm_tui_tl01_04_file_errors_remain_bounded_and_recoverable",
        "tui_read::real_llm_tui_tl01_05_refuses_outside_and_symlink_reads",
        "tui_read::real_llm_tui_v951_tl01_04_file_errors_remain_bounded_and_recoverable",
        "tui_recovery::real_llm_tui_cancel_active_shell_and_recover",
        "tui_recovery::real_llm_tui_ksandbox_bash_does_not_poison_the_next_turn",
        "tui_recovery::real_llm_tui_ten_turn_ksandbox_recovery_stays_usable",
    })
IGNORED = {
    LIVE: dict.fromkeys(sorted(KIMI), "required-kimi"),
    "env_manager": {
        "project_shim_installs_its_missing_declared_version_from_the_real_backend": "uv-download",
    } if SYSTEM != "win32" else {},
    "cursor_account_tui_e2e": {
        "live_cursor_tools_read_write_and_verify_actual_workspace_bytes": "cursor-account",
        "live_native_tui_auto_and_composer_return_assistant_text": "cursor-account",
        "live_tui_turn_returns_assistant_text": "cursor-account",
    },
    "shipped_tui_e2e": {GOAL: "required-isolated", "shipped_bound_goal_real_llm": "deepseek-account"},
    "v912_seam": {"v912_remember_before_stream_close": "retired-raw-input"},
    "deloop_generalization_real_llm": {"opaque_selected_records_survive_a_real_long_run": "provider"},
    "deloop_real_llm": {
        "changing_external_batches_capacity_diagnostic_with_8192_output": "provider",
        "changing_external_batches_context_diagnostic_with_32768_context": "provider",
        "changing_external_batches_survive_compaction_in_one_real_acp_run": "provider",
    },
    "long_horizon_contracts": FIXTURE,
    "long_horizon_preflight": {
        "inspect_live_acl_without_activating_user_state": "trusted-acl",
        "inspect_native_stream_usage_without_exporting_response_text": "provider",
        "selected_real_provider_health_without_account_or_session_activation": "provider",
    },
    "long_horizon_real_llm": {
        **FIXTURE,
        "real_acp_startup_timing_without_model_requests": "trusted-acl",
        "real_native_file_workflow_multiple_user_turns": "provider",
    },
    "long_horizon_fresh_goal_real_llm": {
        **GUEST,
        "glm_fresh_staged_goal_repairs_rust_and_survives_new_acp_process": "provider",
    },
    "long_horizon_rust_stdio": {
        **GUEST,
        "masked_verification_is_repaired_with_the_admitted_exact_command": "compiler-vm",
        "scripted_rust_multifile_repair_binds_real_vm_verification": "compiler-vm",
        "scripted_staged_goal_accepts_current_verified_stages": "compiler-vm",
        "tool_result_hint_repairs_with_the_admitted_exact_command": "compiler-vm",
    },
}
if TARGET == "darwin-arm64":
    IGNORED["long_horizon_real_llm"].update({
        "glm_staged_goal_repairs_rust_and_survives_new_acp_process": "provider",
        "real_rust_multifile_repair_binds_current_tests_and_independent_guest_oracle": "provider",
    })


# Each optional account exercise needs a complete offline equivalent. None
# marks the dedicated end-to-end replay, in addition to ordinary suite assertions.
COMPOSER = ("cursor_account_tui_e2e", "picker_shows_the_cursor_account_and_a_turn_returns_stub_text")
REPLAYS = {
    "live_tui_turn_returns_assistant_text": {
        "host-opt-in": ("account_import_opt_in_stdio", "the_host_opt_in_imports_only_the_named_sources"),
        "picker-and-reply": COMPOSER,
        "Turn with the model selected from the Cursor account": None,
    },
    "live_native_tui_auto_and_composer_return_assistant_text": {
        "composer-ask": COMPOSER,
        "Native MCP turns with both Auto and Composer 2.5": None,
    },
    "live_cursor_tools_read_write_and_verify_actual_workspace_bytes": {
        "acp-read": ("local_model_responses_stdio",
                     "local_responses_model_completes_a_real_acp_tool_round_with_gateway_identity"),
        "approved-write": ("shipped_tui_e2e", "shipped_tui_launch_resume_and_visible_commands"),
        "Cursor read then write with ordered tool events and exact output bytes": None,
    },
    "shipped_bound_goal_real_llm": {
        "deepseek-default": ("startup_error", "first_run_template_is_loaded_before_opening_a_session"),
        "deepseek-catalog": ("local_model_responses_stdio",
                             "desktop_catalog_never_falls_back_to_unconfigured_default_model"),
        "task-binding": ("unattended_e2e", "a_goal_launch_runs_the_first_attempt_as_the_bound_task_slice"),
        "goal-recovery": ("shipped_tui_e2e",
                          "goal_setup::goal_setup_reports_progress_and_resumes_after_cancellation"),
        "Bind the seeded DeepSeek session, resume, check report.txt, reopen without rerun and clear": None,
    },
}


def replay_coverage(records, verified=None):
    optional = {case for cases in IGNORED.values() for case, kind in cases.items()
                if kind in {"cursor-account", "deepseek-account"}}
    require(set(REPLAYS) == optional, "Missing offline account replay")
    result = {}
    for live, checks in REPLAYS.items():
        missing, observations = [], {}
        for step, test in checks.items():
            if test is None:
                if not verified or verified.get(live) is not True:
                    missing.append(step)
                continue
            suite, case = test
            cases = {arm: records.get(arm, {}).get(suite, {}).get("cases", {}).get(case) for arm in "AB"}
            observations[step] = dict(suite=suite, case=case, arms=cases)
        passed = bool(observations) and not missing and all(
            row["arms"] == {"A": "ok", "B": "ok"} for row in observations.values())
        result[live] = dict(observed=observations, missing=missing, passed=passed)
    return result


def inventory():
    result = subprocess.run(["cargo", "metadata", "--locked", "--offline", "--format-version=1", "--no-deps"],
                            stdout=subprocess.PIPE, cwd=ROOT)
    require(result.returncode == 0, "Cannot discover Cargo integration targets")
    observed = [(t["name"], Path(t["src_path"]).relative_to(ROOT).as_posix())
                for package in json.loads(result.stdout)["packages"] if package["name"] in {"aster", "aster-acp"}
                for t in package["targets"] if "test" in t["kind"]]
    return classify(observed)


def classify(observed):
    expected = []
    for name in SUITES + sorted(PLATFORM) + list(SEPARATE):
        base = CLI if name in CLI_FIXED else ACP
        expected.append((name, (base / "tests" / (name + ".rs")).relative_to(ROOT).as_posix()))
    require(sorted(observed) == sorted(expected), f"Unreviewed Cargo test inventory: {set(observed) ^ set(expected)}")
    return {name: dict(source=source, group=SEPARATE.get(name, "platform" if name in PLATFORM else "fixed"),
                       ignored=IGNORED.get(name, {})) for name, source in expected}
