# Core workspace observation and terminal regression verification

## Workspace observation

Two Bash deadline tests reproduced against the original Core unit executable.
Both expired while waiting for the tool to return. A workspace snapshot made
separate Git queries for worktree membership and prefix, or fetched the same
prefix again when it needed to inspect hidden index entries. The snapshot now
requests both fields in one `rev-parse` call. Status and hidden-index paths use
the same workspace prefix. A known worktree with an undecodable prefix records
an incomplete observation and stays subject to Git's observation contract.
[Git rev-parse documentation](https://git-scm.com/docs/git-rev-parse)

The change removes one Git invocation from a successful snapshot and from the
ordinary non-Git path. Before-and-after Bash observations each use the shared
prefix. The timeout values are unchanged. The two reproduced failures passed
in the focused run, along with coverage for nested workspaces, ignored roots,
hidden index entries, revision deltas, and incomplete or bounded observations.

The focused run also exercised corrected test fixtures. The process test
preserves the child's exit status and output after early stdin closure, as
required by `75abf7aa1`, and checks that background writers are retired. The
owner-close test observes accepted controls and live run slots while close
waits, then checks forced cleanup and memory ordering. Two cancellation
tests wait for the side-effect-free tool to enter execution before requesting
cancellation. The imported image test checks visible narrative, zero live
tool calls, and the absence of live execution receipts and receipt keys.
The diagnostic history test checks original text and literal tool arguments
alongside the wire-only permission recovery notice. The three parallel task
tests exercise the child fact runner's configured model attempt allowance and
check that the task layer leaves the failed branch failed and successful
siblings untouched.
A background-task fixture now returns a typed terminal provider failure after
a successful read. It checks the committed read result, the failed tracker
status and the absence of published source anchors without waiting through
the child runner's transient retry backoff.

## Executable verification

The host was macOS 27.2 on arm64 with Rust 1.97.1 and Apple Git 2.54.0.
The pinned Studio submodule was initialized. All PTY and ACP integration
fixtures used loopback model endpoints. Both binaries were built using
`cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp`.
The tests used immutable copies through `ASTER_TUI_BIN` and `ASTER_ACP_BIN`,
and verified the pair ID below with `--build-id`.

```text
aster-cli-pair-v1:fdf559de1f036309e187ae7b662d621aa59293a1:aarch64-apple-darwin
```

| Check | Observed result |
| --- | --- |
| Original Core unit executable with the two Bash deadline filters | 2 failed |
| `RUST_MIN_STACK=8388608 cargo test --locked -p aster-core --lib -- <focused filters> --test-threads=2` | 22 passed, including both prior Bash failures |
| Core unit executable with the diagnostic fidelity and three parallel task replay filters | 4 passed in 18.43 seconds |
| `cargo test --locked -p aster-core --lib tools::task::tests::failed_background_task_does_not_persist_source_anchors -- --exact` | 1 passed in 0.14 seconds |
| `RUST_MIN_STACK=8388608 cargo test --locked -p aster-acp --test acp_conformance_stdio --test boundary_e2e --test goal_resilience_e2e --test shipped_tui_e2e --test tui_913_hermetic -- --test-threads=3` | 31 passed across the ACP integration suites and 72 across the TUI suites, 2 ignored |
| `cargo test --locked -p aster-acp --test shipped_tui_e2e -- --ignored --exact goal_setup::goal_setup_deadline_returns_control_and_preserves_the_goal --test-threads=1` | 1 passed in 132.98 seconds using the immutable pair and this test's 120-second deadline |
| `cargo check --locked -p aster-core -p aster-acp -p aster --all-targets` | Passed with warnings |
| `cargo check --locked -p aster-core --features ci-all,deep-live` | Passed with warnings |
| `cargo clippy --locked -p aster-core --all-targets --no-deps` | Passed with existing warnings |
| `cargo fmt --all -- --check`, `rustfmt --edition 2024 --check verification/git_scope.rs verification/acp_frame_limit.rs`, and `git diff --check` | Passed |

The PTY run verified that Minimal retains native terminal history on resize,
Fullscreen keeps the visible content anchor while paging and resizing, and
a failed history-session load can be selected again. It also verified draft
preservation, cursor-report recovery, file export and continued interaction.
The two ignored shipped TUI cases were the deadline check shown separately
above and the live DeepSeek fixture.

The following list contains the libtest filters for the focused Core invocation.

```text
workspace_scope_keeps_git_presence
a_nested_git_workspace_observes_only_its_exact_relative_bytes
an_ignored_nested_workspace
nested_hidden_index_identity_stays_in_workspace_and_detects_preserved_mtime
nested_revision_deltas_exclude_outside_commits_and_keep_inside_relative_paths
git_parsers_bound_paths_and_do_not_accept_overflow_as_complete
a_missed_status
a_status_budget_does_not_diff_a_prefix_or_fail_the_read
an_unchanged_git_worktree_is_a_complete_empty_delta
a_nested_registered_worktree_observation_stays_bounded
sandbox_execution_is_bounded_when_the_backend_ignores_the_timeout
sandbox_outer_timeout_includes_capture_summary_metadata
close_preserves_accepted_controls_and_run_slots_and_drains_memory_before_parent_cancel
early_stdin_close_preserves_exit_status_and_retires_background_writers
test_queued_tool_command_is_cancelled_before_side_effect_completion
session_cancellation_interrupts_host_direct_tool_execution
fact_log_read_image_bytes_reach_the_next_request_and_restored_history
```

## Formal verification

After the combined ACP and PTY run, the pinned dmoka scripts checked the source
anchors and frozen rules, then ran both configured sizes of `CoreSessionAdmission`,
`AcpLoadPublication`, `TuiResumeRetry`, and `TuiSidecarBackpressure`. All eight
TLC runs passed with each action reached and zero states left on the queue.
The Kani check on the ACP production frame arithmetic passed with 5/5 covers.
The model and mutation artifacts are indexed in the preceding [history recovery outcome](../2026-12-11-tui-history-recovery/OUTCOME.md).

The workspace-scope harness calls the production parser with a known true
worktree field followed by every possible suffix of zero through three bytes.
Kani 0.68.0 and CBMC 6.11.0 reported `VERIFIED` with 3/3 covers in 32.9 seconds.
Changing the true case to return false in a temporary copy triggered the
worktree identity assertion in 53.4 seconds.
The frozen rule is [git-scope-rules.md](../../../../verification/git-scope-rules.md).
Its SHA-256 is `6f39d4a3b11283b975b9ff0b6a034a3a9bc066e9ebd5902688222d903affe48b`.
The skill's final escape-hatch audit returned zero findings.

An exploratory proof over arbitrary inputs through 16 bytes returned `VERIFIED`
with 5/5 covers in 565.8 seconds. The corresponding mutation and a repeat with
an in-range length generator hit the 600-second deadline. The retained proof
uses the narrower scope above so both the assertion and its mutation are
practical to replay. A separate native enumeration checked both known flags
followed by all byte strings of lengths zero through three. All 33,686,018
inputs retained their original flag, including 33,685,760 with an unreadable
prefix. The runtime tests cover the Git process and filesystem calls.

To replay the retained check, run the pinned `bmc-run.sh` with the Kani
standalone entry point and the arguments below. Use a scratch copy preserving
the relative paths to `verification/git_scope.rs` and
`crates/code/core/src/porcelain/git_scope.rs` to keep the tool outputs isolated.

```sh
"$BMC_SCRIPTS/bmc-run.sh" "$FORMAL_OUTPUT/git-scope.log" \
  kani --harness bmc_proofs::git_worktree_flag_survives_unreadable_prefix \
  --exact --output-format terse verification/git_scope.rs
```

## Outstanding Core verification

The [previous full Core run](../2026-12-11-tui-history-recovery/OUTCOME.md)
reported 6,183 passes, 25 failures and 35 ignored, with 19 failures recurring
in isolation. Twelve of those passed in the focused runs described above. The
final Core unit executable, run with `RUST_MIN_STACK=8388608` and
`--test-threads=1` on the remaining filters, reproduced all seven below.

| Area | Failed filters |
| --- | --- |
| Tool budget | `explicit_positive_tool_count_still_refuses_the_next_call`, `budget_denial_names_the_forced_stop`, `failed_read_calls_still_exhaust_the_total_tool_budget`, `task_child_run_step_budget_enforced` |
| Recovery | `cutover_after_exact_preparation_cannot_change_the_pinned_recovery_generation`, `combined_unknown_receipt_stays_unknown_without_effect` |
| Automatic delegation | `auto_delegation_mutation_is_not_a_parent_narrative_success` |

The budget fold withdraws tool definitions at the round cap. The Core model
adapter then applies its generic no-tool retry to a typed invocation that
arrived after the cap. The adapter can return a model protocol error before
the scheduler records `budget.denied`. A follow-up needs to carry the actual
budget state to the completion boundary, preserve the denial fact and stop
reason, and verify that an extra invocation neither executes nor requests
confirmation.

## Explicitly not claimed

- The focused observations provide behavior and process-count evidence. A
  workspace latency distribution and system-wide benchmark are outside this run.
- The retained Git proof covers a known true flag and suffixes through three
  bytes. The native enumeration checks both known flags within the same bound.
  Git subprocess and filesystem behavior use the runtime cases above.
- Full Core unit results remain from the prior worktree state.
- The earlier root workspace check stopped in Capture because the installed
  Command Line Tools lack `SwiftUIMacros.StateMacro`. The native PTY evidence
  here covers macOS. Windows, Linux and live provider tests remain separate.
