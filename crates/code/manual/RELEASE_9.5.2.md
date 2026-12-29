# Aster Core and ACP 9.5.2 and Aster CLI 0.6.5

- The terminal now uses K and KTUI. The CLI archive pairs the terminal with
  its matching K ACP and offline embedding assets.
- Default permission mode is now YOLO across Aster Core, ACP, CLI/TUI, and
  Desktop Host (zero approval prompts by default), while still enforcing
  enterprise `requirements.toml` (`disable_bypass_permissions_mode`), explicit
  `--permission-mode` / `--no-always-approve` / `_meta.permissionPosture`,
  `--deny` rules, and `.env` / workspace boundary guards.
- Deep session creation and execution speed optimizations: pre-warmed standby
  ACP pool with pipelined `threads.start`, O(1) streaming updates, elimination
  of redundant `F_FULLFSYNC` calls on empty session bootstrap and WAL commits,
  faster workspace snapshot version vectors, and an HTTP/1.1 Keep-Alive TLS
  connection pool on POSIX.
- Media MCP tool calls validate HTTPS results before surfacing terminal tool
  card previews, preventing unvalidated `file://` URIs from rendering.
- Session deletion checks the session ID, workspace and stored record before
  retirement. External ACP endpoints cannot process deletion requests.
- YOLO permits file access outside the workspace. Explicit denials and
  reserved path protections still apply.
- The terminal keeps the outcome visible without a running failure count.
  Sharing remains disabled.
- Windows ACP preserves Unicode arguments when opening a workspace.
- Aster Desktop and ToWork now run on the multi-threaded pure-K `aster-desktop-host`
  and paired K `aster-acp`, backed by formally verified host policy (`policy.k`)
  and bounded TLA+ concurrency model (`DesktopHost.tla`).
