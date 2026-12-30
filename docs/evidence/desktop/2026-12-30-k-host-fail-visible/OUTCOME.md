# K Desktop Host fail-visible protocol

Date: 2026-12-30
Product: Aster Desktop / ToWork
Host: macOS arm64, pure K Desktop Host

## Change scope

- Froze the desktop UI protocol matrix against `apps/desktop/apps/web/src/api/protocol.ts`.
- Unimplemented K Host methods now return `unsupported_method` instead of empty success payloads.
- Unknown methods return `not_found` with `Unknown desktop RPC method`.
- Honest disabled status methods remain: `voice.status`, `remote.status`, `push.status`, `push.subscribe`, `push.unsubscribe`, `app.checkUpdate`.
- Non-Aster harness ads no longer claim unimplemented `fork`, `sideQuestion`, `resume`, or `listSessions`.
- Files drawer ignores `unsupported_method` from `workspace.watch` so opening the drawer does not toast-spam.

## Commands and counts

- `python3.12 scripts/kact/desktop_rpc_matrix.py`
  - 97 methods, 61 implemented, 6 status, 30 unsupported, 0 missing
- `python3.12 -m unittest scripts.kact.test_desktop_rpc_matrix`
  - 3 tests, OK
- `python3.12 scripts/kact/desktop_host.py smoke`
  - rebuilt `target/k-desktop-host/aster-desktop-host`
  - smoke exit 0
  - live checks: `threads.fork`, `workspace.openExternal`, `voice.transcribe`, `agents.authenticate`, `spirits` returned `unsupported_method`
- `git diff --check` passed

## Explicitly not claimed

- Native Tauri GUI interaction was not verified in this turn.
- Windows or Linux native GUI/runtime behavior was not verified.
- Native history listing, `workspace.openExternal`, and Computer Use were still unimplemented at the end of this wave.
- Headless Host smoke is not a native desktop GUI pass.
- No release upload, channel manifest publication, or CI matrix run was performed.
- Unrelated dirty work in `k/k.lock`, `k/packages/aster_core/effect_log.k`, and `k/tests/effects_test.k` was left untouched.
