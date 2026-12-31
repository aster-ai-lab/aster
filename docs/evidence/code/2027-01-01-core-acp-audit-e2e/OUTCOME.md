# Aster Core & ACP Defect Audit + Non-Intrusive Desktop E2E Evidence (2027-01-01)

## Environment & Binaries

- **Host OS / Arch**: macOS Darwin arm64
- **K Toolchain**: `k v0.9.3 (runtime 2cc3ef25422c)`
- **Baseline Root Commit**: `802289b90` (`aster-ai-lab/aster@main`)
- **Baseline Desktop Submodule Commit**: `2c07076` (`aster-ai-lab/desktop@main`)
- **Built & Verified Binaries**:
  - `aster-acp`: built from clean checkout + fixes via `k build apps/aster-acp/main.k --offline -o ../final-bin/aster-acp` (7.2 MB)
  - `aster-desktop-host`: built from clean checkout + fixes via `k build apps/aster-desktop/main.k --offline -o ../final-bin/aster-desktop-host` (2.0 MB)
  - Native Aster Desktop client: `/Users/roylin/code/aster/apps/desktop/target/debug/Aster` (66.5 MB, built from `2c07076`)
  - Desktop Web Renderer: `apps/web/dist` (`tsc --noEmit && vite build`)
- **`agent-desktop` CLI**: `agent-desktop-darwin-arm64` v1.4.1 (`accessibility: granted`, `automation: granted`, `screen_recording: denied`)
- **Real Model Config**: `~/.aster/config.acl` (read-only runtime reference, `kimi-03/k3.2-flash`, zero secret logging)

## Phase 1 & 2: Confirmed Defects Audited & Fixed (7/7)

| # | Severity | Location | Defect | Fix |
|---|---|---|---|---|
| 1 | P0 | `k/packages/aster_core/shell_risk.k` (`heredoc_marker`, `heredoc_delimiter`, `heredoc_is_quoted`, `shell_heredoc`) | `<<<` here-string matched as `<<` masked subsequent lines (`cat <<< foo\nrm -rf /`); direct shell heredocs (`bash <<EOF`, `sh <<'EOF'`, `cat <<EOF\|bash`) were masked; unquoted delimiter did not stop at `;&\|<>()` or check `out.cap`. | Ignore `<<<` in `heredoc_marker`; handle leading `\` and stop on `;&\|<>()` with `out.cap` check in `heredoc_delimiter`; detect shell command heads (`sh`/`bash`/`zsh`/`dash`/`ksh`/`fish`/`eval`) before `<<` or after `\|` in `shell_heredoc` while preserving `python3 - <<'PY'`. |
| 2 | P1 | `k/packages/aster_core/shell_risk.k` (`inspect_command`, `inspect_substitutions`) | Double-quoted `$(...)` and backticks (`echo "$(rm -rf /)"`) only set `review = true` instead of recursively checking catastrophic hard denials. | Track unescaped `$()` / backticks outside single quotes (`has_subst`) and recursively invoke `inspect_command` via `inspect_substitutions`. |
| 3 | P1 | `k/packages/aster_core/process.k` (`augmented_path`) | Under `ASTER_STRICT_ISOLATION=1`, `augmented_path()` still read host `HOME`/`USERPROFILE`, leaking `<real_home>/.local/bin`, `.bun/bin`, `.cargo/bin`, etc. into child `PATH`. | Use `ASTER_HOME` instead of host `HOME`/`USERPROFILE` when `config::env_flag("ASTER_STRICT_ISOLATION")` is set. |
| 4 | P1 | `k/packages/aster_core/agent.k` (`run_bound`) | Error path settled cumulative `totals` instead of slice `delta` (`totals - baseline`), double-counting prior slices' usage when slice >= 2 errored. | Compute `delta = totals - baseline` before `goal::settle(run, log, progress, delta, true)` on the error path. |
| 5 | P2 | `k/apps/aster-acp/connections.k` (`refresh_peers`, `finish_peers`) | `refresh_peers()` appended `s.id` without clearing; `finish_peers()` only cleared `refreshing` after early error returns, poisoning subsequent `/mcp` refreshes and leaving stale `s.prompt_id`. | Clear `refreshing` before appending in `refresh_peers()`; extract and clear `refreshing` immediately at the top of `finish_peers()` and clear `s.prompt_id` on early error returns. |
| 6 | P2 | `k/packages/aster_core/connector_values.k`, `k/packages/aster_core/connectors.k` | MCP server names allowed `"__"`, causing prefix ambiguity in `mcp__<server>__<tool>` dispatch. | Reject `"__"` (`find(name, "__") >= 0`) in `connector::identifier()` and reuse `identifier()` in `parse_detail()`. |
| 7 | P2 | `k/apps/aster-acp/protocol.k`, `k/apps/aster-acp/dispatch.k` | `requirements_allow_yolo()` was only used as the default fallback in `open_session()`; explicit `permissionPosture: "yolo"` / `yoloMode: true` / `session/set_mode("yolo")` bypassed `requirements.toml` YOLO prohibition. | Reject `mode == 3` when `!server.unattended && !requirements_allow_yolo()` across `open_session()`, `prompt()`, and `session_method()`. |

## Verification Commands & Actual Results

### 1. K Unit Tests (8 Suites, 66/66 Passed, 0 Failed)

```bash
k lock --offline
for t in tests/shell_risk_test.k tests/core_test.k tests/connectors_test.k \
         tests/permissions_test.k tests/effects_test.k tests/turn_safety_test.k \
         tests/isolation_test.k tests/agent_protocol_test.k; do
  k test "$t" --offline --build --timeout 240 --json
done
```

| Suite | Passed | Failed |
|---|---:|---:|
| `tests/shell_risk_test.k` (incl. `test_heredoc_and_quoted_substitution_bypasses_are_blocked`) | 8 | 0 |
| `tests/core_test.k` (incl. `/host-home` PATH isolation assertion) | 10 | 0 |
| `tests/connectors_test.k` (incl. `foo__bar` rejection) | 3 | 0 |
| `tests/permissions_test.k` | 13 | 0 |
| `tests/effects_test.k` | 17 | 0 |
| `tests/turn_safety_test.k` | 7 | 0 |
| `tests/isolation_test.k` | 5 | 0 |
| `tests/agent_protocol_test.k` | 3 | 0 |
| **Total** | **66** | **0** |

### 2. Full Formal Verification (SMT + TLA+)

```bash
uv run --no-project --python 3.13 python scripts/kact/formal.py --output <out>
```

- Result: **PASS** (`306 SMT obligations verified and replayed, 257336 TLA+ states in 14 bounded models`, exit code 0).

### 3. Non-Intrusive Visual E2E Suite (`tests/e2e/agent-desktop/full_capability_kimi_e2e.py`)

```bash
uv run --no-project --python 3.13 --with playwright==1.66.1 python \
  tests/e2e/agent-desktop/full_capability_kimi_e2e.py
```

- Result: **8/8 Passed (`all_passed: true`)** in 18s:
  - **E2E-01**: Native Aster Desktop launched via disposable `AsterAudit.app` (`open -g -n`, `LSUIElement=true`), window `w-82087` discovered, 29 interactive AX refs enumerated.
  - **E2E-02**: Non-intrusive AX `click` across `技能`, `连接器`, `定时任务`, `新建会话` — all 4 succeeded (`ok=True`), `frontmost_before=Gemini`, `frontmost_after=Gemini` at every step (zero focus stealing, zero mouse cursor movement).
  - **E2E-03**: Real `~/.aster/config.acl` `kimi-03/k3.2-flash` opened `session/new` (`25fc8a56-a760-411e-a8b4-7286a9e3ff4d`); live upstream returned `HTTP 429` and `aster-acp` properly emitted `retry_state` (`attempt=1, maxRetries=10, reason="HTTP 429"`).
  - **E2E-04**: Deterministic tool execution (`write` created `audit_tool_proof.txt` on disk) + P0 `shell_risk` here-string bypass (`cat <<< foo\nrm -rf /`) hard-denied under YOLO (`stopReason=end_turn`, `file_ok=True`, `shell_denied=True`).
  - **E2E-05**: Session persistence & `session/load` replay (`replayed_updates=6`).
  - **E2E-06**: MCP connector `foo__bar` rejected (`-32602 Invalid MCP server declaration`).
  - **E2E-07**: `requirements.toml` (`[ui]\ndisable_bypass_permissions_mode = true`) rejected YOLO across `session/new`, `session/set_mode`, and `session/prompt`.
  - **E2E-08**: Live `aster-desktop-host` healthy (`/api/health` 200) and 4 full-UI visual screenshots captured via headless Chromium (`01_desktop_home.png`, `02_scheduled_tasks.png`, `03_connectors.png`, `04_skills.png`) showing the real session history and panels.

## Unrelated Findings Recorded (Not Modified)

- Native macOS Tauri startup self-activates `Aster` to foreground (`Gemini -> Aster`) even under `open -g -n` + `LSUIElement=true`; subsequent `agent-desktop` AX clicks (`click`, `snapshot`, `list-windows`) never steal focus once another app is frontmost.
- In `04_skills.png` (Skills -> Market tab on K Desktop Host), the fallback message reads `请升级 Codex，或在「设置 → 代理」中切换可执行文件后重试。market is not available on the K Desktop Host` (legacy Codex wording in renderer).

## Explicitly Not Claimed

- **Live `kimi-03/k3.2-flash` multi-turn completion**: During this verification window, the external `kimi-03/k3.2-flash` upstream endpoint returned `HTTP 429` on attempts 1 and 2 (30s backoff). `session/new` with real `~/.aster/config.acl` and `aster-acp`'s `retry_state` handling were verified live; multi-step tool execution, shell-risk denial, and `session/load` replay were verified end-to-end against a hermetic local OpenAI-compatible SSE server.
- **Native macOS `agent-desktop screenshot`**: The host process lacked macOS Screen Recording permission (`screen_recording: denied`), so `agent-desktop screenshot` returned exit code 2. Visual UI verification was performed via headless Chrome/Playwright against the exact same live `aster-desktop-host` and `apps/web/dist` renderer.
- **Windows / Linux native runtime execution**: Verified on macOS arm64 only; Windows and Linux targets are not claimed as runtime-tested in this run.
