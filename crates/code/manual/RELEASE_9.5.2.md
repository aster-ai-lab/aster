# Aster Core and ACP 9.5.2 and Aster CLI 0.6.4

- The terminal now uses K and KTUI. The CLI archive pairs the terminal with
  its matching K ACP and offline embedding assets.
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
