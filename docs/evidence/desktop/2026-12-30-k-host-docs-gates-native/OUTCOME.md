# K Desktop Host docs, gates, and macOS native window check

Date: 2026-12-30
Product: Aster Desktop / ToWork
Host: macOS arm64, pure K Desktop Host

## Change scope

- Added `just desktop-check` for shared identity, protocol matrix, and the unlink gate.
- Default `just desktop` / `just towork` now fail if the protocol matrix is incomplete.
- Both Tauri shells and architecture docs now state that the window layer no longer links Rust `aster-core`.
- Rebuilt Aster Dev.app and ToWork.app from this checkout. Each bundle contains the shell, `aster-acp`, `aster-desktop-host`, and `asterdive`.

## Commands and counts

- `just desktop-check`
  - 95 shared sources, 0 updated
  - 97 methods, 80 implemented, 6 status, 11 unsupported, 0 missing
  - 4 tests, OK
- `python3.12 scripts/kact/desktop_host.py smoke`
  - rebuilt `target/k-desktop-host/aster-desktop-host`
  - smoke exit 0
- `python3.12 scripts/kact/local.py desktop --build-only`
  - `apps/desktop/target/debug/Aster Dev.app`
  - MacOS members: Aster, aster-acp, aster-desktop-host, asterdive
- `python3.12 scripts/kact/local.py work --build-only`
  - `apps/work/target/debug/ToWork.app`
  - MacOS members: ToWork, aster-acp, aster-desktop-host, asterdive
- Native window check on macOS arm64, isolated homes `/tmp/aster-wavef-home` and `/tmp/towork-wavef-home`
  - Aster launched the K Host, loaded `http://127.0.0.1:59863/`, showed the composer, listed installed skills, and opened Settings → General
  - Skills market showed `market is not available on the K Desktop Host`
  - ToWork launched the K Host, loaded `http://127.0.0.1:59934/`, showed the composer, and opened Settings → General
- `git diff --check` passed in the parent checkout and both desktop submodules

## Explicitly not claimed

- The default `~/.aster/client` data directory is a symlink onto `/Volumes/GXF-Q-8T`. The first Aster Dev launch with that home waited on a macOS removable-volume permission dialog and never created a window. Native checks used isolated homes on the internal disk.
- `just build-desktop` failed because `python3` on PATH is 3.9.6. Builds used `python3.12`.
- A signed release package was not rebuilt. `ASTER_KOFFICE_ROOT` was unset.
- No live model turn was sent.
- Computer Use confirmation HUD, voice recording, LAN pairing, and signed update install were not exercised in the native window.
- Office editor blank WebView remains a separate issue.
- Windows or Linux native GUI/runtime behavior was not verified.
- Notarization was not performed.
- Full harness live coverage was not run.
- Headless Host smoke is not a native desktop GUI pass.
- Unrelated dirty work in `k/k.lock`, `k/packages/aster_core/effect_log.k`, and `k/tests/effects_test.k` was left untouched.
