# Transport, Provider, Observability & Goal Resilience Deep Optimization + Formal Verification

- Date: 2026-12-14
- Host: macOS (arm64 / Apple Silicon), Rust workspace pinned toolchain (`--locked`)
- Scope: `aster-core` (`retry`, `llm::http`, `llm::codex_login`, `llm::codex_login::account`, `llm::cursor_account`, `llm::openai`, `llm::anthropic`, `llm::gemini`, `llm::zhipu`, `llm::factory`, `llm::error`, `llm::mod`, `llm::resilience_formal_verification`, `agent::llm_invoker`, `agent::llm_invoker::fact_governance`, `agent_api::conversation_runtime::owned_launch`, `fact_control::model_call`, `run`) and `aster-acp` (`agent`, `agent::emit`, `agent::protocol`, `agent::goal_ext`, `agent::goal_tests`, `tests/transport_resilience_e2e.rs`), plus formal specs (`specs/tla/TransportGoalResilience.{tla,cfg}`, `docs/formal/transport_goal_resilience_spec.md`) and paired release install (`~/.local/bin/aster` + `~/.local/bin/aster-acp`).

## Deep First-Principles Optimizations Implemented

1. **Cross-Platform Crash-Free Proxy, Runtime Pool/Proxy Self-Healing & HTTP/2 Keepalive (`crates/code/core/src/llm/http.rs`, `crates/code/core/Cargo.toml`)**
   - Enabled `reqwest` `"socks"` feature in `aster-core` (`Cargo.lock` unchanged under `--locked`).
   - Added `all_proxy` / `ALL_PROXY` fallback after `http_proxy` / `https_proxy` (supporting `http://`, `https://`, `socks5://`, `socks5h://`).
   - Added crash-free OS system proxy fallback (`scutil --proxy` on macOS, WinINET registry on Windows; bypassed in `#[cfg(test)]` and via `ASTER_DISABLE_SYSTEM_PROXY=1`; automatically protects `localhost,127.0.0.1,::1` + OS exception hosts + `NO_PROXY` without invoking reqwest's `system-configuration` FFI).
   - Made managed `ReqwestHttpClient` instances self-healing (`refresh_transport_after_failure`, 2s anti-stampede cooldown, rebuilt off the async executor via `tokio::task::spawn_blocking`) so transport failures discard poisoned connection pools and pick up runtime proxy changes automatically before the next retry.
   - Enabled HTTP/2 keepalive (`http2_keep_alive_interval = 20s`, `http2_keep_alive_timeout = 10s`) and added typed `is_transient_connection_reset()` + bounded `TransientResetBudget` (max 3 retries, delay capped at 4s ±25% jitter; 0 retries when `RetryConfig::disabled()` or on `ConnectionRefused` / DNS / `Cancelled`), preserving `is_hard_connect_failure()` untouched.

2. **Full Provider Retry, Codex SSE Classification & 401 Local Auth Hot-Reload (`codex_login.rs`, `codex_login/account.rs`, `cursor_account.rs`, `openai.rs`, `openai/streaming.rs`, `anthropic.rs`, `gemini/transport.rs`, `factory.rs`, `zhipu.rs`, `llm_invoker.rs`)**
   - Wired `RetryConfig` + `with_retry_cancellable` + `TransientResetBudget` across **every** provider client (`codex`, `openai-responses`, `cursor`, `openai`, `anthropic`, `gemini`).
   - Added structured chunk-error logging and `classify_codex_sse_error()` in `CodexLoginClient`: SSE `response.failed` / `error` frames carrying `context_length_exceeded`, `insufficient_quota`, `invalid_api_key`, or `invalid_request_error` propagate via `LlmClient::take_last_stream_error()` into `fact_governance.rs` and `model_call.rs` as typed `NonRetryableLlmError` (triggering immediate context compaction or fail-closed error instead of blind retries), while transient `server_error` frames remain retryable.
   - Added single-shot 401 local auth reload (`reload_fresh_token_for_account` reading `~/.codex/auth.json` when `reload_local_auth` is enabled on account-backed `Codex` clients, sharing the refreshed token via `Arc<RwLock<String>>` across forked sessions, and failing closed after at most one reload).

3. **End-to-End Live Retry Observability (`retry.rs`, `owned_launch.rs`, `model_call.rs`, `emit.rs`, `protocol.rs`)**
   - Added `current_retry_observer()` and `maybe_with_retry_observer()` in `retry.rs` and propagated the active `RetryObserver` across both `owned_launch.rs` and `model_call.rs` worker spawns so retries inside governed turns and `/goal` slices never silently drop `RetryNotice`s.
   - Wrapped `handle_goal` in `protocol.rs` with `provider_retry_forwarder` + `with_retry_observer`, and introduced `ProviderRetryForwarder::finish()` with a oneshot stop+drain handle (and no-op fast path when no ACP client is attached) so live `retry_state` updates stream to TUI/Studio without any hang risk when detached tasks unwind.

4. **Typed Transient Failure Tracking & Bounded Goal Auto-Recovery (`llm/error.rs`, `run.rs`, `fact_governance.rs`, `model_call.rs`, `agent.rs`, `goal_ext.rs`)**
   - Extended `RetryableProviderFailure` with typed `HttpClientError::Transport` (`ConnectionReset` & retryable transport), `StreamEndedBeforeResponse`, `CodexStreamClosedError`, and `RetryableProviderFailure::timeout()` (recorded on `model_call.rs` LLM idle timeouts).
   - Cleared stale `RunStore::provider_failure` on `StreamEvent::Done` and on non-retryable model failures.
   - Enabled bounded Goal auto-recovery in `AsterCodeAgent::handle_goal` (max 3 consecutive recoveries, cancellable `5s / 10s / 20s` backoff, reset on slice success) strictly gated on `reconcile_goal_slices().is_ok() && run_provider_failure.is_some() && report.can_advance && !cancelled`.

5. **Eliminate Redundant Same-Protocol Leg-2 Fallback, Concurrent SSE Error Races & Remaining Observer Gaps (`llm/mod.rs`, `llm/codex_login.rs`, `llm/cursor_account.rs`, `llm/zhipu.rs`, `agent/llm_invoker.rs`, `agent/llm_invoker/fact_governance.rs`, `fact_control/model_call.rs`)**
   - Added `LlmClient::has_distinct_non_streaming_fallback(&self) -> bool` (default `true`, forwarded through `LlmInvoker` and `ZhipuClient`, overridden to `false` on `CodexLoginClient` and `CursorAccountClient` where `complete_cancellable` reuses the same SSE endpoint). Short-circuited Leg-2 fallback in `fact_governance.rs`, `model_call.rs::complete_detached`, and `model_call.rs::read_model_response` when `false`, preventing duplicate `admit_leg` facts and redundant connection-reset replays.
   - Replaced the single shared `CodexLoginClient::last_stream_error` mutex with per-call `StreamErrorSlot` slots (`complete_cancellable` uses a private slot; `complete_streaming` registers a bounded `VecDeque<StreamErrorSlot>` capped at 16), preventing concurrent streams on one unforked client from clobbering each other's terminal SSE error classification.
   - Propagated `current_retry_observer()` via `maybe_with_retry_observer` into the non-governed `model_call.rs` worker spawn (`tokio::spawn(read_model_response(...))`).

6. **Formal Verification (`specs/tla/TransportGoalResilience.{tla,cfg}`, `docs/formal/transport_goal_resilience_spec.md`, `crates/code/core/src/llm/resilience_formal_verification.rs`)**
   - Authored TLA+ specification and exhaustive Rust BFS state-space verifier + Kahn topological DAG acyclicity proof across both `has_distinct_fallback = false` (verifying `reached_leg2 == 0`) and `has_distinct_fallback = true` (verifying `reached_leg2 > 0`), verifying all **11 safety and liveness/termination invariants** (including `InvTransportRefreshedOnReset`, `InvRetryObservability`, and `InvNoRedundantSameProtocolFallback`) with 0 counterexamples and 0 livelock cycles.

## Verification Commands & Actual Results

| Check | Command | Result |
| --- | --- | --- |
| Formatting & diff hygiene | `git diff --check && cargo fmt --all -- --check` | Pass (exit 0) |
| HTTP transport, proxy, OS parser & runtime proxy hot-reload tests | `cargo test --locked -p aster-core --lib "llm::http::"` | **43 passed**, 0 failed |
| Codex retry, SSE classification, concurrent error isolation & 401 hot-reload tests | `cargo test --locked -p aster-core --lib "llm::codex_login::"` | **27 passed**, 0 failed, 1 ignored (`live_account_smoke`) |
| Cursor retry & `TransientResetBudget` tests | `cargo test --locked -p aster-core --lib "llm::cursor_account::"` | **46 passed**, 0 failed |
| LLM error taxonomy & `RetryableProviderFailure` tests | `cargo test --locked -p aster-core --lib "llm::error::"` | **10 passed**, 0 failed |
| Formal verification (Transport, Observability, Fallback & Goal resilience BFS + DAG, 11 invariants) | `cargo test --locked -p aster-core --lib "llm::resilience_formal_verification::"` | **1 passed**, 0 failed (0.11s) |
| Formal verification (Session lock & effect reconciliation BFS) | `cargo test --locked -p aster-core --lib "fact_control::effect_reconciled::formal_verification::"` | **3 passed**, 0 failed (0.58s) |
| Model call error & detached fallback unit tests | `cargo test --locked -p aster-core --lib "fact_control::model_error_tests::"` | **5 passed**, 0 failed |
| ACP Goal suite (transient auto-recovery + 401 fail-closed + orphan reconcile) | `cargo test --locked -p aster-acp --lib "agent::goal_tests::"` | **26 passed**, 0 failed, 2 ignored |
| Real-binary ACP E2E (TCP `SO_LINGER(0)` RST, `openai-responses` RST without redundant Leg-2 fallback + live `retry_state`, silent headers timeout, `/goal` 503 recovery, `/goal` 401 fail-closed) | `cargo test --locked -p aster-acp --test transport_resilience_e2e` | **5 passed**, 0 failed (8.81s) |
| Real-binary ACP E2E (session lock, queue ack, reconcile, corrupted log) | `cargo test --locked -p aster-acp --test session_lock_recovery_e2e` | **3 passed**, 0 failed (3.59s) |
| Lint | `cargo clippy --locked -p aster-core -p aster-acp --all-targets --no-deps` | Pass (exit 0; 0 warnings in modified/new code) |
| Paired release build & atomic install | `PROTOC=$HOME/.local/bin/protoc cargo build --locked --release -p aster -p aster-acp` + install to `~/.local/bin/{aster,aster-acp}` | Pass (`aster-cli-pair-v1:6fd6117b84cc7c45128965e6ba5c32dcc50b8aa7:aarch64-apple-darwin`, updated 2026-12-14 18:10) |

**Total executed & passing in this final pass: 169 passed, 0 failed** (3 pre-existing ignored).

## Explicitly Not Claimed

- `tlc` (TLA+ Java model checker) is not installed on this host (`tlc not found`); formal verification was machine-checked via the paired exhaustive Rust BFS + Kahn DAG acyclicity verifier alongside the TLA+ specification.
- `tests/workspace_dependencies.py` was not executed on this host because system `python3` is Python 3.9.6 without stdlib `tomllib`.
- Native Windows and Linux runtime tests were not executed on this macOS arm64 host (macOS/Windows proxy parsers were unit-tested hermetically on macOS).
- Live external requests to `https://chatgpt.com/backend-api/codex/responses` and `live_account_smoke` were not executed; all E2E tests used real loopback TCP sockets and the real `aster-acp` binary.
- Desktop `apps/studio` was not rebuilt; only the paired CLI binaries (`~/.local/bin/aster` + `~/.local/bin/aster-acp`) were rebuilt and installed.
