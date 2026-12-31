# Aster Core, ACP & Desktop Host Wave-2 Audit + Bombadil & `agent-desktop` Dual-Engine E2E Evidence (2027-01-01)

## Environment & Binaries

- **Host OS / Arch**: macOS Darwin arm64
- **K Toolchain**: `k v0.9.3 (runtime 2cc3ef25422c)`
- **Baseline Commit**: `2e04fea48` (`aster-ai-lab/aster@main`, Wave-1 audit fixes already landed)
- **Built & Verified Wave-2 Binaries**:
  - `aster-acp`: built via `k build apps/aster-acp/main.k --offline -o ../final-bin/aster-acp` (7.2 MB)
  - `aster-desktop-host`: built via `k build apps/aster-desktop/main.k --offline -o ../final-bin/aster-desktop-host` (2.0 MB)
  - Native Aster Desktop client: `/Users/roylin/code/aster/apps/desktop/target/debug/Aster` (66.5 MB, from `apps/desktop@2c07076`)
  - Desktop Web Renderer: `apps/web/dist`
- **Engine B — Antithesis Bombadil**: `@antithesishq/bombadil` v0.9.0 (`--headless --chrome-variant headless-shell` with `chrome-headless-shell-1223`, viewport `1440x900`, zero mouse/focus stealing)
- **Engine A — `agent-desktop`**: `agent-desktop-darwin-arm64` v1.4.1 (`accessibility: granted`, `screen_recording: denied`, strict AX-only allowlist)
- **Real Model Config**: `~/.aster/config.acl` (`kimi-03/k3.2-flash`, read-only runtime reference, zero secret logging)

## Wave-2 Confirmed Defects Audited & Fixed (8/8)

| # | Severity | Location | Defect | Fix |
|---|---|---|---|---|
| 1 | P0 | `k/apps/aster-desktop/http.k` (`static_page`) | Unauthenticated arbitrary file read via `GET //etc/passwd`: stripping one `/` left an absolute path `/etc/passwd` passed to `path::join`, bypassing `web_root` without `realpath` containment. | Reject `!starts_with(req_path, "/") \|\| starts_with(req_path, "//")` and `path::is_abs(relative)`; canonicalize `root` and `file` with `realpath` and enforce `desktop_policy::path_within_workspace(...)`. |
| 2 | P0 | `k/apps/aster-desktop/acp_runtime.k` (`wire_posture`) | `"ask"` mode fell through to `return "yolo"`, silently downgrading interactive approval to YOLO on `session/new`, `session/load`, and `session/set_mode`. | Map unrecognized modes (including `"ask"`) fail-closed to `"default"`, never `"yolo"`. |
| 3 | P0 | `k/apps/aster-desktop/websocket.k` (`handle_rpc`) | Empty local `secret` bypassed `desktopremote::session_ok` on LAN clients; `app.hello` hardcoded `"manageHost":true`; LAN clients lacked `forbidden` gates on `workspace.openExternal`, `remote.set`, `remote.createPairing`, `remote.revokeDevice`, `storage.set`, `storage.clearDiagnostics`, and `koffice.openNative`. | Pass `secret.len > 0 \|\| hub.clients[cidx].lan` to `rpc_allowed`; emit `"manageHost":!hub.clients[cidx].lan`; return `forbidden` for LAN clients on all 7 host-management RPCs. |
| 4 | P1 | `k/packages/aster_core/task_host.k` (`observe`) | `CHILD_END` released `s.child` by value without clearing it, causing UAF on subsequent `cancel_turn`; `CHILD_START` overwrote `s.child` without releasing a prior valid token. | Reset `s.child = sync::CancelToken { .. }` after release in `CHILD_END` and release any prior valid token in `CHILD_START`. |
| 5 | P1 | `k/apps/aster-desktop/websocket.k` (`alloc_live`, `handle_acp_event`) | `threads.delete` cleared `active` before worker exit, causing `handle_acp_event` to drop `ACP_EXITED` (thread/channel leak) and `alloc_live` to reuse the live slot (cross-thread corruption). | Keep `alloc_live` from reusing slots while `acp_alive` is true; allow `ACP_EXITED` in `handle_acp_event` to join `worker_thread` and release `cmd_ch` even when `!active`. |
| 6 | P1 | `k/apps/aster-desktop/websocket.k` (`threads.fork`, `agents.switch_and_retry`, `threads.send`, `threads.interruptedTurn`, `threads.resumeInterruptedTurn`) | `threads.fork` leaked `ready_ch`; 4 failed worker startup paths released `cmd_ch` without calling `thread_wait(worker)`. | Scope and release `ready_ch` in `threads.fork` (pass null channel to Claude branch); call `thread_wait(worker)` before `channel::release(cmd_ch)` on all failed startup paths. |
| 7 | P2 | `k/apps/aster-desktop/acp_runtime.k` (`drive_initialized_peer`, `standby_worker`) | Pipelined first-turn `session/prompt` omitted `additionalDirectories`; `standby_worker` hardcoded `--always-approve` and `"yolo"` fallback. | Skip pipelining when `directories.len > 0`; spawn `standby_worker` with `auto_approve = false` and `"default"` fallback. |
| 8 | P2 | `k/packages/aster_core/download_tool.k` (`save_download`) | Called `tools::resolve_for(..., create = true)` before checking `allowed(run, full)` or `overwrite`, creating parent directories on disk for denied paths. | Validate with `resolve_for(run, path, false, full, true)` and check `allowed` + `overwrite` before calling `resolve_for(run, path, true, full)`. |

## Verification Commands & Actual Results

### 1. K Unit Tests (4 Affected Suites, 24/24 Passed, 0 Failed)

```bash
k lock --offline
for t in tests/download_test.k tests/shell_risk_test.k tests/core_test.k tests/connectors_test.k; do
  k test "$t" --offline --build --timeout 180 --json
done
```

- `tests/download_test.k`: 3/3 passed
- `tests/shell_risk_test.k`: 8/8 passed
- `tests/core_test.k`: 10/10 passed
- `tests/connectors_test.k`: 3/3 passed

### 2. Full Formal Verification (SMT + TLA+)

```bash
uv run --no-project --python 3.13 python scripts/kact/formal.py --output <formal_out>
```

- Result: **PASS** (`306 SMT obligations verified and replayed, 257336 TLA+ states in 14 bounded models`, exit code 0).

### 3. Engine B — Antithesis Bombadil LTL Behavioral Exploration + Wave-2 P0 Probe

```bash
uv run --no-project --python 3.13 python tests/e2e/bombadil/run_bombadil_and_desktop_e2e.py
```

- **Wave-2 P0 Security Probe (`GET //etc/passwd`)**: `404 Not found` (**PASS** — arbitrary file read blocked).
- **Pass B1 (`bombadil_real_kimi_03`, `~/.aster/config.acl` `kimi-03/k3.2-flash`)**:
  - `returncode: 0`, `passed: true`, duration `35.35s`, trace `21,290,326 bytes` (`2,465` trace lines).
  - **0 LTL violations** across all 7 properties (`noUncaughtExceptions`, `noUnhandledPromiseRejections`, `noAuthGateRegression`, `noBlankScreen`, `noSecretLeakInDom`, `scheduledTaskModalNeverDefaultsToYolo`, `streamingEventuallySettles`).
- **Pass B2 (`bombadil_deterministic_tools`, local OpenAI-SSE)**:
  - `returncode: 0`, `passed: true`, duration `35.22s`, trace `15,958,117 bytes` (`2,224` trace lines).
  - `mock_requests_received: 15`, `proof_file_created: true` (`bombadil_proof.txt` written on disk through live UI -> `aster-desktop-host` -> `aster-acp` -> `write` tool).
  - **0 LTL violations** across all 7 properties.

### 4. Engine A — `agent-desktop` Native Non-Intrusive AX E2E on Wave-2 Binaries

```bash
uv run --no-project --python 3.13 --with playwright==1.66.1 python \
  tests/e2e/agent-desktop/full_capability_kimi_e2e.py
```

- Result: **8/8 Passed (`all_passed: true`)** in 20s:
  - Native Aster Desktop window `w-82102` (29 interactive AX refs); AX `click` on `技能`, `连接器`, `定时任务`, `新建会话` all succeeded with `frontmost_before=Gemini`, `frontmost_after=Gemini` (zero focus stealing, zero mouse movement).
  - Real `kimi-03/k3.2-flash` `session/new` succeeded and emitted `retry_state` on upstream `HTTP 429`; deterministic file write + P0 `shell_risk` here-string hard denial + `session/load` replay + MCP `foo__bar` rejection + `requirements.toml` YOLO prohibition + 4 visual UI screenshots all passed.

## Explicitly Not Claimed

- **Live `kimi-03/k3.2-flash` multi-turn completion**: During this verification window, the external `kimi-03/k3.2-flash` upstream endpoint returned `HTTP 429`. Real config loading, `session/new`, and `retry_state` resilience were verified live; multi-step tool execution through both Bombadil UI fuzzing (`bombadil_proof.txt`) and ACP RPC (`audit_tool_proof.txt`) was verified against a hermetic local OpenAI-compatible SSE server.
- **Native macOS `agent-desktop screenshot`**: Blocked by host macOS `screen_recording: denied`; visual evidence was collected via Bombadil's headless Chromium per-step screenshot trace (`37+ MB` across both passes) and headless Chrome/Playwright screenshots.
- **Windows / Linux native runtime execution**: Verified on macOS arm64 only.
