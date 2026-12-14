# Transport & Goal Resilience Formal Specification

This document pairs the TLA+ specification [`TransportGoalResilience.tla`](file:///Users/roylin/code/aster/specs/tla/TransportGoalResilience.tla) with its exhaustive Rust BFS state-space verifier [`resilience_formal_verification.rs`](file:///Users/roylin/code/aster/crates/code/core/src/llm/resilience_formal_verification.rs).

## State Machine

The composed transport + model-call + Goal auto-recovery state machine models:
1. **HTTP attempt & self-healing transport layer** (`http.rs`, `codex_login.rs`, `openai.rs`, `anthropic.rs`, `gemini/transport.rs`, `cursor_account.rs`):
   - `TransientResetBudget` (bounded `ConnectionReset` retries, separate from full 5xx retry budget).
   - Automatic transport pool & proxy config refresh (`refresh_transport_after_failure`, advancing `transportGeneration`) off the async executor after transport errors.
   - Standard `with_retry_cancellable` (408/429/5xx + `Retry-After`) with end-to-end `RetryObserver` propagation across `owned_launch` and `model_call` spawns (`retryNoticeEmitted`).
   - Single-shot 401 local auth hot-reload (`reload_fresh_token_for_account`).
   - Immediate fail-closed on permanent `ConnectionRefused` / DNS / 401 without fresh token.
2. **SSE streaming & outer model call layer** (`codex_login.rs`, `fact_governance.rs`, `model_call.rs`, `run.rs`):
   - `StreamEvent::Done` clears any stale `RunStore::provider_failure`.
   - Terminal SSE errors (`response.failed` with `context_length_exceeded`, `insufficient_quota`, `invalid_api_key`) propagate via `LlmClient::take_last_stream_error` and clear `provider_failure`.
   - Mid-stream drops (`StreamEndedBeforeResponse`, `CodexStreamClosedError`) and `model_call` idle timeouts (`RetryableProviderFailure::timeout()`) record a typed transient failure and retry within outer `aster-effect` bounds.
3. **Goal auto-recovery layer** (`goal_ext.rs`, `protocol.rs`, `emit.rs`):
   - Reconciles open slice via `session.reconcile_goal_slices()` first (failing closed on unsettled tools).
   - Auto-recovers with cancellable cooldown (`5s / 10s / 20s`) ONLY when `reconcile_clean && run_provider_failure.is_some() && report.can_advance && goal_recoveries < 3`.
   - `ProviderRetryForwarder::finish()` drains queued notices via a oneshot signal so turn completion can never deadlock on lingering observer clones.

## Proven Invariants (Exhaustive BFS + Acyclicity Proof)

| Invariant | Statement |
| --- | --- |
| `InvBoundedResetRetries` | `reset_used <= MaxResetRetries` across all reachable states. |
| `InvBoundedHttpRetries` | `http_attempt <= MaxHttpRetries` across all reachable states. |
| `InvBoundedOuterAttempts` | `outer_attempt <= MaxOuterAttempts` across all reachable states. |
| `InvBoundedGoalRecoveries` | `goal_recoveries <= MaxGoalRecoveries` across all reachable states. |
| `InvNoStaleProviderFailure` | `Completed` and permanent failures (`Permanent401`, `ContextOverflow`, `PermanentRefused`) NEVER retain `provider_failure_recorded == true`. |
| `InvUnsettledToolNeverRecovers` | Unsettled external tool failure (`!reconcile_clean`) NEVER enters `GoalRecoveryWait`. |
| `InvGoalRecoveryRequiresTypedTransientAndPolicy` | `GoalRecoveryWait` is reachable ONLY when `reconcile_clean && provider_failure_recorded && goal_can_advance && goal_recoveries >= 1`. |
| `InvTransportRefreshedOnReset` | Any transient `ConnectionReset` advances `transport_generation >= 1` so retries do not reuse a poisoned pool or stale proxy config. |
| `InvRetryObservability` | Every HTTP retry (`http_attempt > 0`) emits a visible `RetryNotice` (`retry_notice_emitted == true`). |
| `InvNoRedundantSameProtocolFallback` | Protocols without a distinct non-streaming wire path (`!has_distinct_fallback`, e.g. Codex Responses & Cursor duplex) NEVER enter Leg-2 fallback (`!leg2_used`). |
| `InvTerminationNoLivelock` | The transition graph is strictly acyclic (DAG) with zero infinite retry loops, and every reachable state has a finite path to `{Completed, FailedTerminal, Cancelled}`. |
