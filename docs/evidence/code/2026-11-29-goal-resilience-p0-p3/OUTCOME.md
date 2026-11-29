# Goal Resilience Optimization (P0–P3) Outcome

## Summary

Executed the first-principles resilience optimization roadmap (**P0 → P1 → P2 → P3**) across `aster-core`, `aster-acp`, `aster-shell`, and `aster-pager` while preserving Aster's append-only verifiable Fact Log, `Fail Closed` authority/verification/security guarantees, closed wire error sets, shrink-only ratchets, and non-heuristic intent parsing.

### Key Changes by Phase

- **P0 — Atomic `/goal` Setup, Streaming Liveness, Non-SSE Fallback & Host Guard**:
  - `crates/code/core/src/agent_api/goal_facade.rs`: Added `preview_goal_plan` / `preview_goal_plan_with_activity` (sharing `run_goal_plan`) so `/goal` planning executes before `GoalCreated` is committed; failures, cancellations, or idle timeouts leave zero half-baked Goal facts.
  - `crates/code/core/src/llm/structured.rs` & `crates/code/core/src/planning/llm_planner.rs`: Added `StructuredStreamIdleTimeout` and `generate_streaming_with_liveness` / `pre_analyze_goal_streaming`, resetting the stream idle watchdog on `ReasoningDelta`, `ToolUseStart`, `TextDelta`, and `ToolUseInputDelta`.
  - `crates/code/core/src/llm/anthropic.rs`: Added clean-EOF non-SSE `AnthropicResponse` fallback in `AnthropicClient::send_streaming` when upstreams ignore `"stream": true`.
  - `crates/code/acp/src/agent/goal_ext.rs`, `crates/code/acp/src/agent.rs`, `crates/code/acp/src/goal.rs`, `crates/code/acp/src/agent/protocol.rs`: Replaced the 120s setup wall-clock timeout with compact + liveness idle watchdogs (`goal_planning_idle_timeout` / `goal_planning_hard_ceiling`), truthful `goalSaved` recovery messages, and host-side rejection of ordinary prompts on unplanned or paused bound Goals.
- **P1 — Lossless Typed Error Wire Propagation & Copy Cleanup**:
  - `crates/code/core/src/error.rs` & `crates/code/core/src/agent_api/conversation_runtime/owned_worker.rs`: Preserved `CodeError::Internal` source chains for downcasting while unwrapping `CodeError::Internal` in `owned_worker.rs` to eliminate `X: X` error prefix duplication.
  - `crates/code/acp/src/agent/goal_ext.rs` & `crates/code/acp/src/agent/turn.rs`: Mapped typed Goal refusals, planning timeouts, `work_policy.*`, and `completion gate:` failures to closed-set ACP structured error data (`error_kind`, `code`, `retryable`, `recovery`).
  - `crates/terminal/crates/codegen/aster-shell/src/sampling/error.rs`, `session/turn_completion.rs`, `session/acp_session_impl/turn_end.rs`: Propagated wire `errorKind` and respected explicit `retryable: false` in `is_infra_turn_error`.
  - `crates/terminal/crates/codegen/aster-pager/src/app/error_display.rs`, `effects/helpers.rs`, `effects/tests.rs`: Added typed `WireErrorType` variants (`GoalPlanRequired`, `GoalPaused`, `GoalRefused`, `GoalPlanningTimeout`, `WorkPolicyInvalid`, `CompletionGate`), suppressed `"Try sending again."` on deterministic non-retryable refusals, and fixed CJK sentence joining (`。.` → `。`).
- **P2 — Bounded Read-Only Planning Snapshot & Progressive Elaboration**:
  - `crates/code/core/src/agent_api/goal_facade.rs`: Added `collect_workspace_planning_snapshot` (`<= 8 KiB` serialized JSON total, up to 64 sorted top-level entries skipping `.git`/`target`/`node_modules`/`.venv`/`dist`/`build`, bounded `Cargo.toml`/`package.json`/`pyproject.toml`/`justfile`/`Makefile` metadata without following symlinks) injected into `GoalPlanningContext::build_request` with graceful omission when token budget is tight.
  - `crates/code/core/prompts/planning/goal_pre_analysis_system.md`: Guided planner toward 1–5 coarse milestone stages grounded in `workspace_snapshot` and downstream `ProposePlan`/`AcceptPlan` elaboration without weakening independent stage verification requirements.
- **P3 & Review Hardening — Diagnostics, Wire Consistency, Shrink-Only Ratchet & E2E Suite**:
  - `crates/code/acp/src/agent/goal_ext.rs`: Mapped `tool_effect_unresolved:` diagnostics in `turn_failure_to_acp` with `error_kind: "tool_effect_unresolved"` / `code: "tool_effect_unresolved"` / `retryable: false` (matching `turn.rs::reconciliation_error` and `aster-pager`'s `WireErrorType::ToolEffectUnresolved`) alongside `completion gate:` (`error_kind: "completion_gate"`). Extracted `goal_control_error_to_acp` shared across `goal_anyhow_to_acp` and `core_error_to_acp`, and omitted absent `"recovery"` fields from wire payloads instead of emitting `null`.
  - `crates/code/acp/src/goal.rs` & `crates/code/acp/src/agent/protocol.rs`: Scoped `apply_bound_goal` to `#[cfg(test)]` (eliminating `dead_code` warning) and extracted `AsterCodeAgent::bound_goal_prompt_guard` to flatten ordinary-prompt guard checks.
  - `crates/code/core/src/llm/structured.rs` & `crates/code/core/src/agent_api/goal_facade.rs`: Added `provider_cancellation.clone().drop_guard()` in `generate_streaming_with_liveness` so future drops cancel spawned provider streams; added `goal_planning_stream_idle_timeout()` honoring `ASTER_GOAL_PLANNING_IDLE_TIMEOUT_MS` ahead of `stream_idle_timeout()`; bounded `collect_workspace_planning_snapshot` directory scanning at `MAX_SNAPSHOT_DIR_SCAN = 2048`.
  - `crates/code/core/src/agent_api/goal_facade/tests/execution/planning.rs` & `crates/code/acp/src/agent/goal_tests.rs`: Added empty-workspace and symlinked-manifest unit assertions, `tool_effect_unresolved` / `completion gate` structured error checks, omitted-`recovery` checks, and the P3.2 shrink-only ratchet unit test.
  - `crates/code/acp/tests/goal_resilience_e2e.rs`: Added 4 hermetic E2E scenarios against real `aster-acp` over stdio + local HTTP/SSE loopback server.

## Environment

- **OS / Architecture**: `Darwin RoyLindeMac-Mini.local 27.2.0 Darwin Kernel Version 27.2.0: Wed Oct 14 23:45:26 PDT 2026; root:xnu-13432.41.4~25/RELEASE_ARM64_T8152 arm64`
- **Toolchain**: `rustc 1.97.1 (8bab26f4f 2026-07-14)`

## Verification Results

All commands below ran serially after the final review-cleanup edits:

| Check Command | Scope / Notes | Result |
|---|---|---|
| `cargo fmt -p aster-core -p aster-acp -p aster-shell -p aster-pager -- --check` | Formatting across modified packages | Passed (exit 0) |
| `cargo test -p aster-core --lib goal_facade::tests::execution::planning` | P0 & P2 planning, bounded scan & symlink tests | `16 passed; 0 failed; 0 ignored` |
| `cargo test -p aster-core --lib planning` | `aster-core` planner suite | `78 passed; 0 failed; 0 ignored` |
| `cargo test -p aster-core --lib structured` | Structured output & liveness idle watchdog tests | `161 passed; 0 failed; 5 ignored` |
| `cargo test -p aster-core --lib goal_control` | Goal control state/fact invariants | `61 passed; 0 failed; 0 ignored` |
| `cargo test -p aster-core --lib error::tests` | `CodeError` source-chain & compatibility tests | `36 passed; 0 failed; 0 ignored` |
| `cargo test -p aster-acp --lib goal` | ACP Goal unit, timeout, refusal, omitted-recovery & ratchet tests | `43 passed; 0 failed; 2 ignored` |
| `cargo test -p aster-acp --test goal_resilience_e2e` | 4 hermetic stdio E2E resilience scenarios | `4 passed; 0 failed; 0 ignored` |
| `cargo test -p aster-acp --test unattended_e2e` | Unattended ACP end-to-end suite | `35 passed; 0 failed; 0 ignored` |
| `cargo build -p aster && cargo test -p aster-acp --test tui_913_hermetic` | Rebuilt `aster` pair + PTY TUI hermetic suite | `11 passed; 0 failed; 0 ignored` |
| `cargo test -p aster-acp --test goal_flow_probe` | Live-model probe (prior run, untouched since) | `0 passed; 0 failed; 3 ignored` |
| `cargo test -p aster-shell --lib turn_completion` | Shell `turnCompleted` wire payload & errorKind tests | `31 passed; 0 failed; 0 ignored` |
| `cargo test -p aster-shell --lib sampling::error::tests::explicit_non_retryable_flag_and_wire_kind_are_extracted` | Shell non-retryable & wire error kind extraction | `1 passed; 0 failed; 0 ignored` |
| `cargo test -p aster-pager --lib error_display` | Pager structured error copy, suppression & CJK punctuation | `28 passed; 0 failed; 0 ignored` |
| `cargo test -p aster-pager --lib format_acp_error` | Pager ACP `InvalidParams` / `InternalError` routing | `5 passed; 0 failed; 0 ignored` |
| `cargo clippy --locked -p aster-core --lib --no-deps && cargo clippy --locked -p aster-acp -p aster-shell -p aster-pager --all-targets --no-deps` | Final Clippy check across all modified crates (zero warnings in touched code) | Passed (exit 0) |

## Pre-Existing or Environmental Failures (Separate from This Change)

- `cargo fmt --all -- --check`: reports pre-existing formatting diff in untouched submodule `apps/studio/src-tauri/src/agent_plane/reasoning_transport_tests.rs:67`.
- `cargo test -p aster-core` (without `--lib`): pre-existing compile failure in `crates/code/core/tests/test_scoped_batch_read_real_llm.rs` (missing `sha256` dependency in integration test target).
- `cargo test -p aster-shell --lib sampling::error`: `forbidden_subscription_error_includes_api_key_hint_when_env_set` failed with pre-existing branding mismatch (not touched by P0–P3).
- `cargo test -p aster-acp --test boundary_e2e`: `9 passed; 2 failed` (`e_bash` and `e_worktree` failed; `e_edit`, `e_office`, `e_read`, `e_list`, `t_ask`, `t_prior_verification_pending`, and 3 TUI readiness unit tests passed). `e_bash` failed because unescalated `bash` (`printf 'ran\n' > side-effect.txt`) exited `0` under this host's Seatbelt environment instead of failing with `sandbox_apply: Operation not permitted` (exit `71`), triggering the completion gate; `e_worktree` panicked at `boundary_e2e.rs:983` (`independent Bash result reached the model`). Neither OS sandbox enforcement nor `git` worktree execution was modified by P0–P3.
- `Cargo.lock`: pre-initialized `apps/studio` submodule resolved `chrono-tz` / `phf` lock entries in the root working tree; left outside task edits without reverting submodule state.

## Frozen-Schema Audit (`tool_effect_unresolved`)

- `crates/code/core/src/fact_control/turn_facts.rs:99-103` (`retain_turn_completion`) and `crates/code/core/src/fact_control/turn_facts.rs:158-166` (`append_turn_yielded_fact`) fail closed with `ActorError::Schema("tool_effect_unresolved: ...")` whenever `debt.unresolved` contains open invocation obligations.
- `crates/code/core/src/harness_loop.rs:1665-1676` (`ToolEffectUnresolved`) requires identity-bound reconciliation in the same session and rejects text waivers or local scans.
- **Compliance decision**: No frozen fact schema (`GOAL_FACT_SCHEMA_V1` / `turn_facts`) was modified. Instead, ACP (`turn_failure_to_acp`) now classifies `tool_effect_unresolved:` as a non-retryable structured unresolved-tool failure (`error_kind: "tool_effect_unresolved"`, `code: "tool_effect_unresolved"`, `retryable: false`), distinct from `completion gate:` (`error_kind: "completion_gate"`). Any future interactive/host-assisted settlement path for interrupted tool obligations must be introduced as an additive fact kind via a dedicated spec.

## Explicitly not claimed

- Windows and Linux native runtime execution and platform-specific Seatbelt/sandbox behavior (run on macOS arm64 only).
- Live external LLM provider behavior (`goal_flow_probe` and `#[ignore]` live-model tests remained ignored).
- Aster Studio desktop GUI build (`just build-studio`), renderer E2E, and `apps/studio` Rust/TS unit tests.
- Full workspace `cargo test` across unrelated control-plane, cloud, or integration test targets.
