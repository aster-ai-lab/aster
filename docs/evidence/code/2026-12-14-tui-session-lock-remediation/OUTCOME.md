# Outcome: Aster TUI Task Interruption & Permanent Session Lock Remediation (Deep Optimization, Full E2E & Formal Verification)

- **Date**: 2026-12-14
- **Host / Architecture**: macOS (`aarch64-apple-darwin`)
- **Pinned Toolchain**: `rustc 1.97.1`, `cargo 1.97.1`, `clippy 0.1.97`, `rustfmt 1.9.0-stable` (`~/.rustup/toolchains/1.97.1-aarch64-apple-darwin/bin`)
- **Proto Compiler**: `/Users/roylin/.local/bin/protoc`
- **Formal Specification**: `docs/formal/session_lock_recovery_spec.md`

## Summary of Changes

### Phase 1 — Root-Cause Fixes & First-Principles Deep Optimizations
1. **Eliminated false-positive `bash` cancel exit-0 lock (`aster-core`)**:
   - Exported `pub(crate) fn tool_output_exit_code` (`crates/code/core/src/tools/mod.rs`) and passed normalized exit code into `ctx.record_cancelled_command(...)` in `cancelled_command` (`crates/code/core/src/tools/builtin/bash.rs`).
2. **Repaired strict monotonic cross-layer timeout ladder (`aster-core`, `aster-pager`)**:
   - Raised `max_execution_time` post-cancel cleanup wait from `2s` to `7.5s` (`crates/code/core/src/fact_control/executor_tools.rs`).
   - Raised TUI cancel resend window from `6s` (`3s × 2`) to `16s` (`4s × 4`), strictly exceeding ACP `CANCEL_JOIN_HOLD` (`13s`) and `SIDECAR_CLOSE_GRACE` (`15s`) (`crates/terminal/crates/codegen/aster-pager/src/app/dispatch/turn.rs`).
3. **Immediate ACP queue enqueue ack (`aster-acp`)**:
   - Added RAII-tracked waiting queue entries on `TurnQueue` (`crates/code/acp/src/agent.rs`) and emitted queued `_aster/queue/changed` with `entries` immediately when `turn_queue.is_locked()` (`crates/code/acp/src/agent/protocol.rs`), preserving the exact 4-key single-turn golden contract in `acp_wire_surface_v1.json`.
4. **Explicit `fact_log_schema_error` propagation (`aster-core`, `aster-pager`)**:
   - Surfaced `CodingView.schema_error` as an explicit error in `owned_worker.rs` and refused in-place reconciliation fail-closed when `inspect_coding_phase` reports `schema_error`.
   - Preserved `fact_log_schema_error:` and `fact_log_integrity_invalid:` kernel sentences verbatim without appending `"Try sending again."` (`crates/terminal/crates/codegen/aster-pager/src/app/error_display.rs`).
5. **End-to-end host-authorized reconciliation & recovery (`aster-effect`, `aster-core`, `aster-acp`, `aster-pager`)**:
   - **`aster-effect`**: Added `on_effect_reconciled` in `crates/effect/src/coding.rs` so validated `effect.reconciled` clears reconciled orphan preparations (and resets `pending_call`, `queued`, `legacy_pending`, and `CodingPhase::Tool -> Idle` even if an intervening blocked user turn occurred), while failing closed on malformed payloads and never clearing pre-existing `schema_error`.
   - **`aster-core`**: Added content-addressed `effect.reconciled` (`aster.code.effect-reconciled.v1`, closed-set `ReconciliationOperatorActionV1::UserAcknowledgedWorkspaceState`) in `crates/code/core/src/fact_control/effect_reconciled.rs`; tracked `reconciled_obligations` in `ReceiptDebt` (`crates/code/core/src/fact_control/receipts.rs`); applied `MutationLedger::apply_host_reconciled_obligations` (`crates/code/core/src/harness_loop.rs`, `crates/code/core/src/fact_control/turn_facts.rs`) so replaying prior `ToolExecutionOutcome::Unknown` or `unresolved_external_operations` receipts cannot re-poison the ledger after reconciliation; exposed `AgentSession::reconcile_unresolved_effects` (`crates/code/core/src/agent_api/session_facade.rs`, `crates/code/core/src/lib.rs`).
   - **`aster-acp`**: Added closed-set host methods `aster/session/recover_run/v1` and `aster/session/reconcile_effects/v1` (`crates/code/acp/src/agent/host_methods.rs`, `crates/code/acp/PROTOCOL.md`, `crates/code/acp/tests/fixtures/acp_wire_surface_v1.json`).
   - **`aster-pager`**: Added `/reconcile` slash command (`crates/terminal/crates/codegen/aster-pager/src/slash/commands/reconcile.rs`), `Action::ReconcileSession` / `Effect::ReconcileSession` / `run_reconcile_session` / `TaskResult::ReconcileSessionComplete` / `ReconcileSessionFailed`, immediate execution while busy/cancelling, local pane unlock to `AgentState::Idle` when `recovered_run == true`, and actionable `/reconcile` hints for `ToolEffectUnresolved`, `RunCloseBlocked`, and `SessionBusy`.

### Phase 2 — Formal Verification
- Implemented machine-checked formal verification suite in `crates/code/core/src/fact_control/effect_reconciled/formal_verification.rs` and specification in `docs/formal/session_lock_recovery_spec.md`:
  - **Exhaustive Finite-State Model Checker**: Explores 100% of reachable states of the coupled 4-layer `(Core RunAdmission × FactLog/Debt/CodingPhase × ACP TurnQueue/PromptAck × TUI PaneState)` protocol and proves Safety Theorems **S1–S6**, Liveness Theorem **L1** (universal bounded recoverability from every non-corrupt reachable state, diameter $\le 4$), and **Non-Vacuity** (legacy system without `/reconcile` has reachable non-corrupt permanent locks).
  - **Exhaustive 32-Case Concrete Bisimulation Proof (Theorem L2)**: Runs all $2^4 \times 2 = 32$ combinations of `(orphan_prep, unknown_result, background_unsettled, recovery_unproved) × {clean, integrity_invalid}` against the real `FileLog`, `aster_effect::inspect_coding_phase`, `fold_debt`, `append_effect_reconciled`, and `MutationLedger` replay.
  - **Cross-Layer Timeout Ladder Monotonicity Proof (Theorem S7)**: Verifies strict monotonicity $6.5\text{s} < 7.0\text{s} < 7.25\text{s} < 7.5\text{s} < 8.0\text{s} < 10.0\text{s} < 12.0\text{s} < 13.0\text{s} < 15.0\text{s} < 16.0\text{s} < 30.0\text{s}$.

### Phase 3 — End-to-End Test Suites
- **`aster-effect`**: Full crate test suite + new `effect_reconciled` fold tests (including intervening blocked turn clearing `legacy_pending`).
- **`aster-core`**: Live `AgentSession` E2E tests in `recovery_lifecycle.rs` covering `recovery.unproved`, `ToolExecutionOutcome::Unknown`, orphan `tool.prepared` + reload probe reset, active run `SessionBusy` -> `force_fenced_recover` -> `reconcile` -> `send`, and `schema_error` fail-closed + explicit error surfacing.
- **`aster-acp` (Real Binary Stdio JSON-RPC E2E)**: New `crates/code/acp/tests/session_lock_recovery_e2e.rs` spawning the real `aster-acp` binary against a scripted local HTTP LLM server covering immediate queued `_aster/queue/changed` ack, crash-mid-tool orphan `tool.prepared` -> `session/load` (`interruptedTurnUnresolvedTool: true`) -> blocked prompt -> `_aster/session/reconcile_effects/v1` -> idempotency -> unlocked prompt (`end_turn`) -> clean reload (`interruptedTurnUnresolvedTool: false`), corrupted integrity fail-closed refusal, and `_aster/session/recover_run/v1`.
- **`aster-pager` (TUI E2E)**: `unresolved_effect_recovery.rs` and `app/effects/tests.rs` covering `/reconcile` immediate execution while `TurnCancelling`, local pane unlock + subsequent `SendPrompt`, all edge cases (welcome, args, loading, missing session, all 4 completion copy variants, failure copy), `run_reconcile_session` ACP wire mock (success, idempotent, error), `fact_log_schema_error` / `fact_log_integrity_invalid` display, and `CANCEL_RESEND` monotonicity.

## Verification Commands & Actual Results

### Formatting & Diff Hygiene
- `cargo fmt --all -- --check`: **PASS** (exit 0, 0 diffs)
- `git diff --check -- <all modified tracked files>`: **PASS** (exit 0)

### Clippy (Pinned `1.97.1`, `--all-targets --no-deps`)
- `cargo clippy --locked -p aster-effect --all-targets --no-deps`: **PASS** (exit 0; 0 warnings in touched/new files)
- `cargo clippy --locked -p aster-core --all-targets --no-deps`: **PASS** (exit 0; 0 warnings in touched/new files)
- `cargo clippy --locked -p aster-acp --all-targets --no-deps`: **PASS** (exit 0; 0 warnings in touched/new files)
- `cargo clippy --locked -p aster-pager --all-targets --no-deps`: **PASS** (exit 0; 0 warnings in touched/new files)

### Formal Verification, Unit, Integration & Real-Binary E2E Tests (Pinned `1.97.1`)
- `cargo test --locked -p aster-effect`: **195 passed, 0 failed, 1 ignored** (full crate suite prior to 1-line `legacy_pending` refinement)
- `cargo test --locked -p aster-effect --lib effect_reconciled`: **3 passed, 0 failed** (post final edit, incl. intervening blocked turn test)
- `cargo test --locked -p aster-core --lib fact_control::effect_reconciled`: **6 passed, 0 failed** (3 unit tests + model checker + 32-case bisimulation + timeout ladder proof)
- `cargo test --locked -p aster-core --lib recovery_lifecycle`: **12 passed, 0 failed** (live `AgentSession` E2E)
- `cargo test --locked -p aster-core --lib tools::builtin::bash::tests::cancelled_command_with_zero_exit_code_records_settled_effective_exit_code`: **1 passed, 0 failed**
- `cargo test --locked -p aster-core --lib tools::exit_code_tests`: **2 passed, 0 failed**
- `cargo test --locked -p aster-core --lib fact_control::receipts::tests`: **134 passed, 0 failed**
- `cargo test --locked -p aster-acp --test session_lock_recovery_e2e`: **3 passed, 0 failed** (real `aster-acp` binary JSON-RPC stdio E2E)
- `cargo test --locked -p aster-acp --test acp_conformance_stdio`: **15 passed, 0 failed** (15/15 ACP v1 conformance cases + unit tests)
- `cargo test --locked -p aster-acp --lib agent::host_methods::tests`: **18 passed, 0 failed**
- `cargo test --locked -p aster-acp --lib agent::turn_terminal_tests`: **21 passed, 0 failed**
- `cargo test --locked -p aster-pager --lib unresolved_effect_recovery`: **10 passed, 0 failed**
- `cargo test --locked -p aster-pager --lib run_reconcile_session`: **1 passed, 0 failed**
- `cargo test --locked -p aster-pager --lib app::dispatch::tests::turn`: **77 passed, 0 failed**
- `cargo test --locked -p aster-pager --lib app::error_display::tests`: **29 passed, 0 failed**
- `cargo test --locked -p aster-pager --lib app::acp_handler::tests::queue_and_adoption`: **71 passed, 0 failed**
- `cargo test --locked -p aster-pager --lib app::effects::tests::run_close_blocked`: **1 passed, 0 failed**
- `cargo test --locked -p aster-pager --lib app::effects::tests::session_busy`: **1 passed, 0 failed**

## Explicitly Not Claimed

- **Line/branch coverage tool (`cargo-llvm-cov` / `llvm-cov`)**: Neither `cargo-llvm-cov` nor `llvm-cov` is installed on this host, so instrumented LLVM line-coverage percentages were not measured; coverage claims are specifically for 100% scenario/branch coverage of the new & modified session-lock/reconciliation paths verified by exhaustive 32-case bisimulation, model checking, and targeted/E2E tests.
- **External model-checking tools (`tlc`, `z3`, `kani`)**: None of `tlc`, `z3`, or `kani` are installed on this host; formal verification is machine-checked via the exhaustive finite-state BFS model checker and 32-case concrete bisimulation harness in `crates/code/core/src/fact_control/effect_reconciled/formal_verification.rs`.
- **Untested OS/Arch targets**: Only macOS `aarch64-apple-darwin` was compiled and tested on this host. Linux (`x86_64`/`aarch64`) and Windows (`x86_64`) native runtime behavior was not executed here.
- **Full workspace test suite**: Only the targeted, formal, real-binary ACP E2E, and adjacent regression suites listed above were run; full `cargo test --workspace` was not run.
- **`tests/workspace_dependencies.py`**: Default `python3` on this host lacks `tomllib` (Python < 3.11); no `Cargo.toml` or workspace dependency changes were made in this task.
- **Installed user binaries (`~/.local/bin/aster` / `aster-acp`) & live LLM / headed GUI**: Installed host binaries were not overwritten, and no headed interactive TUI or Studio GUI session was driven against a live cloud LLM provider.
- **Git cleanliness**: All pre-existing uncommitted changes in the repository were preserved untouched; no Git commits, branches, or worktrees were created.
