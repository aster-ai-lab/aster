# Aster TUI Task Execution Resilience — First-Principles Root-Cause Hardening

Date: 2026-11-30
Host: macOS (`aarch64-apple-darwin`), `rustc 1.97.1 (8bab26f4f 2026-07-14)`, `cargo 1.97.1 (c980f4866 2026-06-30)`
Branch / Base: `main` (`d499c237d`)

## Problem Statement

Two concrete real-world Aster TUI production failures (both on `kimi-01/K3.1 Pro (max)` in `YOLO` mode) exposed root-cause fragility across tool-effect settlement and LLM request/context recovery:

1. **False-positive `tool_effect_unresolved` permanent session lockout (right pane, 42m58s, `Σ 2.2M tokens`)**:
   Routine pre-start rejections, cleanly-stopped child failures, or interrupted `bash` commands fell through `Err(...)` or dropped mid-settle, booking `ToolExecutionOutcome::Unknown` and inserting permanent non-`workspace-child:` keys into `unresolved_tool_effects`. All subsequent writes (`edit`, `write`, `patch`, `bash`) were permanently denied with `tool_effect_unresolved` while `edit(dry_run: true)` still succeeded, causing models to loop for tens of minutes before failing the turn.
2. **Unrecoverable `Invalid request: tokenization failed` & single-shot context recovery (left pane, 26m24s, `Σ 23.3M tokens`)**:
   OpenAI-compatible providers returning HTTP 400 `Invalid request: tokenization failed` were classified as immediate `ActorError::Defect` (`Exit::Die`) with zero wire sanitization or compaction fallback. In addition, `OpenAiClient::convert_messages` emitted invalid `content: []` for empty content and `{}` objects for multi-block `ToolResult` messages, passed raw NUL bytes (`\0`) onto the wire, embedded unbounded raw truncated tool JSON into `__parse_error`, underestimated CJK tokens by ~2x (`bytes / 4`), only allowed a single emergency compaction shot (and none after proactive compaction kept a verbatim tail), left pooled HTTP keepalive sockets open beyond common 60s NAT/LB cutoffs, and `aster-pager` did not extract `"HTTP 4xx/5xx"` from `"{provider} API returned HTTP {status}: ..."`.

## Root-Cause Changes Implemented

### Pillar 1 — Eliminate False-Positive `tool_effect_unresolved` Session Bricking
- **`crates/code/core/src/tools/task.rs`**:
  - Preserved fail-closed `Err` propagation ONLY when capability subtask close fails (`TaskCapabilityCloseIncomplete` marker preserving exact `Display` text) or child debt reports `tool_effect_unresolved`.
  - Validated unknown foreground agent names before starting `Watch`, marked `invalid_delegation_argument` with `{"command_started": false}`, and converted pre-start rejections / cleanly-closed foreground failures into `Ok(ToolOutput::error(...))` with `porcelain::attach` so they never book `Unknown`.
  - Kept background unknown-agent launches routing through the background tracker path (`!params.background`) so `background_setup_error_records_a_terminal_tracker_snapshot` remains intact.
- **`crates/code/core/src/tools/skill.rs`**:
  - Always fail closed (`Err`) when capability subtask close fails (`Err(close_error)`), never masking an unclean close as `Ok(success: true)`.
  - For cleanly closed non-cancelled child failures without `tool_effect_unresolved`/`observation_incomplete`, return `Ok(skill_error_output(...))` (`success: false` + `changed_paths` attached) instead of `anyhow::bail!` on empty `changed` or falsely returning `success: true` on non-empty `changed`.
- **`crates/code/core/src/tools/builtin/task_control.rs`**:
  - Implemented `Tool::validate_execution_available` sharing `parse_request` so missing session or invalid `kill_task` arguments are refused cleanly at admission (`ToolExecutionOutcome::Denied`, `Complete(vec![])`) instead of returning `Err` after preparation and booking `Unknown`.
- **`crates/code/core/src/agent/tool_execution_runtime.rs`, `crates/code/core/src/fact_control/executor_tools.rs`, `crates/code/core/src/tools/builtin/bash.rs`**:
  - Raised `TOOL_CANCELLATION_SETTLE_GRACE` from `500ms` to `6s` (exceeding `porcelain::GIT_QUERY_TIMEOUT = 5s` + process-group reap slack) so cancelling a running `bash` command completes `span.finish(ctx)` and records `ctx.record_cancelled_command(exit_code)`.
  - Fixed `execute_tool_queued_or_direct` so cancellation before queue submission returns `command_started: false` instead of `anyhow::bail!`, and cancellation while executing inside the lane queue waits up to `TOOL_CANCELLATION_SETTLE_GRACE` on `rx` so the cancelled command returns settled terminal evidence instead of immediately `bail!`ing into `Unknown`.
  - Preserved settled metadata (`changed_paths`) on `Stop::TimedOut` when the cancelled invocation settles within grace.
  - Added `"command_started": false` to `bash.rs` pre-spawn refusals (sandbox unavailable, invalid network grant, missing command runner) and respected `command_started == false` in `executor_tools.rs`.
- **`crates/code/core/src/fact_control/receipts.rs`**:
  - Clarified `UNRESOLVED_MUTATION` (preserving exact existing prefix) to tell the model non-read-only tools are locked for the session and to stop retrying writes/workarounds and instruct the user to review changes and run `/new`.
  - Surfaced `__parse_error` details with an actionable chunking hint (`edit` / `write(mode='append')`) on malformed/truncated tool arguments.
- **`crates/code/core/src/agent_api/tests/background_subagent.rs`**:
  - Fixed pre-existing broken test `live_background_does_not_forgive_another_prepared_invocation` by setting `pending.recovery = ToolRecoveryPolicy::NeverReplay` when cloning a `read` preparation (which `3c70dff6da` made `ReplaySafe`).

### Pillar 2 — Tokenization Recovery, Wire Hygiene, Multi-Stage Compaction & Transport Resilience
- **`crates/code/core/src/llm/error.rs` & `crates/effect/src/error.rs`**:
  - Added closed-set `LlmErrorRecoveryKind::{Terminal, ContextOverflow, TokenizationFailure}` with `parse()`/`as_str()` and typed detection for HTTP 400/422/500 tokenizer failures (`tokenization failed`, `failed to tokenize`, `unable to tokenize`, `tokenizer error`, `disallowed special token`).
  - Added `ActorError::TokenizationFailure(String)` and mapped it in `fact_control/model_call.rs` (preventing wasteful unsanitized non-streaming fallback).
- **`crates/code/core/src/llm/sanitize.rs` & `crates/code/core/src/llm/sanitize_tests.rs`**:
  - Added zero-allocation-on-clean-text `strip_nul`, bounded `__parse_error` preview (`MAX_PARSE_ERROR_RAW_BYTES = 512`), and `sanitize_messages_for_tokenization` (strips non-whitespace C0/C1 control chars, Unicode bidi overrides and noncharacters, neutralizes `<|`, `|>`, `<｜`, `｜>` special-token delimiters, and clears stale historical `reasoning_content`).
- **`crates/code/core/src/llm/openai.rs`, `crates/code/core/src/llm/openai/streaming.rs`, `crates/code/core/src/llm/anthropic.rs`**:
  - Fixed `OpenAiClient::convert_messages`: empty content now serializes as `""` (never `[]`), multi-block messages with `ToolResult` split cleanly into standalone `role: "tool"` wire messages followed by any remaining user blocks (never emitting `{}`), and raw `\0` bytes are stripped on the wire.
  - Bounded `__parse_error` raw input previews in both OpenAI and Anthropic clients.
  - Replaced `Option<serde::de::IgnoredAny>` on `OpenAiStreamChunk.error` with `Option<serde_json::Value>` and logged bounded structured error diagnostics on SSE inline errors.
- **`crates/code/core/src/fact_control.rs`**:
  - Added 3-stage recovery in `LiveCompletion::complete` on `ActorError::TokenizationFailure`: Stage 1 retries once with sanitized `messages` and `system` (leaving normal KV-cache prefixes untouched); Stage 2 escalates to `ActorError::ContextOverflow` for bounded emergency compaction; Stage 3 fails closed.
- **`crates/effect/src/coding.rs`**:
  - Upgraded emergency overflow recovery from single-shot `overflow_recovered: bool` to bounded 2-stage `overflow_recovery_stage: u8` (`MAX_OVERFLOW_RECOVERY_STAGE = 2`, backward-compatible with existing `overflow_recovery: bool` facts): Stage 1 trims tail; Stage 2 (and overflow immediately after proactive compaction with non-empty `kept`) folds all remaining messages with `kept = []`; exhaustion fails closed with `Exit::Die`.
- **`crates/code/core/src/llm/token_estimation.rs`, `crates/effect/src/coding.rs`, `crates/code/core/src/fact_control/compaction.rs`**:
  - Weighted non-ASCII UTF-8 bytes 2x while keeping pure ASCII exact at 4 bytes/token, eliminating ~2x CJK prompt-size underestimation.
- **`crates/code/core/src/llm/http.rs`**:
  - Added `.tcp_keepalive(Some(Duration::from_secs(30)))` and `.pool_idle_timeout(Some(Duration::from_secs(30)))` in `reqwest_client_builder` to prevent half-closed keepalive `ConnectionReset`s across long tool runs.
- **`crates/terminal/crates/codegen/aster-pager/src/app/error_display.rs`**:
  - Updated `parse_http_status` to scan `"http "` (4xx/5xx 3-digit codes with non-digit boundaries) alongside `"status "` so `"{provider} API returned HTTP 400: ..."` renders accurately as `Bad request (400)` instead of generic `Request failed`.

## Verification Commands & Observed Results

| Command | Result |
| --- | --- |
| `cargo test --locked -p aster-effect` | **166 passed, 0 failed** (109 unit + 1 ignored; integration: 5 + 6 + 18 + 6 + 14 + 1 + 7) |
| `cargo test --locked -p aster-core --lib "fact_control::receipts::tests"` | **128 passed, 0 failed** (including all 5 new `resilience::*` tests) |
| `cargo test --locked -p aster-core --lib "llm::"` | **719 passed, 0 failed**, 10 ignored (including `sanitize::tests` and `error::tests`) |
| `cargo test --locked -p aster-core --lib "tools::skill::tests"` | **22 passed, 0 failed** |
| `cargo test --locked -p aster-core --lib "tools::builtin::task_control::tests"` | **6 passed, 0 failed** |
| `cargo test --locked -p aster-core --lib "tools::builtin::background::tests"` | **30 passed, 0 failed** |
| `cargo test --locked -p aster-core --lib "agent_api::tests::background_subagent"` | **6 passed, 0 failed** (including fixed `live_background_does_not_forgive_another_prepared_invocation`) |
| `cargo test --locked -p aster-core --lib "fact_control::compaction_budget_tests"` | **15 passed, 0 failed** |
| `cargo test --locked -p aster-core --lib "tools::builtin::bash::tests"` | **82 passed, 0 failed**, 1 ignored |
| `cargo test --locked -p aster-core --lib "compaction::tests"` | **44 passed, 0 failed** |
| `cargo test --locked -p aster-core --lib "fact_control::tests::tokenization_failure_recovers_via_sanitized_retry_and_compaction_and_fails_closed"` | **1 passed, 0 failed** |
| `cargo test --locked -p aster-core --lib "tools::task::tests::background_setup_error_records_a_terminal_tracker_snapshot"` | **1 passed, 0 failed** |
| `cargo test --locked -p aster-pager --lib "error_display::tests"` | **29 passed, 0 failed** |
| `cargo build --locked --bin aster --bin aster-acp` | **Passed** |
| `cargo test --locked -p aster-acp --test v912_seam` | **13 passed, 0 failed**, 1 ignored |
| `cargo test --locked -p aster-acp --test shipped_tui_e2e` | **47 passed, 1 failed** on parallel load (`goal_setup_reports_progress_and_resumes_after_cancellation` hit transient `fact log is busy in another instance`), 2 ignored; **1 passed, 0 failed** on targeted rerun (3.47s) |
| `cargo clippy --locked -p aster-effect -p aster-core -p aster-acp -p aster-pager --all-targets --no-deps` | **Passed** (0 warnings in modified production code; 1 `clippy::await_holding_lock` warning in new test `fact_control_tests.rs:3678` fixed and re-verified) |
| `cargo fmt --all -- --check` | **Passed** |
| `git diff --check` | **Passed** |
| `cargo check --locked --workspace --all-targets` | **Passed** |

### Pre-Existing Failures Observed (Unrelated to This Change)
- `fact_control::tests`: 58 passed, **3 failed** (`fact_log_model_stream_timeout_stops_at_the_provider_deadline`, `fact_log_silent_non_streaming_fallback_still_times_out`, `fact_log_stream_silence_after_a_delta_still_times_out`). Pre-existing from commit `3c70dff6da`, which raised `DEFAULT_MODEL_ATTEMPTS` to `5` (exponential backoff sum exceeds the tests' hardcoded 3s timeout).
- `tools::task::tests`: 164 passed, **5 pre-existing failures** (`failed_background_task_does_not_persist_source_anchors`, `parallel_task_does_not_replay_a_read_only_branch_from_error_prose`, `parallel_task_does_not_retry_a_mutating_branch`, `parallel_task_preserves_successful_siblings_without_prose_driven_replay`, `task_child_run_step_budget_enforced`), also from the `DEFAULT_MODEL_ATTEMPTS=5` retry budget change and pre-existing step-budget fixture behavior. (A 6th failure initially triggered by our eager unknown-agent check on `background: true`, `background_setup_error_records_a_terminal_tracker_snapshot`, was fixed and verified passing.)

## Adversarial Review Findings
1. **Forged cancellation metadata boundary (`executor_tools.rs` / `receipts.rs`)**: Verified that `metadata_cannot_claim_native_cancellation_evidence` still holds because `cancelled_before_start` omits `command_cancelled: true` (resolving to `Failed` + `never_started`), while any tool setting `command_cancelled: true` still requires private `tools.context.cancellation_settled(exit_code)`.
2. **Background unknown-agent launch contract (`tools/task.rs`)**: Caught and fixed an interaction where eager unknown-agent rejection before `if params.background` bypassed background tracker terminalization.
3. **Lock held across `.await` (`fact_control_tests.rs`)**: Caught via `cargo clippy` (`MutexGuard` in new tokenization recovery test) and scoped before the subsequent `.await`.
4. **`parse_http_status` boundary safety (`error_display.rs`)**: Verified 2xx codes (`HTTP 200`), protocol versions (`HTTP 1.1`), and 4+ digit runs (`http 12345`) return `None`, and `"status "` retains precedence over `"http "`.

## Explicitly Not Claimed
- Did **not** run the full 6,153-test `aster-core` suite or full `aster-pager` suite; verification covered `aster-effect` in full, all affected `aster-core` / `aster-pager` modules, `aster-acp` `v912_seam` + `shipped_tui_e2e`, `cargo clippy` on all 4 crates, and full `cargo check --locked --workspace --all-targets`.
- Did **not** run against live third-party LLM endpoints (such as `kimi-01/K3.1 Pro`); tokenization failure, sanitization retry, and multi-stage compaction recovery were verified hermetically with deterministic mocks and wire-format tests.
- Did **not** verify native Windows or Linux runtime behavior on this macOS `aarch64-apple-darwin` host (only `cfg`-preserving portable Rust and macOS execution were exercised).
- Did **not** weaken background settlement invariants (`timeout` / signal `-1` / post-capture errors in `tools/builtin/background.rs`), `run_prepared_one` cancelled-after-preparation incompleteness in `crates/effect/src/coding.rs`, or `FileLog::try_writer_fence` fail-fast locking.
- Did **not** commit changes or modify pre-existing uncommitted repository files (`apps/studio`, version bump manifests, prior evidence directories).
