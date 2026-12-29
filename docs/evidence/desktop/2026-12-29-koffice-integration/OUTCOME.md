# KOffice Integration Replacing Legacy Aster Office

Date: 2026-12-29
Host: macOS (`darwin-arm64`), K compiler `v0.9.3`, Bombadil `v0.9.0`, external KOffice source `/Volumes/GXF-Q-8T/kense/koffice` (linked/staged to `target/koffice/`, not copied into this repository).

## Summary of Changes

1. **External KOffice Staging & C11 Bridge**:
   - Added `scripts/build-koffice.py` and `scripts/koffice_bridge.c` (single-threaded C11 JSON-line bridge over `libkoffice.dylib` + system `zlib` PNG encoder, avoiding K runtime conflicts).
   - Compiled `koffice-bridge` inside a temporary subdirectory and atomically replaced `target/koffice/bin/koffice-bridge` so its Mach-O identifier is `koffice-bridge`.
2. **Pure-K Desktop Host & Core/ACP Integration**:
   - Added `k/apps/aster-desktop/koffice.k` and wired it into `main.k`, `http.k` (`/api/koffice/frame`, `/api/koffice/export`), and `websocket.k` (`koffice.{status,open,close,configure,execute,undo,redo,pointer,query,propose,decide,prepareExport,save,openNative}` via event-loop-owned `Bridge` and `rpc::Peer`).
   - Removed hardcoded developer paths from `k/apps/aster-desktop/koffice.k` and `k/packages/aster_core/office_tool.k`; resolution uses env vars, executable-relative `../Resources/koffice`, or workspace `target/koffice`.
   - Fixed double-NUL `\0\0` argv termination in `koffice.k` and `office_tool.k`.
   - Switched PDF text extraction in `k/packages/aster_core/office_tool.k` and `crates/rust-reference/acp/src/office_read.rs` from `koffice-cli view <pdf> text` (rejected for PDFs) to `koffice-cli find <pdf> [node_path] --find '.+' --regex --limit <lim> --json`.
   - Replaced `crates/rust-reference/acp/src/{office_file,office_read}.rs` with `koffice-cli` adapters and fixed clippy `bool_comparison` at `office_file.rs:123`.
3. **Aster Desktop & ToWork Frontend Replacement**:
   - Deleted legacy `packages/office/` and `crates/office/` and removed workspace couplings from `Cargo.toml`, `Cargo.lock`, `package.json`, and `crates/code/acp/Cargo.toml`.
   - Replaced `@aster-ai-lab/office` in both `apps/desktop/apps/web` and `apps/work/apps/web` with `src/api/koffice.ts`, `src/components/drawer/officeCore.ts`, and rewritten `src/components/drawer/OfficeEditor.tsx` (DOCX/XLSX/PPTX/PDF + MarkdownDraft, undo/redo, find, AI proposals, one-click native KOffice launch).
   - Fixed `OfficeEditor.tsx` duplicate initial configure via `lastConfigRef`, read `sel?.address ?? sel?.a1` for XLSX cells, handled numeric `matches` from `ko_v1_session_query` (previously always rendered `0` search hits) and updated `protocol.ts`, treated `zh-Hant` as non-English for KOffice UI, added 7 i18n keys (`office.redo`, `office.findText`, `office.appendPlaceholder`, `office.cellPlaceholder`, `office.slidePlaceholder`, `office.cell`, `office.openedNative`) across all 8 locales in both apps, and synced shared sources in `scripts/desktop-shared.txt`.
4. **Build, Packaging & Check Scripts**:
   - Updated `justfile`, `.github/workflows/ci.yml`, `scripts/build-desktop-macos.sh`, `apps/work/scripts/build-macos.sh` (bundles `Resources/koffice` and runs `check_desktop_office.py`), other platform build scripts, `scripts/check_desktop_office.py`, and `tests/workspace_dependencies.py`.

## Artifact SHA-256 Digests

- `target/k-desktop-host/aster-desktop-host`: `d5af83662b1c39f58da90b5005eaa750ea091710786bb89127848ec6c83c1416`
- `target/koffice/bin/koffice-bridge`: `bbe7654e297a43192461d0452387358bc06086a3208cbd240bc93dac8efedd72`
- `target/koffice/bin/koffice-cli`: `d532630cd4a0c03c4ac271a12b8a098d5a4ac0a7130375c2ced1fa0a109fe108`
- `target/koffice/lib/libkoffice.dylib`: `1cef8fa553743593fbe9b034168b926df9d2988bb7bdde1445b0df20668cf6e7`

## Verified Commands & Actual Results

### Final Verification Pass (Current Session)

- **Rust formatting & clippy on updated ACP adapters**:
  - `rustfmt --edition 2021 --check crates/rust-reference/acp/src/office_file.rs crates/rust-reference/acp/src/office_read.rs`: **PASS** (exit 0).
  - `cargo clippy --locked -p aster-acp --lib --no-default-features --no-deps`: finished in 1.38s with **0 warnings** matching `office_file` or `office_read` (unrelated pre-existing dead-code/unused warnings remain elsewhere in `aster-acp`).
- **Bombadil Fixture E2E (`desktop` & `work`)**:
  - Root cause of earlier `exit 2`: invoked with `--pair target/k-tui-pair-065` instead of `--pair target/k-tui-pair-065/bin`, so `find_acp_binary` could not locate `aster-acp`.
  - Command:
    ```sh
    python3 scripts/kact/bombadil_desktop_full.py \
      --pair target/k-tui-pair-065/bin \
      --chrome /Volumes/GXF-Q-8T/aster/target/independent-products/k-core/pw/chromium_headless_shell-1260/chrome-headless-shell-mac-arm64/chrome-headless-shell \
      --out target/koffice-bombadil-bin-1798535581 \
      --mode fixture --apps desktop work --runs 1 --seconds 35
    ```
  - Pair identity: `aster-cli-pair-v1:af7204516c840aef23c9aca2b4a106755405e11a:aarch64-apple-darwin`
  - `desktop 0`: **PASS** — `2008` states, `979` actions, milestones `['ready', 'menu', 'first', 'second', 'workspace', 'file_preview', 'reload', 'restored', 'resize']`, events `['read', 'receipt', 'recall']`, `child_verified: true`, trace SHA-256 `c620f48c809b61902adbbdae86516e69e48bef5df50b1c08104e8f0aab1ab197`.
  - `work 0`: **PASS** — `2061` states, `998` actions, milestones `['ready', 'menu', 'first', 'second', 'workspace', 'file_preview', 'reload', 'restored', 'resize']`, events `['read', 'receipt', 'recall']`, `child_verified: true`, trace SHA-256 `edad6611275fe5817d322496366459ed86fe89035cfd90131b8fa29037f2da8d`.
  - Cleaned up stale failed dirs `target/koffice-bombadil-1798535368` and `target/koffice-bombadil-recheck-1798535424`.
- **Bombadil Live E2E (`kimi-03/k3.2-flash`, `desktop` & `work`)**:
  - Command: `python3 scripts/kact/bombadil_desktop_full.py --pair target/k-tui-pair-065/bin --chrome .../chrome-headless-shell --out target/koffice-bombadil-live-1798536067 --mode live --apps desktop work --live-seconds 75`.
  - `desktop`: **PASS** — `4331` states, `2004` actions, all 9 milestones, `5` metered requests, `0` HTTP failures, `75103.9 ms`, `child_verified: true`, trace SHA-256 `61992a41f2e43b9df00b120fef8f5d5868a031b8712024bbfe43e65c17a133b4`.
  - `work`: **PASS** — `4391` states, `2060` actions, all 9 milestones, `5` metered requests, `0` HTTP failures, `75055.0 ms`, `child_verified: true`, trace SHA-256 `cf43c0237d27217cdd535f962566e96c82936d6f66cc2b671e78000a905f7626`.
- **Playwright KOffice `OfficeEditor` UI E2E (Both Products, 8/8 Cases)**:
  - Exercised rebuilt `apps/desktop/apps/web/dist` (`OfficeEditor-CmuuUb9C.js`) and `apps/work/apps/web/dist` (`OfficeEditor-DImgG_pl.js`) served by `target/k-desktop-host/aster-desktop-host` + `target/koffice` using `target/independent-products/k-core/venv/bin/python`:
    - `desktop/docx` & `work/docx` (`640x759`): frame render, AI proposal (`Suggestion ready for review.`), approve, undo, redo, search match count `1`, disk save (SHA changed), and external disk modification conflict strip (`File changed on disk.`) — **PASS**.
    - `desktop/xlsx` & `work/xlsx` (`640x759`): `cell=A1`, edit `42`, save (SHA changed) — **PASS**.
    - `desktop/pptx` & `work/pptx` (`640x759`): add slide, save (SHA changed) — **PASS**.
    - `desktop/pdf` & `work/pdf` (`640x767`): `1 / 1`, rotate `90°`, save (SHA changed) — **PASS**.
    - Zero `pageerror`, zero `console.error`, zero JSON-RPC error objects.
- **Follow-up Playwright KOffice `OfficeEditor` UI E2E**:
  - Command: `target/independent-products/k-core/venv/bin/python scripts/kact/koffice_ui_e2e.py --koffice-root "$ASTER_KOFFICE_ROOT" --stage target/koffice --chrome target/.../chrome-headless-shell`.
  - Both products and all four formats passed, **8/8**. DOCX, XLSX, PPTX and PDF each opened in the OfficeEditor, accepted a format-specific edit, saved to disk with changed bytes, and closed cleanly. No page errors were observed.

- **Post-fix Frontend Checks**:
  - `python3 scripts/desktop_shared.py`: **PASS** (`95` shared sources, `0` updated).
  - `apps/desktop/apps/web`: `typecheck`, `check:i18n` (`1511` keys / 8 locales), `bun run build` (`832ms`), `vitest` (`44/44` files, `254/254` tests) — **PASS**.
  - `apps/work/apps/web`: `typecheck`, `check:i18n` (`1510` keys / 8 locales), `bun run build` (`921ms`), `vitest` (`44/44` files, `254/254` tests) — **PASS**.
- **Live KOffice 4-Format WS + HTTP Frame Rendering**:
  - Spawned `target/k-desktop-host/aster-desktop-host serve --port 0` with `ASTER_KOFFICE_DIR=/Volumes/GXF-Q-8T/aster/target/koffice` and `ASTER_WEB_ROOT=/Volumes/GXF-Q-8T/aster/apps/desktop/apps/web/dist`.
  - `koffice.status`: `{"available": true, "nativeAvailable": true, "cliAvailable": true, "formats": ["docx", "xlsx", "pptx", "pdf", "md"]}`.
  - `docx/doc_01.docx`: `sid=2`, `22530` bytes PNG.
  - `xlsx/sheet_01.xlsx`: `sid=5`, `27567` bytes PNG, `selection.address = "A1"`.
  - `pptx/deck_01.pptx`: `sid=8`, `31350` bytes PNG.
  - `pdf/page_01.pdf`: `sid=11`, `15879` bytes PNG, `pageCount = 1`.
- **Native Desktop Relaunch**:
  - Stopped stale `aster-desktop-host` (PID `80268`) and `koffice-bridge` (PID `80474`).
  - Launched:
    ```sh
    ASTER_K_DESKTOP_HOST=/Volumes/GXF-Q-8T/aster/target/k-desktop-host/aster-desktop-host \
    ASTER_WEB_ROOT=/Volumes/GXF-Q-8T/aster/apps/desktop/apps/web/dist \
    ASTER_ACP_BIN=/Volumes/GXF-Q-8T/aster/target/k-tui-pair-065/bin/aster-acp \
    ASTER_KOFFICE_DIR=/Volumes/GXF-Q-8T/aster/target/koffice \
    exec /Volumes/GXF-Q-8T/aster/apps/desktop/target/debug/Aster
    ```
  - Observed PIDs: `Aster` (`23588`), `aster-desktop-host --port 62656` (`23595`); `GET http://127.0.0.1:62656/api/health` returned `{"ok":true,"version":"9.5.2","buildId":"unpaired-k-desktop-development"}`.

### Earlier Checks in the Same Integration Pass

- `python3 scripts/build-koffice.py --smoke` and `codesign --verify --strict target/koffice/bin/* target/koffice/lib/*`: **PASS**.
- `python3 scripts/kact/desktop_host.py smoke && python3 scripts/check_desktop_office.py target/k-desktop-host/aster-desktop-host apps/desktop/apps/web/dist`: **PASS**.
- `k lock` + `k build k/apps/aster-acp/main.k --offline --locked`: **PASS** (`9.5.2`).
- `apps/desktop/apps/web` & `apps/work/apps/web`: `bun run typecheck`, `bun run check:i18n` (`1510` keys across `8` locales), `vitest` (`44/44` files, `254/254` tests), `bun run build`: **PASS**.
- `python3 scripts/desktop_shared.py`, `python3 tests/workspace_dependencies.py` (`5/5`), `bash -n scripts/build-desktop-macos.sh && sh -n apps/work/scripts/build-macos.sh`: **PASS**.
- `cargo check --locked -p aster-acp --lib --no-default-features && cargo check --locked -p aster --bin aster`: **PASS**.
- `koffice-cli find` PDF text extraction verified on `page_01.pdf` (`matchCount: 1`, `"KOffice PDF Fixture 1"`).

## Explicitly not claimed

- **Platform coverage**: KOffice native runtime (`libkoffice.dylib`, `koffice-bridge`, `koffice-cli`) was built and verified only on macOS `darwin-arm64`; Linux (`x64`/`arm64`), Windows (`x64`/`arm64`), and macOS `x86_64` KOffice runtimes were not built or tested.
- **Signed release packaging**: Full signed/notarized `Aster.app` and `ToWork.app` release archives were not built or installed in this pass.
- **Native Tauri WebView & external window launch**: Playwright covered the web/host stack in headless Chromium; native Tauri WebView interaction and spawning the external native KOffice GUI window were not automated.
- **Legacy scripts & docs**: The follow-up cleanup removed the obsolete `scripts/kact/desktop_office_checks.py` quality lane and both clients’ deleted-package `apps/web/scripts/office/` harnesses. Current CI, release YAML, product docs and workspace locks now use the KOffice host and explicit runtime configuration. Historical evidence below this report may still contain the commands used before the migration.
- **Pre-existing warnings & lockfiles**: Unrelated dead-code/unused warnings in `aster-acp` were left untouched; untracked `apps/{desktop,work}/apps/web/bun.lock` were not regenerated. The staged runtime is built from an external KOffice checkout selected by `ASTER_KOFFICE_ROOT`, `KOFFICE_ROOT` or `--koffice-root`; the historical host path recorded at the top is not a repository dependency.
- **Rebuilt Rust desktop shell**: `apps/desktop/target/debug/Aster` was relaunched from its existing binary (`Dec 29 15:10`) paired with the newly rebuilt `aster-desktop-host`, `koffice-bridge`, and `apps/desktop/apps/web/dist`.
