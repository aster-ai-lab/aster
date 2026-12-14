# Hierarchical Task Deadline, Cancellation Settlement & Unattended Classification — Formal Spec

- **TLA+ Model**: [`specs/tla/TaskDeadlineSettlement.tla`](../../specs/tla/TaskDeadlineSettlement.tla) + [`specs/tla/TaskDeadlineSettlement.cfg`](../../specs/tla/TaskDeadlineSettlement.cfg)
- **Paired Rust Exhaustive Model Checker + Implementation Bisimulation**: [`crates/code/core/src/tools/task/deadline_formal_verification.rs`](../../crates/code/core/src/tools/task/deadline_formal_verification.rs)
- **Origin**: Issue #373 (`[ACP] 自动 verification 的父子超时冲突导致 tool_effect_unresolved 和 worker_join_failed`)

## Verified Safety & Liveness Invariants

1. `InvMonotonicDeadlineHierarchy`: For every active delegated run, `bash_inner_timeout < child_budget < parent_remaining` (strict monotonicity so inner timeout settles cleanly before outer cancellation fires).
2. `InvNoLeafTimeoutOnCompositeTask`: Composite subagent tools (`task`, `parallel_task`) are never wrapped in the single-leaf-tool `tool_timeout_ms`.
3. `InvExplicitBashTimeoutHonored`: Explicit `bash.timeout` arguments are honored up to `PROGRESS_HARD_CEILING_MS` and the child's remaining execution cap, never truncated to leaf `tool_timeout_ms`.
4. `InvTimeoutAlwaysSettlesCleanly`: Any timeout-driven bash stop settles cleanly via `CaptureStop::TimedOut` (`observation_incomplete == false`, `session_locked == false`).
5. `InvCleanCancelNeverLocksSession`: Cleanly settled cancellation (`observation_incomplete == false`, `cancellation_settled == true`) never manufactures a spurious `tool_effect_unresolved` lock.
6. `InvUncertainCancelAlwaysFailsClosed`: Genuine mid-flight `ProcessHostBashSandbox` cancellation (`observation_incomplete == true`, `cancellation_settled == false`) always stays strictly fail-closed (`session_locked == true`).
7. `InvUnattendedUnresolvedFailsClosedInOneAttempt`: Unattended ACP terminates in 1 attempt on `ToolEffectUnresolved` with `TerminalReason::ToolEffectUnresolved` and structured `reconciliation_error` (never `worker_join_failed` or generic `Internal error`).
8. `InvWorkerJoinFailedOnlyOnRealJoinError`: `TerminalReason::WorkerJoinFailed` is emitted exclusively when a worker join actually failed.
9. `InvDoneHasConcreteReason` + **Kahn Topological DAG Acyclicity & Universal Termination**: Zero cycles and zero non-terminal deadlocks across the entire reachable graph.

## Implementation Bisimulation

In addition to exhaustive BFS over the TLA+ state machine, `deadline_formal_verification.rs` exhaustively verifies the **actual production functions**:
- `crate::agent::tool_execution_runtime::effective_tool_timeout_ms`
- `crate::tools::task::tighten_child_execution_budget_ms`
- `crate::tools::builtin::bash::bash_remaining_cap_ms`

across a grid of `(parent_remaining_ms, tool_timeout_ms, bash_declared_timeout_ms)` configurations to guarantee the real Rust implementation satisfies the exact same strict monotonicity and non-truncation theorems proved in the model.
