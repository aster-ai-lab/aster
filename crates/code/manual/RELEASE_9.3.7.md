# Core / ACP 9.3.7 and Aster CLI 0.4.7

`9.3.7` / `0.4.7` delivers the full-stack 100% Aster TUI audit (all 119/119
workspace runtime crates in `aster` ∪ `aster-acp`) alongside first-principles
interruption, goal-settlement, session-start, and resume-continuity hardening.

## Core and ACP

- **Session identity, Goal execution & ACP state-machine hardening** (`2b261b106`):
  - Honored and validated `_meta.sessionId` (UUID validation + fail-closed
    collision refusal) on `session/new` so `aster --session-id <UUID>` followed
    by `aster --resume <UUID>` round-trips cleanly across headless and TUI modes.
  - Added `AgentSession::goal_scope_sequences()` backed by cached `goal_facts()`
    instead of opening a second `FileLog` handle, eliminating `"fact log is busy
    in another instance"` lock races during Goal setup and cancellation.
  - Separated `has_unknown_tool_outcomes` from `has_unsettled_effects` in Goal
    interruption settlement and verification gating; retained `turn_permit`
    across the entire Goal slice loop (`drain_turn_with_output`); cancelled and
    settled runs on `gate.restore()` failure; preserved fail-closed cancel errors
    in `finish_prompt`; preserved `client_permissions` across `handle_prefix_fork`.
  - Scoped `ask_user` question budgets per run with poison-safe atomic slot
    reservation, rollback on `FileLog` failure, and `AlreadyTerminal` late-answer
    rejection; released `external_observation::DIRTY` and shell state on session
    close/delete; bounded `ToolQueueImageStash` (128) and `effect_isolation`
    `(source_root, source_revision, digest)` cache (1024); added RAII
    `ActiveGuard` in `aster-lane` so command panics never wedge single-concurrency
    lanes.
  - Prevented assistant prose headings from forging carried compaction
    obligations (`compaction_carry`) and aligned `compact_handoff` with
    CJK-weighted token estimation; added locked torn-tail WAL repair, atomic
    manifest sealing, and recovery wiring in `FileSessionStore` / `resume.rs`.
  - Hardened MCP sampling consent (fail-closed multi-session ambiguity check +
    bounded timeouts), moved MCP stdio `sampling/createMessage` off the stdout
    reader loop, and added RAII `PendingGuard`.
- **Tools, Sandbox, LLM providers, Workspace & Persistence** (`2b261b106`):
  - Added `ToolCapabilities::read_only()` and explicit `"command_started": false`
    on pre-start refusals/cancellations (`skill`, `background`, `generate_object`,
    `download`, `task`, `use_runtime_tasks`, `local_assets`, `plugin_tools`);
    wired `background` `tail` cancellation `select!`, zero-fact failed background
    child settlement, clearer `TASK_TOOL_DESCRIPTION` (`{"tasks":[...]}`), and
    post-gate `artifact_watch` / `mutation_fence`.
  - Implemented `ProcessHostBashSandbox::exec_cancellable`, raised
    `PROCESS_SETTLEMENT_MS` to 3s, and aligned outer cancel grace (`+ 1s`) above
    inner settle grace.
  - Bypassed HTTP 500 retries on deterministic prompt defects
    (`NonRetryableLlmError::is_non_retryable_body`), sanitized Anthropic
    NUL/empty content and SSE errors, added sanitized Gemini recovery
    classification (`from_status_with_display`), hardened Codex/Cursor 413/422 &
    `__parse_error`, and fixed `aster-circuit-breaker::trip` atomic ordering.
  - Excluded non-Git build/cache directories (`CACHEDIR.TAG`, Cargo `target/`,
    `.venv`/`pyvenv.cfg`, `.pytest_cache`/`.mypy_cache`/`.ruff_cache`, `.next`,
    `.gradle`, `__pycache__`, `.aster`) across `porcelain`, `manifest/scanner`,
    `aster-fsnotify`, and `aster-hunk-tracker`; deferred cold session-start
    catalog reconcile/manifest scans for quiet startup; fixed `aster-workspace`
    include/exclude glob polarity, `aster-codebase-graph` atomic cache locking,
    `aster-embedding` `duplicate_ratio()`/`rethreshold()`, `aster-memory`
    `spawn_blocking` SQLite offload + fenced claims, `aster-durable-memory`
    bounded journal reads + `busy_timeout = 5000`, `aster-office` bounded ZIP
    inflation, and `aster-use-browser` Drop + bounded pipe draining.
  - Stripped `Value::Call("env", _)` in AST before evaluating untrusted
    `.aster/config.acl` layers so host environment secrets cannot expand or leak
    prior to workspace trust admission.

## Aster CLI

- Ships the matched `aster 0.4.7` + `aster-acp 9.3.7` pair integrating
  `aster-core 9.3.7`, sharing `BUILD_ID`, `SHA256SUMS`, and offline Model2Vec
  `embedding/` assets.
- Fixed leader auto-spawn flags (`--aster-ws-url` / `--aster-ws-origin`,
  `aster` / `aster.exe`), `is_grok_process*` process matching, and Windows
  `cli_pair_update` zip path normalization + `.exe.old` self-replacement.
- Hardened `aster-pager`, `aster-pager-minimal`, `aster-pager-render`,
  `aster-ratatui-inline`, `aster-shell-terminal`, and `ordered_hashmap`:
  reconnect state & bounded draining, Minimal mode `Modal::Elicitation` and
  precedence parity, stale modal cleanup on reload/cancel/turn-end, atomic
  bounded signal/teardown terminal restore, lost-wakeup fix in
  `wait_for_terminal_exit`, reconciled `error_display` classifications, live
  task timer & goal status scrollback blocks, and elimination of unsafe
  `offset_from` / aliasing `&mut V` UB.
- Scrubbed `unified.jsonl` with `aster_secrets`, redacted secret-bearing
  `Debug` impls across `aster-auth`, `aster-login`, `aster-config-types`,
  `aster-otel`, and `aster-telemetry`, and hardened `aster-crash-handler`
  against re-entry aliasing UB, FD leaks (`O_CLOEXEC`), and Windows exclusive
  locking.

## Verification

- Full local macOS qualification (`2026-12-01-tui-100pct-audit/OUTCOME.md`):
  all 9 CI Python delivery/governance guards, `cargo fmt --all -- --check`,
  `cargo clippy --locked` (0 new warnings), `aster-effect` (184/184),
  `aster-core` qualification suites (307/307), `aster-acp --lib` (574/574),
  `aster --bin aster` (58/58), all 18 L2/L3 ACP stdio & real PTY TUI E2E suites
  (326/326 including `shipped_tui_e2e` 48/48 and `tui_913_hermetic` 11/11), and
  live real-model `kimi-01/k3.1-pro` E2E (`--session-id`/`--resume` round-trip
  and non-Git Cargo `/goal` under concurrent external writes).

## Delivery

Core remains a local Rust SDK. Core and ACP share version `9.3.7` and source tag
`aster-acp-v9.3.7`. Aster CLI uses `0.4.7` and source tag `aster-cli-v0.4.7`,
publishing the matched `aster` + `aster-acp` pair across macOS, Linux x86_64
and arm64 (glibc 2.31 plus static `linux-musl` and `linux-musl-arm64`),
`kylin-x86_64` alias, and Windows.

Both Core/ACP and CLI releases use `--latest=false` (desktop retains repository
Latest). `aster-cli-stable` and the compatibility `latest.json` on the desktop
Latest release are updated after publication.
[Release governance](../../../docs/release-governance.md)
