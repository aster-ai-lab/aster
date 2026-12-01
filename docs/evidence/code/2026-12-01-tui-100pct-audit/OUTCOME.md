# Outcome: Aster TUI 100% Full-Stack Audit & First-Principles Hardening

## Scope & Machine-Verified Coverage Closure

- Audited the exact workspace dependency union of `aster` (106 workspace crates) ∪ `aster-acp` (28 workspace crates; 15 shared) = **119 / 119 runtime crates** (`cargo metadata --format-version 1 --no-deps`), plus test infrastructure (`aster-pager-pty-harness`, `aster-test-support`) and 18 ACP/TUI integration & PTY E2E suites.
- Classification across all 119 crates:
  - **28 crates `Fixed-Verified`**: all confirmed P0/P1 structural defects across Domains D1–D10 fixed at root cause with focused hermetic regression tests.
  - **18 crates `Deferred-P2`**: non-blocking P2 follow-ups recorded without silent scope expansion.
  - **73 crates `Audited-Clean`**: audited clean against all 8 first-principles defect classes (Class A–H).
- Complete per-crate ledger archived in `aster_tui_119crate_audit_ledger.md`.

## Key P0/P1 Root-Cause Fixes Included

1. **D1 / D10 (`aster`, `aster-shell`, `aster-shell-base`, `aster-auth`, `aster-login`, `aster-config-types`, `aster-otel`, `aster-telemetry`, `aster-crash-handler`, `aster-core` config, `aster-acp` config)**:
   - Fixed leader auto-spawn flags (`--aster-ws-url` / `--aster-ws-origin`, `aster` / `aster.exe`) and `is_grok_process*` executable name matching (`aster*` / `grok*`).
   - Fixed Windows `cli_pair_update` zip path normalization (`/`) and `.exe.old` rename-aside self-replacement.
   - Stripped `Value::Call("env", _)` in AST before evaluating untrusted `.aster/config.acl` layers (`CodeConfig::from_layer_acls` / `from_untrusted_acl`), preventing host secret exfiltration before trust admission.
   - Scrubbed `unified.jsonl` `msg` and `ctx` with `aster_secrets` on emit/ingest/snapshot; added redacted `Debug` impls with synthetic-secret tests across `aster-auth`, `aster-login`, `aster-config-types`, `aster-otel`, and `aster-telemetry`.
   - Eliminated Unix/Windows crash-handler `CRASH_BUF` re-entry aliasing UB (sibling signal masking + atomic `CRASH_FD`/`CRASH_HANDLE` swap), added `O_CLOEXEC` and `alarm(3)`, and allowed shared Windows `CreateFileW` access.
2. **D2 / D3 (`aster-pager`, `aster-pager-minimal`, `aster-pager-render`, `aster-ratatui-inline`, `aster-shell-terminal`, `ordered_hashmap`)**:
   - Set `reconnect_pending` across `ConnectionStatus::Reconnecting` / `Failed` and bounded event-loop draining to stop outbound prompt loss and hung RPC leaks.
   - Added `Modal::Elicitation` to `aster-pager-minimal` and aligned modal precedence with `key_owner.rs`.
   - Added `clear_turn_acp_interactions()` on reload/cancel/turn-end while distinguishing user cancel (`AskUserQuestionExtResponse::Cancelled`) from cross-client dismissal.
   - Made signal-path terminal restoration atomic (`TERMINAL_OWNED.swap`) and bounded (`run_bounded_teardown`), and bounded legacy exit drain while skipping when reader is alive.
   - Fixed lost-wakeup infinite hang in `aster-shell-terminal::wait_for_terminal_exit` (`pin!` + `.enable()` before lock).
   - Fixed `error_display` classification for `"Tool execution needs reconciliation"`, `WireErrorType::Auth` / 401, and `"goal.evidence_stale"` while preserving Aster's hidden `/transcript` contract.
   - Eliminated unsafe `offset_from` UB in `aster-pager-render/src/render/wrapping.rs` and aliasing `&mut V` UB in `ordered_hashmap/src/lib.rs`, and added `align_of` assertion + `SAFETY:` contract in `aster-ratatui-inline/src/terminal.rs`.
3. **D4 / D5 (`aster-acp`, `aster-core`, `aster-lane`)**:
   - Honored & validated `_meta.sessionId` (UUID + duplicate refusal) on ACP `session/new` and enforced match in `aster-pager` headless mode (fixes `--session-id` -> `--resume` round-trip).
   - Made `external_observation::DIRTY` poison-safe and released session observation/shell state on close/delete.
   - Added `AgentSession::goal_scope_sequences()` using cached `goal_facts()` so `aster-acp` never opens a second `FileLog` handle (eliminates `"fact log is busy in another instance"` race in `shipped_tui_e2e`).
   - Hardened `stream_turn` (`gate.restore()` cleanup), `finish_prompt` (preserve fail-closed cancel error), `handle_goal` (retain `turn_permit` across slice loop), `handle_prefix_fork` (preserve `client_permissions`), and `sampling_consent` (fail-closed multi-session check + bounded timeouts).
   - Fixed `ask_user` poison-safe atomic budget slot + rollback + `AlreadyTerminal` rejection, `tool_execution_runtime` outer settle grace (`+ 1s`), `aster-lane` RAII `ActiveGuard` panic slot recovery, `compaction_carry` ignoring assistant prose headings, `compact_handoff` CJK token estimation, bounded `ToolQueueImageStash` (128), and `effect_isolation` `(source_root, source_revision, digest)` keying (bounded to 1024).
4. **D6 / D7 (`aster-core` tools/mcp/llm/sandbox, `aster-acp` local_assets/plugin_tools, `aster-circuit-breaker`, `aster-office`, `aster-use-browser`)**:
   - Added `ToolCapabilities::read_only()`, explicit `"command_started": false` on pre-start refusals/cancels, `background` `tail` cancellation `select!`, `TASK_TOOL_DESCRIPTION` `{"tasks":[...]}` clarity, zero-fact failed background child settlement, post-gate `artifact_watch` / `mutation_fence`, and cancelled plugin exit codes.
   - Mapped MCP projection errors to `ToolOutput::error`, added RAII `PendingGuard`, and moved `sampling/createMessage` off the stdio stdout reader loop.
   - Implemented `ProcessHostBashSandbox::exec_cancellable`, raised `PROCESS_SETTLEMENT_MS` to 3s, and added unowned kill fallback.
   - Fixed LLM deterministic 500 body bypass (`is_non_retryable_body`), Anthropic NUL/empty sanitization & stream error propagation, Gemini sanitized-display classification (`from_status_with_display`), Codex/Cursor 413/422 & `__parse_error`, and `aster-circuit-breaker::trip` atomic release order.
   - Bounded `aster-office` ZIP part inflation via `Read::take(max_part_bytes + 1)` and added `Drop` + bounded pipe drain to `aster-use-browser`.
5. **D8 / D9 (`aster-core` store/porcelain/manifest, `aster-acp` resume/extensions/worktree, `aster-workspace`, `aster-fsnotify`, `aster-codebase-graph`, `aster-hunk-tracker`, `aster-embedding`, `aster-memory`, `aster-durable-memory`)**:
   - Added locked torn-tail WAL repair, atomic artifact manifest sealing, locked RMW saves, and recovery wiring into `resume.rs` and `extensions.rs`.
   - Fixed inverted `aster-workspace` `walk.rs` include/exclude globs without overriding `.gitignore`, `aster-fsnotify` linked-worktree/Windows VCS paths + `.require_git(false)` + macOS submodule canonicalization, `aster-codebase-graph` cache-dir atomic lock + atomic save + relative/absolute fix, `porcelain`/`manifest`/`aster-hunk-tracker` non-Git cache & `.aster` filtering, `aster-embedding` `duplicate_ratio`/`rethreshold` + chunk cancel check, `aster-memory` lost-wakeup + fenced claim + `spawn_blocking` SQLite offload, and `aster-durable-memory` bounded journal reads + `busy_timeout = 5000` + removal of `eprintln!`.

## Observed Verification Results (`aarch64-apple-darwin`, `rustc 1.97.1`)

### L1 — Unit Tests, Format, Clippy & Python Delivery/Governance Guards
- `cargo fmt -p aster -p aster-effect -p aster-core -p aster-acp -- --check`: **0 diffs (exit 0)**
- `git diff --check`: **0 issues (exit 0)**
- `cargo clippy --locked` across all 28 modified crates (`--no-deps`): **exit 0, 0 new warnings on changed lines**
- Python CI contract guards (`python3.12`):
  - `tests/workspace_dependencies.py`: **7 passed, 0 failed**
  - `tests/code_release_workflow.py`: **7 passed, 0 failed**
  - `tests/studio_checkout.py`: **1 passed, 0 failed**
  - `tests/cli_pair_delivery.py`: **23 passed, 0 failed**
  - `tests/cli_pair_identity.py`: **3 passed, 0 failed**
  - `tests/aster_cli_linux.py`: **28 passed, 0 failed**
  - `tests/cli_musl.py`: **2 passed, 0 failed**
  - `tests/cli_release_workflow.py`: **23 passed, 0 failed**
  - `tests/release_governance.py`: **18 passed, 0 failed**
- Crate unit test suites:
  - `aster --bin aster -- --test-threads=4`: **58 passed, 0 failed** (incl. 13/13 `cli_pair_update`)
  - `aster-effect` (lib + 9 integration targets): **184 passed, 0 failed, 1 ignored**
  - `aster-core` `qualify-code.yml` suites (`feedback`, `convergence`, `compaction`/`confirmation_snapshot`/`final_delivery`/etc., `host_access`): **307 passed, 0 failed, 5 ignored**
  - `aster-core` focused audit modules (incl. 4 re-verified fixed tests): **1444 passed, 0 new failures** (6 pre-existing HEAD failures documented separately below)
  - `aster-acp --lib`: **574 passed, 0 failed, 10 ignored**
  - `aster-pager --lib` focused modules (`error_display`, `teardown_fence`, `signal_handler`, `reconnect`, `interactions`, `app_view_tests`, `unresolved_effect_recovery`, `minimal::`): **179 passed, 0 failed, 1 ignored**
  - `aster-auth`: **8 passed, 0 failed**
  - `aster-circuit-breaker`: **71 passed, 0 failed**
  - `aster-codebase-graph`: **52 passed, 0 failed**
  - `aster-config-types`: **77 passed, 0 failed**
  - `aster-crash-handler`: **15 passed, 0 failed**
  - `aster-durable-memory`: **63 passed, 0 failed**
  - `aster-embedding`: **23 passed, 0 failed**
  - `aster-hunk-tracker`: **171 passed, 0 failed**
  - `aster-lane`: **403 passed, 0 failed**
  - `aster-login`: **477 passed, 0 failed, 1 ignored**
  - `aster-otel`: **24 passed, 0 failed**
  - `aster-pager-minimal`: **100 passed, 0 failed**
  - `aster-shell-terminal`: **80 passed, 0 failed**
  - `aster-telemetry`: **283 passed, 0 failed**
  - `aster-use-browser`: **23 passed, 0 failed, 2 ignored**
  - `ordered_hashmap`: **1 passed, 0 failed**
  - `aster-office --lib package_tests`: **12 passed, 0 failed**
  - `aster-shell-base --lib is_grok_process`: **2 passed, 0 failed**
  - `aster-workspace --lib file_system::walk`: **4 passed, 0 failed** (`fs_notify::tests::file_write_is_broadcast_as_fs_changed` also verified **1 passed, 0 failed** standalone)
  - `aster-fsnotify --lib`: **114 passed** (including `only_an_undeclared_checkout_is_another_workspace` fixed and `test_per_dir_watch_count_excludes_ignored_and_git_internals` verified passing standalone in 14.96s)

### L2 & L3 — Fresh Paired Build + All 18 ACP Stdio & Real PTY TUI E2E Suites (`--test-threads=1`)
Build command: `cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp` (exit 0)
- `acp_conformance_stdio`: **15 passed, 0 failed**
- `deloop_real_llm`: **51 passed, 0 failed, 3 ignored**
- `deloop_generalization_real_llm`: **51 passed, 0 failed, 1 ignored**
- `shell_bypass_learning`: **2 passed, 0 failed**
- `memory_management`: **1 passed, 0 failed**
- `memory_canonical_stdio`: **1 passed, 0 failed**
- `protocol_commands_stdio`: **12 passed, 0 failed**
- `workspace_layer_trust_stdio`: **2 passed, 0 failed**
- `unattended_e2e`: **35 passed, 0 failed**
- `v912_seam`: **13 passed, 0 failed, 1 ignored**
- `goal_resilience_e2e`: **4 passed, 0 failed**
- `client_fs_stdio`: **6 passed, 0 failed**
- `approval_rules_stdio`: **2 passed, 0 failed**
- `startup_error`: **3 passed, 0 failed**
- `plugin_workspace_stdio`: **1 passed, 0 failed**
- `long_horizon_rust_stdio`: **68 passed, 0 failed, 7 ignored**
- `tui_913_hermetic`: **11 passed, 0 failed**
- `shipped_tui_e2e`: **48 passed, 0 failed, 2 ignored** (including `goal_setup::goal_setup_reports_progress_and_resumes_after_cancellation`)
- **L2+L3 Total**: **18 / 18 suites passed (326 passed, 0 failed, 14 ignored)**.

### L4 — Live Real-Model Verification (`kimi-01/k3.1-pro`)
Binaries: `./target/debug/aster` (`0.4.6 (bd5d522c48cd)`) + `ASTER_ACP_AGENT_BIN=./target/debug/aster-acp` (`9.3.6`) with `ASTER_CONFIG=/Volumes/GXF-Q-8T/config.acl`, `ASTER_DEFAULT_MODEL=kimi-01/k3.1-pro`.
1. **`--session-id <UUID>` + `--resume <UUID>` round-trip** (`879c5fb9-6889-41b6-831d-425fa91f7fc8`):
   - Turn 1 (`--session-id`): exit `0`, created `token.txt` with exact content `ASTER-AUDIT-7741`.
   - Turn 2 (`--resume`): exit `0`, output `ASTER-AUDIT-7741`.
2. **Non-Git Cargo `/goal` + concurrent external file edits**:
   - Temp non-Git Cargo crate with failing `add(2, 3)` test and a background process appending to `external_notes.txt` every 3s (`external_notes_lines=7`).
   - Agent fixed `src/lib.rs`, ran `cargo test` (generating non-Git `target/` artifacts), executed synchronous verification, incurred zero `tool_effect_unresolved` / `goal.evidence_stale` lockouts, and terminated cleanly with `Goal complete.` (`exit 0`).
   - Temporary `/tmp/aster-l4-*` directories cleaned up via `trap`.

## Pre-Existing / Environmental Failures Observed (Unrelated to This Change)
- `aster-core --lib`: 5 `tools::task::tests` (`failed_background_task_does_not_persist_source_anchors`, `parallel_task_does_not_replay_a_read_only_branch_from_error_prose`, `parallel_task_does_not_retry_a_mutating_branch`, `parallel_task_preserves_successful_siblings_without_prose_driven_replay`, `task_child_run_step_budget_enforced` — already documented in `RELEASE_9.3.6.md`) and `tools::process::owned_tests::input_failure_still_stops_the_process` (pre-existing since `75abf7aa1` tolerated child stdin `BrokenPipe`).
- `aster-memory --lib`: `backend::tests::endpoint_scoped_credentials_trust_gate_and_url_match` (pre-existing rebrand assertion `api.aster` vs `API.x.ai`).
- `aster-pager-render --lib`: `location_path::tests::shorten_location_path_kerem_grok_home` (pre-existing rebrand assertion `~/.a` vs `~/.g`).
- `aster-shell-base --lib`: `test_is_aster_api_url` / `test_is_cli_chat_proxy_url_rejects_public_api` (pre-existing rebrand assertions).
- `aster-office --lib`: 99 pre-existing `annotated_tests`/`arrange_tests`/`collaboration::tests` failures (outside `package_tests`, which passed 12/12).
- `aster-fsnotify --lib`: `project_dir_nested_worktrees_cost_no_extra_watches` timed out under macOS `fseventsd` 15s PerDir init latency (~2.5–3s per `FSEventStream` watch on this host; macOS production uses `Fanout`).

## Explicitly Not Claimed
- Linux (glibc/musl x86_64 & aarch64) and Windows (x86_64 MSVC) runtime execution was not executed natively on this macOS `aarch64-apple-darwin` host; platform-specific `#[cfg]` blocks were audited statically and will be qualified by GitHub Actions CI (`qualify-code.yml`, `qualify-aster-cli.yml`, `release-code.yml`, `release-aster-cli.yml`).
- Full `cargo test --workspace` across non-TUI crates (e.g., `apps/studio`, `apps/cloud`, `apps/control-plane`) was not run as outside the TUI 119-crate closure.
- Deferred P2 follow-ups listed in `aster_tui_119crate_audit_ledger.md` §4 were intentionally not implemented in this batch to avoid silent scope expansion.
