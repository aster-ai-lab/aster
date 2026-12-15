# Evidence: Main-Repo GitHub Issues #373, #374, #375 Remediation & Formal Verification (`9.4.10` / `0.5.11`)

- **Date**: 2026-12-15
- **Host**: macOS (`arm64`), pinned workspace Rust toolchain (`cargo --locked`)
- **Target Versions**: `aster-core 9.4.10`, `aster-acp 9.4.10`, `aster 0.5.11`

## Scope & Root Causes

1. **Issue #374 (`[Core] background 任务达到 1 小时上限后留下两项未决 obligation 并锁定会话`)**
   - Separated outer renewable deadline expiry (`drop(execution)` on opted-in `supports_background_execution()` backends with complete workspace observation) from unproven inner sandbox timeouts: outer deadline expiry now commits `BackgroundDisposition::TimedOut` with `ProcessSettlementBasis::BackendDropContract` (`process_settled: true`, `timed_out: true`, `output_complete: false`, `exit_code: null`), discharging both `background-evidence:<id>` and `workspace-child:<id>` in `background_terminal_settled()` while keeping `observation_incomplete`, lost output facts, and unproven inner sandbox timeouts strictly fail-closed.
   - Added configurable `execution_timeout_ms` (`1_000..=28_800_000` ms, default 1h, ceiling 8h) on `background start`, live `background extend`, `remaining_ms` + `<5m` expiry warning on `background tail`, and safe reuse of task names after a cleanly settled exit.
2. **Issue #375 (`[macOS][ACP] stdio 重连后，执行中的 never_replay 工具留下未决 obligation`)**
   - Raised `STDIO_CLOSE_TIMEOUT` in `crates/code/acp/src/bin/aster-acp.rs` from `12s` to `30s`, strictly above Core's `28s` worst-case session close ladder (`MEMORY_EXTRACTION_DRAIN_TIMEOUT` 5s + `background_tasks.close` <=6s + `CONFIRMATION_CANCEL_ALL_TIMEOUT` 1s + `QUEUE_DRAIN_TIMEOUT` 5s + `RUN_CANCEL_GRACE` 8s + `RUN_ABORT_GRACE` 3s), preventing graceful stdio EOF disconnects from terminating `aster-acp` before an executing `never_replay` tool finishes process teardown and appends its durable `Cancelled` `tool.result`.
   - Exposed `AgentSession::unresolved_effect_obligations()` and surfaced `unresolvedObligationIds` alongside `interruptedTurnUnresolvedTool` in `session/load` `_meta`, added `recovery.reconcileMethod: "aster/session/reconcile_effects/v1"` to structured `tool_effect_unresolved` errors, and referenced `/reconcile` in `UNRESOLVED_MUTATION` guidance while preserving fail-closed non-replay semantics on hard crashes.
3. **Issue #373 (`[ACP] 自动 verification 的父子超时冲突导致 tool_effect_unresolved 和 worker_join_failed`)**
   - Re-verified the existing hierarchical deadline, cancellation settlement, and unattended terminal classification fix (`TaskDeadlineSettlement.tla`, `deadline_formal_verification`, `task_deadline_settlement_regression`, and unattended ACP stdio E2E suites).

## Verification Commands & Observed Results

| Check | Command | Observed Result |
| --- | --- | --- |
| Format | `cargo fmt --all -- --check` | Pass |
| Diff hygiene | `git diff --check` | Pass |
| Release governance | `python3 tests/release_governance.py` | 20 passed, 0 failed |
| Paired build | `cargo build --locked -p aster -p aster-acp` | Pass (`aster 0.5.11`, `aster-acp 9.4.10`) |
| Clippy (`aster-core`, `aster-acp`) | `cargo clippy --locked -p aster-core --all-targets --no-deps` & `-p aster-acp` | Pass, 0 new warnings in touched files |
| Background + Formal BFS (#374) | `cargo test --locked -p aster-core --lib "tools::builtin::background::"` | 37 passed, 0 failed (includes `timeout_formal_verification`: exhaustive BFS + adversarial cross-product) |
| Stdio Settlement Formal BFS (#375) | `cargo test --locked -p aster-core --lib "fact_control::stdio_settlement_formal_verification::"` | 2 passed, 0 failed (exhaustive BFS + fact-log bisimulation) |
| Fact Receipts & Debt Fold | `cargo test --locked -p aster-core --lib "fact_control::receipts::tests::"` | 135 passed, 0 failed |
| Effect Reconciliation Formal | `cargo test --locked -p aster-core --lib "fact_control::effect_reconciled::formal_verification::"` | 3 passed, 0 failed |
| Task Deadline Formal (#373) | `cargo test --locked -p aster-core --lib "tools::task::deadline_formal_verification::"` | 2 passed, 0 failed |
| Memory Retention Close Ordering | `cargo test --locked -p aster-core --lib "agent_api::conversation_runtime::memory_retention_tests::"` | 17 passed, 0 failed |
| Task Deadline Regression (#373) | `cargo test --locked -p aster-core --test task_deadline_settlement_regression` | 3 passed, 0 failed |
| ACP Unit Tests | `cargo test --locked -p aster-acp --lib "permission_state_tests::"` / `"host_methods::"` / `"unattended::"` | 9 + 18 + 36 passed, 0 failed |
| ACP Stdio E2E (#373 & #375) | `cargo test --locked -p aster-acp --test session_lock_recovery_e2e` | 7 passed, 0 failed (includes graceful stdio EOF & hard `SIGKILL` mid-`never_replay` Bash E2E) |
| TUI PTY E2E | `cargo test --locked -p aster-acp --test tui_mouse_scroll_recovery_e2e` | 1 passed, 0 failed |

## Formal Artifacts

- [BackgroundTimeoutSettlement.tla](../../../../specs/tla/BackgroundTimeoutSettlement.tla) & `.cfg` ↔ `crates/code/core/src/tools/builtin/background/timeout_formal_verification.rs`
- [AcpStdioToolSettlement.tla](../../../../specs/tla/AcpStdioToolSettlement.tla) & `.cfg` ↔ `crates/code/core/src/fact_control/stdio_settlement_formal_verification.rs`
- [TaskDeadlineSettlement.tla](../../../../specs/tla/TaskDeadlineSettlement.tla) & `.cfg` ↔ `crates/code/core/src/tools/task/deadline_formal_verification.rs`

## Explicitly Not Claimed

- TLC JVM model-checker binary (`tlc`) is not installed on this macOS host; formal invariants are exhaustively verified via matching Rust BFS state-space model checkers cross-checked against production evaluators.
- Linux and Windows runtime behavior were not natively executed on this macOS `arm64` host.
- `tests/workspace_dependencies.py` requires Python 3.11+ (`tomllib`); this host only has system Python without `tomllib`.
- Desktop/Studio UI issues (`#311`, `#324–#327`, `#335–#336`, `#338`, `#340`, `#347`, `#354–#358`) belong to `apps/studio` / `apps/desktop` submodules and are outside this main-repo Core/ACP/CLI change.
- GitHub Actions release workflows depend on the locked `https://github.com/kense-labs/ksandbox.git` repository; see release status reported to the user.
