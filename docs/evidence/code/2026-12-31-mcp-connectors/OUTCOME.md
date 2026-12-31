# Local MCP connector selection, startup diagnostics, and YOLO/session approvals (#433, #440, #444)

macOS arm64, K 0.9.3 offline, Python 3.13.
The isolated source exports (`target/issue-mcp-433-440-444`, `target/issue-mcp-web`) exclude pending changes in the development checkout.
The desktop revision is `2c97ccb53c745890a29c0ed7d84749fc5f367c30`.

## Reproduction and results

- Scoped local MCP connector installation and selection (`k/apps/aster-desktop/catalog.k`, `websocket.k`, `acp_runtime.k`, and `apps/desktop` `MarketPage.tsx`, `NewThread.tsx`, `store.ts`) so installing stores a local declaration bound by its digest without launching it, and only an explicitly selected local Aster chat starts it.
- Surfaced structured MCP startup failures (`server`, `stage`, `reason_code`, PATH/permissions guidance) in `acp_runtime.k` before any model request is sent, preventing silent tool omission and refusal cycles.
- Extended `executor.k`, `turn.k`, `agent.k`, `batch_dispatch.k`, `program_dispatch.k`, and `aster-acp` (`dispatch.k`, `protocol.k`) with `session_rules` so `mcp__*` tools support session-scoped `allow-always` in interactive mode alongside YOLO execution without repeated prompts.
- Isolated Aster Desktop web build (`target/issue-mcp-web/apps/web`):
  - `node scripts/check-i18n.mjs`: 1503 keys passed.
  - `tsc --noEmit`, `vitest run` (45 test files, 258 tests passed), `vite build`: passed.
- Isolated K build (`target/issue-mcp-433-440-444`): built `aster-desktop-host` and `final-bin/aster-acp` with K 0.9.3 offline and ran:
  - `DesktopReplay` MCP suite (`test_desktop_issue_replay.py`): `test_workspace_connector_consent_tracks_exact_declaration`, `test_market_connector_is_scoped_to_explicit_aster_start`, `test_market_connector_start_failure_is_visible_before_inference` — 3/3 passed in 1.708s.
  - `test_k_mcp_recovery`: 6/6 passed in 26.722s.
  - Browser regression (`docs/evidence/code/2026-12-31-mcp-connectors/connector_browser.py`) against rebuilt `aster-desktop-host`, `aster-acp`, and production Aster web bundle: passed (local JSON import, install, reload, explicit "Use in chat", `mcp__lab__probe` tool call returning `connector-reply` in YOLO mode without approval prompt, and `offline` missing executable surfacing `mcp_spawn_failed` before any model invocation).
  - Formal verification (`python3 scripts/kact/formal.py --output target/issue-mcp-433-440-444/formal-out`): passed — 306 SMT obligations verified and replayed, 257336 TLA+ states in 14 bounded models, `cert_verified: true`, K source SHA-256 `a389e988b3b0a2098a44edfa26c1a2cb0b3109e9497d74cd861e20003124ae15`.

## Explicitly not claimed

No third-party npm packages (such as `12306-mcp`), packaged native Tauri release, real external LLM inference, OS-level sandbox, or Windows/Linux runtime was executed.
