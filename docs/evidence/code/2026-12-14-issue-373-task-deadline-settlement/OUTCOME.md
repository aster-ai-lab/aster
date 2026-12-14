# GitHub Open Issues Audit & Issue #373 (TUI / ACP / Core Task Deadline & Settlement) Fix

- Date: 2026-12-14
- Host: macOS (arm64 / Apple Silicon), Rust workspace pinned toolchain (`--locked`)
- Scope:
  - Full audit of all 16 open GitHub issues in `aster-ai-lab/aster`:
    - **15 Studio/Desktop issues** (`#311`, `#324`–`#327`, `#335`–`#336`, `#338`, `#340`, `#347`, `#354`–`#358`): 14 already have landed `apps/studio` fixes awaiting Desktop release/Windows/v0.2.3 acceptance; `#340` is Desktop latency measurement blocked on external Kimi 403 / GLM 429 quota.
    - **1 CLI / TUI / ACP / Core Runtime issue** (`#373`): `[ACP] 自动 verification 的父子超时冲突导致 tool_effect_unresolved 和 worker_join_failed` — fixed from first principles below, plus TUI (`aster-pager`) `obligationIds` display improvement.

## Root Causes Fixed

1. **Monotonic Parent → Child → Leaf-Tool Deadline Hierarchy (`crates/code/core/src/tools/types.rs`, `crates/code/core/src/agent/tool_execution_runtime.rs`, `crates/code/core/src/tools/builtin/bash.rs`, `crates/code/core/src/fact_control/executor_tools.rs`, `crates/code/core/src/tools/task.rs`, `crates/code/core/src/tools/task/{background_settlement,parallel_execution,parallel_task}.rs`)**
   - Added `execution_deadline` and `tool_timeout_ms` propagation on `ToolContext` from `executor_tools.rs` and `tool_execution_runtime.rs`.
   - Stopped wrapping composite multi-turn subagent orchestrators (`task`, `parallel_task`) in the single-leaf-tool `tool_timeout_ms` (`effective_tool_timeout_ms` returns `None`).
   - Propagated the parent's remaining `max_execution_time_ms` into delegated children (`tighten_child_execution_budget_ms`) with a strict settlement margin so children finish settling before the parent's outer run deadline fires.
   - Updated `bash` deadline coordination so explicit `args.timeout` (e.g. `1800000` for test suites) is honored up to `PROGRESS_HARD_CEILING_MS` and the remaining run budget (minus settlement margin), while adding `BASH_OUTER_TIMEOUT_CUSHION_MS` (5s) to `execute_tool_with_deadline` so `bash`'s own `CaptureStop::TimedOut` kills, reaps, and settles cleanly before outer mid-flight cancellation can fire. `ProcessHostBashSandbox` remains strictly fail-closed on genuine mid-flight cancellation.

2. **Clean Child Cancellation Settlement vs. Fail-Closed Preservation (`crates/code/core/src/tools/task.rs`, `crates/code/core/src/tools/task/parallel_task.rs`)**
   - When a foreground `task` or `parallel_task` is cancelled by the caller and its child effects settled completely (`!observation_incomplete`), mark `metadata["command_cancelled"] = true` with `ToolErrorKind::Cancelled` and call `ctx.record_cancelled_command(effective_exit_code)` so `executor_tools.rs` and `receipts.rs` do not manufacture a spurious `tool_effect_unresolved` session lock.
   - When `observation_incomplete == true` (e.g. genuine mid-flight `ProcessHostBashSandbox` cancellation), do NOT record settled cancellation so the parent session stays strictly fail-closed with `ToolEffectUnresolved`.

3. **Structured Terminal Failure Classification in `aster-acp` (`crates/code/acp/src/unattended.rs`, `crates/code/acp/src/unattended/result.rs`, `crates/code/acp/src/agent/unattended_turn.rs`)**
   - Fixed false `TerminalReason::WorkerJoinFailed`: `unattended_attempt` now transitions `progress.phase` to `ExecutionPhase::Joining` only when `join_failure.is_some()`.
   - Preserved typed `ToolEffectUnresolved` on `AttemptFacts::reconciliation`, added `ToolEffectUnresolvedFailure` and `TerminalReason::ToolEffectUnresolved`, stopped retrying immediately when a session hits `ToolEffectUnresolved`, and returned structured ACP `reconciliation_error(&unresolved)` (carrying `kind: "tool_effect_unresolved"`, `obligationIds`, `retryable: false`, `recovery`) instead of generic `Internal error`.

4. **TUI (`aster-pager`) Display of Unresolved Obligation IDs (`crates/terminal/crates/codegen/aster-pager/src/app/effects/helpers.rs`)**
   - Updated `format_acp_error` to append bounded `Obligations: <id1>, <id2>, ...` (up to 8 entries) when ACP returns `tool_effect_unresolved` with `recovery.obligationIds`, while keeping the kernel message untouched when absent.

5. **Strict Monotonicity Hardening, Pre-Stream `ToolEffectUnresolved` Chain Matching & Formal Verification (`crates/code/core/src/tools/builtin/bash.rs`, `crates/code/acp/src/unattended/result.rs`, `specs/tla/TaskDeadlineSettlement.{tla,cfg}`, `docs/formal/task_deadline_settlement_spec.md`, `crates/code/core/src/tools/task/deadline_formal_verification.rs`)**
   - Hardened `bash_remaining_cap_ms` so the inner bash cap is strictly `< rem` for every `rem > 1`, and extended non-`owns_command_deadline()` sandboxes in `bash.rs` to honor `session_tool_cap_ms` / `remaining_cap_ms`.
   - Generalized `unresolved_tool_effect(error)` in `aster-acp` to unwrap both `ToolEffectUnresolvedFailure` and arbitrary `anyhow` source chains carrying `aster_core::harness_loop::ToolEffectUnresolved` (covering pre-stream admission rejections as well as in-stream events).
   - Authored TLA+ spec + exhaustive Rust BFS + Kahn DAG acyclicity verifier + 150-point real-function implementation bisimulation (`effective_tool_timeout_ms`, `tighten_child_execution_budget_ms`, `bash_remaining_cap_ms`) proving all **9 safety/liveness invariants** with 0 counterexamples and 0 cycles.

## Verification Commands & Actual Results

| Check | Command | Result |
| --- | --- | --- |
| Formatting & diff hygiene | `git diff --check && cargo fmt --all -- --check` | Pass (exit 0) |
| Formal verification — Issue #373 hierarchical deadline, settlement & unattended classification (9 invariants BFS + Kahn DAG + 150-point real-function bisimulation) | `cargo test --locked -p aster-core --lib "tools::task::deadline_formal_verification::"` | **2 passed**, 0 failed (0.01s) |
| Formal verification — Transport, fallback, observability & Goal resilience (11 invariants BFS + Kahn DAG) | `cargo test --locked -p aster-core --lib "llm::resilience_formal_verification::"` | **1 passed**, 0 failed (0.04s) |
| Formal verification — Session lock, timeout ladder & 32-config real-implementation bisimulation | `cargo test --locked -p aster-core --lib "fact_control::effect_reconciled::formal_verification::"` | **3 passed**, 0 failed (0.30s) |
| Deadline hierarchy unit tests | `cargo test --locked -p aster-core --lib "agent::tool_execution_runtime::"` | **4 passed**, 0 failed |
| Process-host fail-closed cancellation invariant | `cargo test --locked -p aster-core --lib "sandbox::process_host::tests::"` | **11 passed**, 0 failed |
| Issue #373 real-subprocess `ProcessHostBashSandbox` regression suite (normal settlement, mid-flight cancel fail-closed, clean cancel no-lock) | `cargo test --locked -p aster-core --test task_deadline_settlement_regression` | **3 passed**, 0 failed (0.78s) |
| Session execution deadline integration tests | `cargo test --locked -p aster-core --test session_execution_deadline -- --test-threads=1` | **5 passed**, 0 failed |
| Core `extra_agent_tests` | `cargo test --locked -p aster-core --lib "agent::extra_agent_tests::"` | **109 passed**, 0 failed |
| ACP unattended & result classification tests (incl. wrapped pre-stream `ToolEffectUnresolved` chain) | `cargo test --locked -p aster-acp --lib "unattended::"` | **36 passed**, 0 failed |
| ACP permission & reconciliation wire tests | `cargo test --locked -p aster-acp --lib "agent::permission_state_tests::"` | **9 passed**, 0 failed |
| Real-binary ACP E2E (unattended `verification` delegation + unattended child `bash` timeout clean settlement under `ProcessHostBashSandbox` + lock/reconcile/queue/corrupted log) | `cargo test --locked -p aster-acp --test session_lock_recovery_e2e` | **5 passed**, 0 failed (4.60s) |
| Real-binary ACP E2E (transport resilience, `openai-responses` no redundant Leg-2, silent timeout & Goal recovery) | `cargo test --locked -p aster-acp --test transport_resilience_e2e` | **5 passed**, 0 failed (8.14s) |
| TUI `aster-pager` ACP error & `obligationIds` display tests | `cargo test --locked -p aster-pager --lib "app::effects::tests::format_acp_error"` & `reconciliation_wire_kind_keeps_the_kernel_sentence` | **6 passed**, 0 failed |
| Lint | `cargo clippy --locked -p aster-core -p aster-acp --all-targets --no-deps` | Pass (exit 0; 0 warnings in modified/new code) |
| Paired release build & atomic install | `PROTOC=$HOME/.local/bin/protoc cargo build --locked --release -p aster -p aster-acp` + install to `~/.local/bin/{aster,aster-acp}` | Pass (`aster-cli-pair-v1:a79430567dfe6d1f6678112ef4c1366b57a7e1b4:aarch64-apple-darwin`, updated 2026-12-14 22:42) |

**Pre-existing unrelated failures observed separately (not modified)**:
- `tools::builtin::bash::tests::` had 84 passed, 3 failed (`bash_diff_and_show_do_not_take_a_parallel_commit`, `bash_readonly_git_does_not_take_a_parallel_commit`, `sandboxed_readonly_git_does_not_take_a_parallel_commit`) attributable to pre-existing uncommitted `porcelain/git_scope.rs` workspace changes unrelated to this task.
- Running all 5 tests of `session_execution_deadline` concurrently under heavy CPU load can race its 400ms wall-clock fixture; verified 5/5 passing with `--test-threads=1` and in prior run.

## Explicitly Not Claimed

- None of the 15 open Aster Studio / Desktop issues (`#311`, `#324`–`#327`, `#335`–`#336`, `#338`, `#340`, `#347`, `#354`–`#358`) were modified or closed; they belong to `apps/studio` / Desktop release acceptance or external upstream provider quota (`#340`).
- Issue `#373` on GitHub was not commented on or closed automatically (pending release and Linux x86_64 verification).
- Native Linux (`x86_64-unknown-linux-musl`) and Windows runtime tests were not executed on this macOS arm64 host.
- `apps/studio` was not rebuilt; only the paired CLI binaries (`~/.local/bin/aster` + `~/.local/bin/aster-acp`) were rebuilt and installed.
