# Core / ACP / TUI Confirmation Timeout Lifecycle Hardening (Issue #394 Foundation)

Date: 2026-12-20
Host: macOS (`Darwin 27.2.0`, `arm64`), `rustc 1.97.1 (8bab26f4f 2026-07-14)`, `CARGO_INCREMENTAL=0`, Python 3.13 (`cpython-3.13-macos-aarch64-none`), TLC 1.7.4 (`TLC2 Version 2.19`, Eclipse Adoptium Java `21.0.13.1`).

## Open GitHub Issue Audit (`aster-ai-lab/aster`)

Queried `gh api "repos/aster-ai-lab/aster/issues?state=open&per_page=100"` on 2026-12-20:
- **Open issues**: 1 total — **`#394`**: `[Desktop] 等待用户确认超时后任务自动结束，缺少提示且无法在设置中调整等待时间`.
- Previously open Core/ACP/TUI issues (`#391`, `#392`, `#393`, `#389`, `#388`, `#379`) are already fixed and closed.
- Although `#394` is tagged `[Desktop]` and requires Desktop Settings UI + approval card UX in the private `apps/studio` submodule (so `#394` remains **OPEN**), auditing the full confirmation timeout stack exposed real blocking defects across **Aster Core**, **Aster ACP**, and **Aster TUI** that caused extended (`>30m`) and never-timeout (`0`) settings to be silently cut short at 30 minutes, omitted authoritative timeout metadata on outbound prompts, failed to signal agent-side timeout expiry to clients, and left stale permission prompts / truncated countdown badges in TUI.

## Root Causes & Implemented Fixes

### 1. Aster Core (`crates/code/core`)
- **`ask_user.rs`**: Added `NO_INTERACTIVE_WAIT_TIMEOUT_MS` (`u64::MAX`), `interactive_wait_ceiling(timeout_ms)` (disables ceiling on `u64::MAX`, honors explicit durations `>30m`, preserves the 30-minute safety floor for short legacy policy defaults), `wait_for_answer_with_timeout`, and `wait_for_answer_for_policy` (using overflow-safe `Instant::checked_add`).
- **`tool_confirmation.rs`**: Replaced the hardcoded 30-minute `DEFAULT_INTERACTIVE_WAIT_TIMEOUT` ceiling with `interactive_wait_ceiling(request.timeout_ms)` so 1h / 4h / 8h / custom durations and `u64::MAX` ("never expire") are actually honored; timeout rejection output now names the elapsed timeout in seconds.
- **`fact_control/executor_tools.rs`**: Skipped `tokio::time::timeout` when `timeout_ms == NO_INTERACTIVE_WAIT_TIMEOUT_MS` and included timeout duration in rejection copy.
- **`agent_api/conversation_runtime/recovery_support.rs`** & **`tools/builtin/ask_user_form.rs`**: Propagated the session's live `ConfirmationProvider` timeout policy to `ask_user` / `ask_user_form` waits and recovery-path confirmations (also emitting actual `policy.default_timeout_ms` on `AgentEvent::ConfirmationRequired` instead of `0`).
- **`agent_api/session_hitl.rs`** & **`agent_api/governance_facade.rs`**: Added `AgentSession::confirmation_policy()` and `AgentSession::set_confirmation_timeout_ms(timeout_ms)` for live atomic updates without restarting the session.

### 2. Aster ACP (`crates/code/acp`)
- **`agent/permission_ask.rs`**: Introduced invariant-bearing `ConfirmationTimeout` (`Seconds(u64)` | `Never`) with fail-closed wire parsing (`null` / `0` => `Never`, positive integer => `Seconds(n)`, rejecting negative/float/string/bool/array/object). Stopped wrapping `Never` in `tokio::time::timeout(Duration::from_secs(u64::MAX), ...)`. Attached `_meta["aster/confirmationTimeout"]` (`{ timeoutSecs, neverExpires }`) on outbound `session/request_permission` (tool and question asks).
- **`agent/permission_state.rs`**, **`agent/protocol.rs`**, **`agent/host_methods.rs`**, **`tests/fixtures/acp_wire_surface_v1.json`**, **`PROTOCOL.md`**: Added per-session timeout storage preserved across posture switches and model replacements, accepted `_meta["aster/confirmationTimeoutSecs"]` on `session/new`, `session/load`, and `session/prompt`, added `HostMethod::ConfirmationTimeout` (`aster/session/confirmation_timeout`), and synchronized updates atomically to Core's `ConfirmationPolicy`.
- **`form_request.rs`** & **`agent/turn.rs`**: Added `request_form_in_session_with_timeout` so `_aster/form/request` honors the session's configured timeout (including `None` for never-expire) and carries `_meta["aster/confirmationTimeout"]`.
- **`agent/emit.rs`** & **`agent/permission_ask.rs`** & **`agent/turn.rs`**: Emitted a terminal `ToolCallUpdate(Failed)` carrying `_meta["aster/confirmationTimedOut"]` (`{ toolCallId, toolName, timeoutSecs, reason, message }`, preserving full `notification_meta` / `promptId`) whenever a permission, question, or form times out unanswered.

### 3. Aster TUI (`crates/terminal/crates/codegen/aster-pager`)
- **`acp/meta.rs`**: Added `CONFIRMATION_TIMEOUT_META_KEY`, `CONFIRMATION_TIMED_OUT_META_KEY`, and typed `ConfirmationTimedOutMeta` parsed into `NotificationMeta`.
- **`views/permission_view.rs`** & **`app/acp_handler/permissions.rs`**: Parsed `_meta["aster/confirmationTimeout"]` into `PermissionTimeoutState` and rendered live remaining time (`[30m left]`, `[45s left]`, `[no timeout]`) on the permission card title row. Fixed title-row badge reservation (with a 16-column minimum title guard) so long file-path titles no longer push risk and countdown badges off-screen.
- **`app/dispatch/permissions.rs`** & **`app/acp_handler/mod.rs`**: Added `expire_permission_by_tool_call_id`, wired into live `SessionNotification` handling, to selectively evict only the timed-out prompt from `permission_queue`, preserve other queued prompts, restore the stashed composer/pane when the queue empties, and record a clear system notice explaining the timeout cause and continue/retry path.
- **`app/acp_handler/form.rs`** & **`app/acp_handler/form/tests.rs`**: Admitted optional `_meta` on `_aster/form/request` while preserving `#[serde(deny_unknown_fields)]` for all other unknown fields so native TUI forms seamlessly accept `_meta["aster/confirmationTimeout"]`.

## Verification Evidence

### Unit & Regression Tests
1. **Red reproduction before Core fix**:
   - `cargo test --locked -p aster-core --lib tool_confirmation::tests -- --nocapture`
   - Result: `6 passed; 2 failed` (`extended_confirmation_timeout_survives_default_thirty_minute_ceiling` and `never_timeout_confirmation_survives_twenty_four_hours_until_answered` failed at 30m before fix).
2. **Core unit + virtual-clock tests (post-fix)**:
   - `cargo test --locked -p aster-core --lib -- tool_confirmation::tests ask_user::tests tools::builtin::ask_user::tests agent_api::tests::timeouts`
   - Result: `29 passed; 0 failed; 0 ignored` (0.06s).
3. **ACP unit + wire-surface golden + host-method + form timeout tests**:
   - `cargo test --locked -p aster-acp --lib -- permission_ask approval_deadline form_request host_methods::tests unanswered_asks_fail_closed_at_the_deadline`
   - Result: `34 passed; 0 failed; 0 ignored` (2.97s).
4. **TUI (`aster-pager`) unit + render + selective-eviction tests**:
   - `cargo test --locked -p aster-pager --lib -- permission_view::tests acp::meta::tests dispatch::tests::permissions acp_handler::tests::permissions acp_handler::tests::interactions`
   - Result: `147 passed; 0 failed; 0 ignored` (1.64s).
   - Post title-badge reservation fix re-check: `cargo test --locked -p aster-pager --lib -- permission_view::tests dispatch::tests::permissions` -> `90 passed; 0 failed; 0 ignored` (0.93s).

### End-to-End Tests (Real Binaries)
5. **Real `aster-acp` binary stdio E2E (`confirmation_timeout_stdio_e2e`)**:
   - `cargo test --locked -p aster-acp --test confirmation_timeout_stdio_e2e -- --nocapture`
   - Result: `1 passed; 0 failed` (3.22s). Verified `session/new` with `_meta["aster/confirmationTimeoutSecs"] = 1`, outbound `_meta["aster/confirmationTimeout"]`, unanswered 1s expiry emitting `_meta["aster/confirmationTimedOut"]` without executing `write`, live `aster/session/confirmation_timeout` update to `0` (`neverExpires: true`) on the same session, and follow-up retry waiting `1.6s` (> old 1s limit) then approving and writing to disk.
6. **Real `aster-acp` protocol conformance stdio E2E (`acp_conformance_stdio`)**:
   - `cargo test --locked -p aster-acp --test acp_conformance_stdio`
   - Result: `15 passed; 0 failed` (6.02s).
7. **Real shipped `aster` + `aster-acp` live PTY E2E (`shipped_tui_e2e`)**:
   - `cargo build --locked --bin aster --bin aster-acp` (`aster 0.5.19`, `aster-acp 9.4.16`)
   - `cargo test --locked -p aster-acp --test shipped_tui_e2e -- shipped_tui_permission_ --nocapture`
   - Result: `2 passed; 0 failed` (9.96s):
     - `shipped_tui_permission_reject_and_cancel_skip_the_side_effect ... ok`
     - `shipped_tui_permission_timeout_evicts_prompt_and_explains_cause ... ok` (verified live countdown badge on long file-path title, automatic eviction after 2s `ASTER_PERMISSION_ASK_TIMEOUT_SECS=2`, visible `timed out after 2 seconds` notice, and `side-effect.txt` never written).
   - Native form `_meta` compatibility follow-up:
     - `cargo test --locked -p aster-pager --lib -- acp_handler::form::tests` -> `5 passed; 0 failed; 0 ignored` (0.40s).
     - `cargo test --locked -p aster-acp --test shipped_tui_e2e -- shipped_native_form_submit_cancel_and_reject shipped_tui_permission_timeout_evicts_prompt_and_explains_cause --nocapture` -> `2 passed; 0 failed` (12.90s).

### Formal Verification (TLA+ / TLC 1.7.4)
- Spec: `docs/evidence/code/2026-12-20-confirmation-timeout/ConfirmationTimeoutLifecycle.tla` + `.cfg`
- Command:
  ```bash
  target/aster-formal-tools/temurin/Contents/Home/bin/java -XX:+UseParallelGC \
    -cp target/aster-formal-tools/tla2tools-1.7.4.jar tlc2.TLC \
    -workers auto -cleanup -metadir /tmp/tlc-confirmation-timeout-v2 \
    -config docs/evidence/code/2026-12-20-confirmation-timeout/ConfirmationTimeoutLifecycle.cfg \
    docs/evidence/code/2026-12-20-confirmation-timeout/ConfirmationTimeoutLifecycle.tla
  ```
- Result: **Model checking completed. No error has been found.**
  - `8,394` states generated, `2,031` distinct states found, search depth `11`, `0` deadlocks.
  - `8,124` total distinct states across `4` temporal property branches.
  - 8 safety invariants verified: `TypeOK`, `CoreAndAcpTimeoutSynced`, `NeverModeNeverTimesOut`, `NoToolExecutionWithoutApproval`, `StashedComposerMatchesQueue`, `NoStaleEntryAfterTimeoutDelivery`, `OtherQueuedPromptsPreserved`, `NoStaleDialogAfterTurnEnd`.
  - 2 temporal liveness properties verified: `TimeoutEventuallyClearsEntryAndExplains`, `BoundedPendingEventuallySettles`.
- Non-vacuity negative check: mutating `coreCeiling` to remain hardcoded at `"30m"` (modeling the pre-fix Core bug) caused TLC to immediately report a counterexample violating `CoreAndAcpTimeoutSynced` (`acpTimeout = "4h"`, `coreCeiling = "30m"`).

### Static Analysis, Formatting & CI Policy Gates
- `rustfmt --edition 2021 --check` on all changed/added Core & ACP files: passed.
- `rustfmt --edition 2024 --check` on all changed/added `aster-pager` files: passed.
- `git diff --check`: passed.
- `cargo clippy --locked -p aster-core -p aster-acp -p aster-pager --all-targets --no-deps`: **0 clippy warnings** on all modified/added lines (fixed 2 initial `manual_is_multiple_of` lints in `permission_ask.rs`, then re-verified clean). Pre-existing unrelated warnings in untouched functions/files remain unchanged.
- Python 3.13 CI gates:
  - `tests/workspace_dependencies.py`: 8/8 OK
  - `tests/release_governance.py`: 20/20 OK
  - `tests/cli_release_workflow.py`: 24/24 OK
  - `tests/code_release_workflow.py`: 7/7 OK
  - `tests/line_endings.py`: 6/6 OK

## Explicitly not claimed

- **Desktop / Studio UI (`apps/studio`)**: The Desktop-specific items requested in `#394` (Desktop Settings dropdown/custom input for 30m/1h/4h/8h/never/custom, replacing `MEMBER_ANSWER_WAIT` in `apps/studio/src-tauri/src/agent_plane/turns.rs`, Desktop approval card countdown/disabled state, and Desktop retry/continue button) were **not** modified here because `apps/studio` is a separate private submodule outside the Core/ACP/TUI scope of this task. Issue `#394` therefore stays **OPEN**.
- **Native Windows / Linux runtime execution**: All local checks ran natively on macOS `arm64` (`Darwin 27.2.0`). Native Linux and Windows runtime behavior is verified via GitHub Actions CI after push (`Qualify aster`, `Qualify aster-cli`, `Cross-platform text`, `Rust`), not executed natively on this host.
- **New binary release tags**: No new release tags (`aster-acp-v*` / `aster-cli-v*`) were published as part of this commit unless explicitly requested.
