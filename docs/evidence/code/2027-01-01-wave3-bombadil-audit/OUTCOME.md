# Aster Core, ACP & Desktop Host Wave-3 Audit + Bombadil 8-Category LTL & `agent-desktop` E2E Evidence (2027-01-01)

## Environment & Binaries

- **Host OS / Arch**: macOS Darwin arm64
- **K Toolchain**: `k v0.9.3 (runtime 2cc3ef25422c)`
- **Baseline Commit**: `2ca4e278d` (`aster-ai-lab/aster@main`, after Wave-1 `2e04fea48` + Wave-2 `2ca4e278d`)
- **Built & Verified Wave-3 Binaries**:
  - `aster-acp`: built via `k build apps/aster-acp/main.k --offline -o ../final-bin/aster-acp` (7.2 MB)
  - `aster-desktop-host`: built via `k build apps/aster-desktop/main.k --offline -o ../final-bin/aster-desktop-host` (2.0 MB)
  - Native Aster Desktop client: `/Users/roylin/code/aster/apps/desktop/target/debug/Aster` (66.5 MB, from `apps/desktop@2c07076`)
  - Desktop Web Renderer: `apps/web/dist`
- **Engine B — Antithesis Bombadil**: `@antithesishq/bombadil` v0.9.0 (`--headless --chrome-variant headless-shell` with `chrome-headless-shell-1223`, `1440x900`, zero mouse/focus stealing)
- **Engine A — `agent-desktop`**: `agent-desktop-darwin-arm64` v1.4.1 (`accessibility: granted`, `screen_recording: denied`, strict AX-only allowlist)
- **Real Model Config (`~/.aster/config.acl` `kimi-03/k3.2-flash`) Read-Only Diagnostic**:
  - Direct non-secret diagnostic returned `HTTP 429`, `Retry-After: 30`, `type: "exceeded_current_quota_error"` (`"You've reached your monthly usage limit for this billing cycle"`). Confirmed external account quota exhaustion — NOT an `aster-core` request-format defect.

## Wave-3 Confirmed Defects Audited & Fixed (13/13)

| # | Severity | Location | Defect | Fix |
|---|---|---|---|---|
| 1 | P0 | `k/apps/aster-desktop/data.k` (`workspace_file`), `websocket.k` | `workspace.readFile` lacked `within_root` containment check, enabling arbitrary host file read (including from paired LAN clients). | Canonicalize and validate root via `admitted_workspace_root(cwd_raw, workspace, state, root)` and enforce `within_root(root[..], resolved[..])`. |
| 2 | P0 | `k/apps/aster-desktop/data.k` (`workspace_save`, `workspace_entry`), `websocket.k` | Trusted client-supplied `cwd` directly, allowing arbitrary host file write/create/delete/move by passing `cwd: "/Users/<user>/.ssh"`. | Gate `cwd_raw` through `admitted_workspace_root` (admitting only canonical `workspace` or registered entries in `desktop-projects.json`). |
| 3 | P0 | `k/packages/aster_core/office_tool.k` (`find_koffice_cli`), `k/apps/aster-desktop/koffice.k` (`find_tool`) | Fell back to executing `<workspace>/target/koffice/bin/*` from untrusted repositories. | Removed untrusted workspace binary fallback in both `find_koffice_cli` and `find_tool`. |
| 4 | P0 | `k/apps/aster-desktop/data.k` (`git_status`, `git_diff`, `git_worktrees`) | Invoked bare `git` on untrusted repos without disabling hooks, fsmonitor, protocol, submodules, ext-diff, or textconv. | Added `--no-pager -c core.hooksPath=/dev/null -c core.fsmonitor=false -c protocol.allow=never -c submodule.recurse=false` (plus `--no-ext-diff --no-textconv` and NUL check in `git_diff`). |
| 5 | P1 | `k/apps/aster-desktop/data.k` (`append_listed_store`, `first_user_message_from_items`) | Non-local `return;` inside `json::each` aborted thread listing on first duplicate ID and aborted title extraction when item 0 was not `user_message`. | Replaced skip-style `return;` guards inside `json::each` with positive `if (...) { ... }` blocks. |
| 6 | P1 | `k/apps/aster-desktop/data.k` (`fs_list`) | Sort comparator `a.kind == 2 \|\| ...` violated strict weak ordering for `(dir, dir)` pairs. | Changed to `(a.kind == 2 && b.kind != 2) \|\| (a.kind == b.kind && compare(a.name[..], b.name[..]) < 0)`. |
| 7 | P1 | `k/packages/aster_core/office_tool.k` (`documents::read`) | `node_path` allowed `\0` and leading `-` CLI option injection into `koffice-cli find`. | Reject `node_path` if `contains(key, 0) \|\| starts_with(key, "-")`. |
| 8 | P1 | `k/apps/aster-desktop/remote.k` (`pair`) | Unbounded paired-device growth could exceed `load()`'s 64 KiB cap and permanently brick remote access. | Enforced max 64 paired devices and `next.len <= 65536` before saving. |
| 9 | P1 | `k/apps/aster-desktop/data.k` (`workspace_open_external`) | Passed single-NUL-terminated `argv` buffers instead of `\0\0`-terminated buffers to `process::run`. | Terminated all `argv` buffers in `workspace_open_external` with `\0\0`. |
| 10 | P2 | `k/apps/aster-desktop/catalog.k` (`spirits`) | Spirit `name` allowed `\n`/`\r`/`\0` and unbounded `AGENTS.md` body (> 64 KiB silently dropped on reload). | Rejected `name.len > 256` or control/newline chars and rejected `body.len > 65536`. |
| 11 | P2 | `k/apps/aster-desktop/data.k` (`git_status`) | `split_once(b, '.')` truncated branch names containing `.` (e.g. `release/v1.2.0` -> `release/v1`). | Split on `"..."` via `find(b, "...")` and space tracking suffix. |
| 12 | P2 | `k/apps/aster-acp/extensions.k` (`delete_session`) | Omitted `maintenance != 0` and `history_booking(server, sid)` checks. | Added both busy guards to `delete_session`. |
| 13 | P2 | `k/apps/aster-desktop/koffice.k` (`open_session`) | Ignored `render_slot` failure and returned `true` with a dead session. | Check `!render_slot(...)`, deactivate slot, populate `err_msg`, and return `false`. |

## Verification Commands & Actual Results

### 1. K Unit Tests (4 Affected Suites, 24/24 Passed, 0 Failed)

- `tests/download_test.k`: 3/3 passed
- `tests/shell_risk_test.k`: 8/8 passed
- `tests/core_test.k`: 10/10 passed
- `tests/connectors_test.k`: 3/3 passed

### 2. Full Formal Verification (SMT + TLA+)

```bash
uv run --no-project --python 3.13 python scripts/kact/formal.py --output <formal_out>
```

- Result: **PASS** (`306 SMT obligations verified and replayed, 257336 TLA+ states in 14 bounded models`, exit code 0).

### 3. Engine B — Antithesis Bombadil 8-Category LTL Exploration + P0 Security Probe

```bash
uv run --no-project --python 3.13 python tests/e2e/bombadil/run_bombadil_and_desktop_e2e.py
```

- **P0 Security Probe (`GET //etc/passwd`)**: `404 Not found` (**PASS**).
- **Pass B1 (`bombadil_real_kimi_03`, `~/.aster/config.acl` `kimi-03/k3.2-flash`)**:
  - `45.4s`, `21.99 MB` trace, `2,739` trace lines, `1,331` autonomous actions (`Custom:clickSidebarNav: 857`, `Click: 210`, `Wait: 165`, `TypeText: 53`, `Scroll: 21`, `HistoryNav: 18`, `PressKey: 7`).
  - **0 LTL violations** across all 7 properties.
- **Pass B2 (`bombadil_deterministic_tools`, local OpenAI-SSE)**:
  - `45.22s`, `21.18 MB` trace, `2,844` trace lines, `1,390` autonomous actions (`Custom:clickSidebarNav: 874`, `Click: 229`, `Wait: 184`, `TypeText: 46`, `HistoryNav: 23`, `Scroll: 22`, `PressKey: 11`, `Custom:submitComposerTask: 1`).
  - `mock_requests_received: 12`, `proof_file_created: true` (`bombadil_proof.txt`), `shell_denial_observed: true` (`cat <<< foo\nrm -rf /` hard-denied through live UI even in YOLO).
  - **0 LTL violations** across all 7 properties.

### 4. Engine A — `agent-desktop` Native Non-Intrusive AX E2E on Wave-3 Binaries

```bash
uv run --no-project --python 3.13 --with playwright==1.66.1 python \
  tests/e2e/agent-desktop/full_capability_kimi_e2e.py
```

- Result: **8/8 Passed (`all_passed: true`)** in 21s; native window `w-82126` (29 interactive AX refs), all 4 panel AX clicks (`技能`, `连接器`, `定时任务`, `新建会话`) kept `frontmost=Gemini` (zero focus stealing, zero mouse movement).

## Explicitly Not Claimed

- **Live `kimi-03/k3.2-flash` multi-turn completion**: Read-only diagnostic confirmed external billing quota exhaustion (`HTTP 429`, `exceeded_current_quota_error`, `Retry-After: 30`). Real config loading, `session/new`, and `retry_state` resilience were verified live; multi-step tool execution (`bombadil_proof.txt`, `audit_tool_proof.txt`) and catastrophic shell denial were verified end-to-end against a hermetic local OpenAI-compatible SSE server.
- **Native macOS `agent-desktop screenshot`**: Blocked by host `screen_recording: denied`; visual verification was performed via Bombadil's headless Chromium per-step screenshot trace (`43+ MB` across both passes) and headless Chrome/Playwright screenshots.
- **Windows / Linux native runtime execution**: Verified on macOS arm64 only.
