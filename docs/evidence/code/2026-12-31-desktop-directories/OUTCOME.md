# Desktop per-chat directory grants (#418)

macOS arm64, K 0.9.3 offline, Python 3.13, Rust 1.99.1.
The isolated source exports (`target/issue-dirs-418`, `target/issue-dirs-web-418`) exclude pending changes in the development checkout.
The desktop revision is `ed0c19ddc4f3d008cd1e92653992174fe6b5c790`.
The ToWork revision is `1cbf3503c2af6f0255f087662ac2efed15eaa14f`.

## Reproduction and results

- Added local Aster Desktop per-chat folder grant UI (`ThreadView.tsx`, `store.ts`, `ThreadSendParams.ts`, 8 i18n locales, `aster-proto` `ThreadSendParams.additional_directories`) and K desktop host forwarding (`k/apps/aster-desktop/websocket.k`, `k/apps/aster-desktop/acp_runtime.k`) to pass `aster/additionalDirectories` on `session/prompt` without persisting grants across page reloads or leaking them to remote clients / non-Aster agents.
- Isolated Aster Desktop web build (`target/issue-dirs-web-418/apps/web`):
  - `node scripts/check-i18n.mjs`: 1505 keys across 8 languages passed.
  - `tsc --noEmit`, `vitest run` (45 test files, 258 tests passed), `vite build`: passed.
  - `cargo test --locked -p aster-proto` (200 passed), `rustfmt --edition 2024 --check`, and `cargo clippy --locked -p aster-proto --all-targets --no-deps` passed in both Aster Desktop and ToWork.
  - `python3 scripts/desktop_shared.py`: 95 shared sources, 0 updated, both product identities verified.
- Isolated K build (`target/issue-dirs-418`): built `aster-desktop-host` with K 0.9.3 offline (pairing with `aster-acp` from `0778ef6f8`) and ran:
  - `test_k_session_commands`: 5/5 passed in 3.147s.
  - Browser regression (`docs/evidence/code/2026-12-31-desktop-directories/directories_browser.py`) against rebuilt `aster-desktop-host`, `aster-acp`, and production Aster web bundle: passed (`Directory access passed on cold and warm sends, denied after revocation and reload`, using a folder path with spaces and CJK characters `额外 目录`).
  - Formal verification (`python3 scripts/kact/formal.py --output target/issue-dirs-418/formal-out`): passed — 306 SMT obligations verified and replayed, 257336 TLA+ states in 14 bounded models, `cert_verified: true`, K source SHA-256 `a389e988b3b0a2098a44edfa26c1a2cb0b3109e9497d74cd861e20003124ae15`.

## Explicitly not claimed

No Windows native runtime or Windows cross-drive path (`C:\` / `D:\`) verification, native Tauri window or packaged release, real external LLM inference, or OS-level process sandbox was verified.
