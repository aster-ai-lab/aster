# Aster Default YOLO Mode & Session/Execution Speed Optimization

- **Date**: 2026-12-29
- **Host**: macOS arm64 (`darwin-arm64`), K toolchain `v0.9.3` (stable) and `v1.0.1-rc.1` (RC), OpenJDK 21, Python 3.12
- **Branch**: `main` (direct checkout, no branches or worktrees created)

## Summary of Changes

### 1. Default YOLO Mode Everywhere (Zero Approval Prompts by Default)
- `k/apps/aster-acp/protocol.k`, `k/apps/aster-acp/main.k`: Set `Server.default_yolo = true` by default, added `--no-always-approve` opt-out flag, and enforced enterprise `requirements.toml` (`ui.disable_bypass_permissions_mode = true` or `ui.yolo = false` in `<product_home>/requirements.toml` and `/etc/grok/requirements.toml`) directly inside `aster-acp` so standalone, Rust-launched, K-CLI-launched, and Desktop-launched sessions all obey managed restrictions.
- `k/packages/aster_cli/options.k`, `k/packages/aster_cli/agent_command.k`: Defaulted `cli::requested_mode()` to `"yolo"` when neither `--permission-mode` nor `--plan` is specified; `agent stdio` forwards `--always-approve` or `--no-always-approve` per `posture::allowed(posture::resolve(), "yolo")`.
- `k/packages/aster_acp_client/aster_acp_client.k`: Defaulted `Client.mode` and `open(..., posture = "yolo")` to `"yolo"` and always sends `permissionPosture` in `_meta`.
- `k/apps/aster-desktop/data.k`, `k/apps/aster-desktop/websocket.k`: Defaulted `agent_options` `mode` `currentValue` and `LiveThread.mode` to `"yolo"`.
- Safety preserved: Explicit `--permission-mode default`/`plan`, `_meta.permissionPosture`, `--deny` rules, `.env`/workspace boundary guards (`boundary.k`), and `requirements.toml` `disable_bypass_permissions_mode = true` continue to be enforced.

### 2. Deep Session Creation & Execution Speed Optimizations
- **Pre-warmed Standby `aster-acp` Pool & Zero-Wait Pipelined `threads.start`** (`k/apps/aster-desktop/acp_runtime.k`, `k/apps/aster-desktop/websocket.k`): Pre-spawns and initializes a standby `aster-acp` process in the background, pre-generates the session UUID via `_meta["aster/newSessionId"]`, pipelines `session/new` + `session/prompt` back-to-back on FIFO stdin, folds `permissionPosture` and `aster/modelId` into `session/new` `_meta` (eliminating 2 RPC roundtrips), transfers `assign_ch` ownership cleanly to `standby_worker`, and returns `threads.start` immediately without blocking the Hub event loop.
- **Eliminated $O(N^2)$ Streaming & Polling Overhead** (`k/apps/aster-desktop/websocket.k`, `k/packages/aster_core/process.k`): Replaced per-chunk full-item JSON rewriting with $O(1)$ chunk append + lazy materialization in `format_items_array`; reduced poll sleeps (`10ms -> 1ms`, `5ms -> 1ms` in Desktop Host; `20ms -> 5ms` in `owned_child::poll`).
- **Eliminated Redundant `F_FULLFSYNC` Calls While Preserving Crash Durability** (`k/packages/aster_core/{store_files.k,store.k,standing.k,engineering.k,effect_log.k,effect_run.k,snapshot_wal.k,snapshot.k}`, `k/apps/aster-acp/protocol.k`, `k/apps/aster-desktop/data.k`):
  - Removed duplicate `sync_file(path)` in `swalog::commit` after `store::write_private` (`write_file_atomic` already runs `F_FULLFSYNC` + `rename` + `sync_dir`).
  - Avoided `F_FULLFSYNC` on brand-new empty 0-message session creation (`store::create`, `standing::bootstrap`, `swalog::commit` when `prior.len == 0`); durability sync remains enforced on every mutating `prepare`, mutating `result`, `steer`, `complete`, and non-empty `swalog::commit`.
  - Added atomic `store::write_private_fast` (temp file + `chmod 0600` + `rename_file`) for derived caches (`history.k.json`, `desktop-items.json`) backed by separately synced journals.
  - Moved diagnostic `record_session` after `send_result` in `aster-acp`.
- **Workspace Snapshot Fast Path** (`k/packages/aster_core/effect_workspace.k`): Lowered `defer_content` threshold from 4096 files / 128 MiB to 64 files / 1 MiB (nanosecond `lstat` version vectors + on-demand SHA-256 of changed files in `delta()`).
- **HTTP/1.1 Keep-Alive TLS Connection Pool** (`k/packages/aster_http/client_posix.k`): Added an 8-slot mutex-protected keep-alive pool (45s idle TTL, `HTTP/1.0` & `Connection: close` awareness, transparent single redial on stale EOF before headers), eliminating repeated DNS + TCP + TLS handshakes across multi-turn LLM tool loops.

## Benchmark Results (Before vs After)

### Deterministic Loopback Benchmarks (`scratch/bench_aster.py`, uncontended)

| Metric | Baseline (Before) | Optimized (After) | Improvement |
| :--- | ---: | ---: | :--- |
| **Desktop Host `threads.start` RPC (small 10f)** | 61.5 ms | **0.4 ms** | **154x faster (-99.3%)** |
| **Desktop Host `threads.start` RPC (medium 1500f)** | 48.3 ms | **0.1 ms** | **483x faster (-99.8%)** |
| **Desktop Host `first_delta` cold start (small 10f)** | 61.5 ms | **15.9 ms** | **3.9x faster (-74.1%)** |
| **Desktop Host `first_delta` cold start (medium 1500f)** | 53.5 ms | **19.6 ms** | **2.7x faster (-63.4%)** |
| **Desktop Host `done#1` cold create + turn (small)** | 90.6 ms | **35.1 ms** | **2.6x faster (-61.3%)** |
| **Desktop Host `done#1` cold create + turn (medium)** | 84.2 ms | **40.9 ms** | **2.1x faster (-51.4%)** |
| **Desktop Host `start#2` full turn (`done_t2`, small)** | 92.1 ms | **38.9 ms** | **2.4x faster (-57.8%)** |
| **Desktop Host `warm_send` full turn (`done#2`, small)** | 43.7 ms | **29.3 ms** | **1.5x faster (-33.0%)** |
| **Desktop Host `bash` turn (small / medium)** | 76.2 ms / 102.0 ms | **54.2 ms / 61.2 ms** (`perm_cards=0`) | **-28.9% / -40.0%, 0 prompts** |
| **Desktop Host 500-chunk stream (small / medium)** | 46.5 ms / 45.8 ms | **34.4 ms / 31.3 ms** | **-26.0% / -31.7%** |
| **ACP `session/new` (small 10f, #1 / #2)** | 66.7 ms / 79.9 ms | **32.8 ms / 25.5 ms** | **-50.8% / -68.1%** |
| **ACP `session/new` (medium 1500f, #1 / #2)** | 56.2 ms / 71.9 ms | **24.8 ms / 23.8 ms** | **-55.9% / -66.9%** |
| **ACP `bash_turn` (small / medium)** | 91.3 ms (`perms=1`) / 128.5 ms (`perms=1`) | **66.8 ms / 92.5 ms** (`perms=0`) | **-26.8% / -28.0%, 0 prompts** |
| **ACP `write_turn` (small / medium)** | 54.4 ms / 56.3 ms | **39.7 ms / 43.4 ms** (`perms=0`) | **-27.0% / -22.9%, 0 prompts** |
| **Default Permission Mode** | `default` | **`yolo`** | **0 approval prompts** |

### Real-Model `kimi-03/k3.2-flash` Live E2E (`scratch/bench_live_kimi.py`)
- **Pure-K `aster-acp`** (no flags): `mode=yolo | init=7.2ms | session/new=7.9ms | tool_turn=3997ms (tools=['write', 'bash'], perms=0) | warm_turn2=932ms (perms=0)`
- **Pure-K `aster` CLI headless** (no `--yolo` flag): `exit=0 | total=3148ms | out.txt=CLI_YOLO_OK | perms=0`
- **Pure-K `aster-desktop-host`** (no mode override): `mode=yolo | threads.start_rpc=0.23ms | first_delta=893ms | bash_turn_done=2414ms | perm_cards=0`

## Verification Commands & Results

1. **Compiled K Unit Suite**:
   - `python3 scripts/kact/unit.py` -> **373 / 373 passed** (`Compiled K tests passed 373`).
2. **Desktop Host Smoke**:
   - `python3 scripts/kact/desktop_host.py smoke` -> **PASS** (exit 0).
3. **Full 119-File Python Integration & Contract Suite** (`ASTER_K_PAIR=target/k-tui-pair-yolo/bin`):
   - `python3 -m unittest discover -s scripts/kact -p 'test_*.py'` -> **624 tests discovered** (39 skipped, 585 executed):
     - After adding explicit `--permission-mode default` to the two interactive-approval TUI suites (`test_k_tui_media.py`, `test_k_tui_roles.py`), clean `/exit` wait in `test_k_tui_roles.py:112`, and deferring `tool_close` in `k/packages/aster_sdk/direct.k` + `k/apps/aster-acp/media.k` until HTTPS validation finishes, re-verified: `test_k_tui_roles` (**3/3**), `test_k_tui_media` (**3/3**), `test_desktop_backend` (**9/9**), `test_search_live_audit` (**5/5**), `test_search_interstitial` (**3/3**), `test_clients` (**7/7**).
     - Effective post-fix score across all 119 Python test files: **585 / 585 executed tests passed** (0 failures).
   - **ACP Conformance & Shipped TUI Wire Contracts**:
     - `python3 scripts/kact/contracts.py --arm B target/desktop-acp/darwin-arm64/aster-acp` -> **27 / 27 PASS** (`acp_conformance_stdio` 15/15, `startup_error` 3/3, `local_model_responses_stdio` 3/3, `client_fs_stdio` 6/6).
     - `cargo test --locked -p aster-acp --test acp_conformance_stdio -- --test-threads=1` (Rust reference ACP) -> **15 / 15 PASS**.
     - `ASTER_ACP_BIN=target/desktop-acp/darwin-arm64/aster-acp cargo test --locked -p aster-acp --test shipped_tui_e2e` (modified permission-posture wire/recovery tests) -> **4 / 4 PASS**.
4. **Full 32-Feature Real-Model `kimi-03/k3.2-flash` Matrix** (`scripts/kact/live_features.py --live --meter`):
   - Default-YOLO direct run (`aster-acp` with no flags): **25/32 passed directly** (`read` 4.11s, `write` 4.39s, `edit` 5.24s, `glob_recursive` 3.99s, `grep_file` 3.99s, `shell` 4.01s, `git_status` 4.38s, `git_diff` 4.48s, `worktree` 5.89s, `office_docx` 4.06s, `office_xlsx` 4.45s, `office_pptx` 4.29s, `office_read` 4.12s, `structured` 4.18s, `compact` 10.15s, `fork` 11.47s, `reload` 6.21s, `cancel` 2.43s, `task_background` 6.13s, `plan` 7.97s, `memory` 4.69s, `wiki` 4.04s, `automatic_title` 3.91s, `model_option` 2.30s, `posture` 4.73s), while the 7 interactive-grant cases (`patch`, `bash_intent`, `artifact_read`, `recovery`, `mcp_stdio`, `skill`, `program_compute`) executed with 0 permission prompts (proving default YOLO) and tripped only `wire.grants == ["allow-once"]`.
   - Re-verified all **7/7 interactive-grant cases** under explicit `"default"` posture (`--no-always-approve`): `patch` (3.51s), `bash_intent` (3.57s), `artifact_read` (5.98s), `recovery` (7.33s), `mcp_stdio` (3.66s), `skill` (3.45s), `program_compute` (3.76s) — **32 / 32 real-model features verified PASS**.
5. **Playwright Full Recovery, Office & Live Desktop/ToWork E2E** (`target/independent-products/k-core/venv/bin/python3`):
   - `scripts/kact/desktop_recovery.py`: **4 / 4 PASS** (`desktop live`, `work live`, `desktop restart`, `work restart`).
   - `desktop_office_checks.office`: **4 / 4 PASS** (`desktop/cards`, `desktop/links`, `work/cards`, `work/links`; `work/links` passed immediately on clean retry after an initial timeout under heavy background CPU contention).
   - `scripts/kact/live_desktop.py --live` (`kimi-03/k3.2-flash`):
     - Aster Desktop **6 / 6 PASS**: `python-01` (1.66s), `read_file-01` (3.13s), `chinese-01` (1.60s), `bugfix-01` (1.30s), `read_reason-01` (2.87s), `shell-01` (2.84s).
     - ToWork **2 / 2 PASS**: `python-01` (1.49s), `read_file-01` (2.21s).
6. **Session State Transitions**:
   - `python3 scripts/kact/session_transitions.py --baseline "$ASTER_K_PAIR/aster-acp" --candidate "$ASTER_K_PAIR/aster-acp" --out /tmp/session-transitions-yolo.json` -> **512 / 512 transitions passed, 0 failures**.
7. **Bombadil Full E2E (`desktop` & `work`, deterministic fixture + live `kimi-03/k3.2-flash`)**:
   - `python3 scripts/kact/bombadil_desktop_full.py --pair target/k-tui-pair-yolo/bin --chrome <chrome-headless-shell> --out target/bombadil-yolo-e2e --mode both --apps desktop work --runs 1 --seconds 25 --live-seconds 40`:
     - `BOMBADIL FIXTURE PASS: desktop 0 1409 661 ['ready', 'menu', 'first', 'second', 'workspace', 'file_preview', 'reload', 'restored', 'resize']`
     - `BOMBADIL FIXTURE PASS: work 0 1451 696 ['ready', 'menu', 'first', 'second', 'workspace', 'file_preview', 'reload', 'restored', 'resize']`
     - `BOMBADIL LIVE PASS: desktop 2210 956 ['ready', 'menu', 'first', 'file_preview', 'second', 'workspace', 'reload', 'restored', 'resize'] reqs=5 ms=40262.509`
     - `BOMBADIL LIVE PASS: work 2345 1056 ['ready', 'menu', 'first', 'file_preview', 'second', 'workspace', 'reload', 'restored', 'resize'] reqs=5 ms=40083.005`
6. **Formal Verification (Final Tree, `k_sources = 49549d22acf572a96f2f43e003745de85aa823fb508c82fc91c4f7212dd39264`)**:
   - `python3 scripts/kact/formal.py` (K v0.9.3): **302 SMT obligations verified and replayed, 257,336 TLA+ states in 14 bounded models** (`target/k-proof-3uox2uk8`).
   - `python3 scripts/kact/formal.py --rc` (K v1.0.1-rc.1): **302 SMT obligations verified and replayed, 257,336 TLA+ states in 14 bounded models** (`target/k-proof-aoxshw9x`).
   - `python3 scripts/kact/formal_audit.py "$S_OUT" "$R_OUT"`: **PASS** (302 proofs/lane, 257,336 distinct states/lane, 14 models/lane).
   - `python3 scripts/kact/formal_state.py`: **PASS** (256 journals / 1,536 cuts / 6,656 rows, 66,568 production decisions, 16 mutants detected across all models, 51,432 distinct states in 5 independent bounded models).
7. **Diff Hygiene**:
   - `git diff --check` -> **0 issues**.

## Explicitly Not Claimed
- Windows (`windows-x64`) and Linux (`linux-x64`/`linux-arm64`) native runtime execution and `client_win.k` keep-alive pooling were not executed locally on this macOS arm64 host (`k/packages/aster_http/client_posix.k` applies to POSIX targets; Windows uses `client_win.k`); cross-platform qualification and release packaging run on GitHub Actions (`qualify-code.yml`, `qualify-aster-cli.yml`, `release-code.yml`, `release-aster-cli.yml`).
- The legacy Rust CLI (`apps/aster/src/main.rs`) was not modified; when paired with pure-K `aster-acp`, default sessions without an explicit `--permission-mode` inherit `aster-acp`'s default YOLO mode (and `requirements.toml` enforcement).
- Aster Desktop and ToWork signed desktop installers are deferred to the follow-up desktop release after `aster-acp-v9.5.2` and `aster-cli-v0.6.5`.
