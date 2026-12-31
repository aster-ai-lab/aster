# Aster Desktop Correctness, Efficiency & Smoothness Evidence (2027-01-01)

## Environment & Binaries

- **Host OS / Arch**: macOS Darwin arm64
- **K Toolchain**: `k v0.9.3 (runtime 2cc3ef25422c)`
- **Built & Verified Artifacts**:
  - `aster-acp` (7.2 MB) & `aster-desktop-host` (2.0 MB), freshly built from clean checkout + fixes
  - Desktop Web Renderer: `apps/web/dist` (`tsc --noEmit && vite build`, 19.15s)
  - Antithesis Bombadil v0.9.0 (`--headless --chrome-variant headless-shell`) + headless Chrome/Playwright

## Functional & Protocol Fixes Landed

### K Desktop Host (`k/apps/aster-desktop/`)
1. **Git Changes Panel (`data.k:git_status`, `git_diff`)**: Aligned `workspace.gitStatus` to `GitStatusResult` (`{ isRepo, root, branch, dirty, files }`) with normalized status names (`modified` / `added` / `deleted` / `renamed` / `untracked`) and aligned `workspace.gitDiff` to `GitDiffResult` (`{ path, unified, oldText, newText, binary, truncated }`) — eliminating the uncaught `status.files.filter` crash on every Git repository.
2. **File Preview Language Detection (`data.k:workspace_file`)**: Mapped `.md`/`.markdown`, `.ts`/`.tsx`, `.js`/`.jsx`, `.py`, `.rs`/`.k`, `.json`, `.css`, `.html`, `.sh`, `.yaml`/`.yml`, `.toml` to `content.language` so Markdown rendering and syntax highlighting work cleanly.
3. **Model Picker Stickiness (`data.k:agent_options`, `websocket.k`)**: Added `active_model` parameter and passed `hub.threads[lidx].model` in `threads.open` and `threads.setOption` so selected models no longer snap back to the global default.
4. **Non-Default Project Thread Operations (`websocket.k`)**: Resolved `desktopdata::thread_workspace(state, workspace, native)` in `threads.update`, `threads.delete`, `threads.turns`, `threads.find`, and `threads.raw`, and returned `format_live_summary` for live thread updates.
5. **Spirits Enable/Disable Persistence (`catalog.k`)**: Persisted `.disabled` marker files on `action == "enable"` and reflected them in `list_spirits`.
6. **`storage.updated` Event Schema (`websocket.k`)**: Wrapped broadcast payload in `{"status": ...}` to match `ServerEvent` and prevent `TypeError` in `store.ts`.
7. **Skills Market Defense-in-Depth (`websocket.k`)**: Returned `{"items":[],"total":0}` for `market { action: "installed", kind: "skill" }`.

### Aster Desktop Web Frontend (`apps/desktop/apps/web/src/`)
1. **Skills Panel on K Desktop Host (`MarketPage.tsx`)**: Defaulted to `installed` view when `app.core === "k"`, skipped unsupported `market` RPC for skills, and hid unsupported Market/Upload controls — eliminating the legacy Codex error banner.
2. **Workspace Drawer (`Workspace.tsx`)**: Hid the unsupported embedded `terminal` tab when `app.core === "k"`.
3. **Changes & Diff Resilience (`ChangesPanel.tsx`, `PreviewPanel.tsx`)**: Defensively guarded `status.files ?? []` and matched `code === "conflict"` for disk-conflict detection on K Desktop Host.
4. **Rendering & Page Smoothness Optimizations**:
   - `Timeline.tsx`: Added element-wise `React.memo` comparator on `WorkGroup` and replaced unmemoized `Object.values(s.threads).filter(...)` selector with `useMemo`.
   - `ToolDetails.tsx` & `ChangesPanel.tsx`: Memoized `DiffBlock`, `visibleLines`, and `GitDiffView` `block` object to preserve `WeakMap` diff cache and prevent 300x synchronous `highlight.js` re-runs per streaming frame.
   - `HomeSky.tsx`: Replaced 60–120Hz rAF spin with 15fps `setTimeout(..., 66)` → `requestAnimationFrame` cadence with full cleanup.
   - `index.css`, `Workspace.tsx`, `Composer.tsx`: Replaced non-composited `live-tool-shine` `background-position` animation with GPU-composited `opacity` shimmer and removed persistent `backdrop-filter` blur over scrolling `Timeline` and `Composer`.
   - `FilesPanel.tsx`: Eliminated duplicate `workspace.watch` on mount and stopped calling it after `unsupported_method`.

## Verification Commands & Actual Results

1. **Frontend Typecheck, Unit Tests & Production Build**:
   ```bash
   npx vitest run && npm run build
   ```
   - **45/45 Vitest test files passed (0 failed)**; `tsc --noEmit && vite build` passed in `19.15s`.

2. **Full-Feature & Smoothness Benchmark (`tests/e2e/desktop_full_perf_e2e.py`)**:
   ```bash
   uv run --no-project --python 3.13 --with playwright==1.66.1 python tests/e2e/desktop_full_perf_e2e.py
   ```
   - **11/11 checks passed (`all_passed: true`)**, **0 console errors**, **0 uncaught page errors**.
   - `initial_ready_ms`: **368 ms**
   - `panel_switch_ms`: `连接器` **80 ms**, `定时任务` **44 ms**, `新建会话` **146 ms**, `技能` (cold lazy chunk) **594 ms**
   - Active 40-token streaming + file write tool (`perf_proof.md`): **155 frames sampled**, `avg_frame_ms`: **16.67 ms**, `p95_frame_ms`: **16.80 ms**, **`effective_fps`: 60.0 FPS**.

3. **Antithesis Bombadil LTL Verification (`tests/e2e/bombadil/run_bombadil_and_desktop_e2e.py`)**:
   - **PASS (`all_passed: true`)**: `GET //etc/passwd` -> `404 Not found`; both `bombadil_real_kimi_03` (`843` trace lines) and `bombadil_deterministic_tools` (`769` trace lines, `proof_file_created: true`, `shell_denial_observed: true`) completed with **0 LTL violations**.

4. **Full Formal Verification (`scripts/kact/formal.py`)**:
   - **PASS**: `306 SMT obligations verified and replayed, 257336 TLA+ states in 14 bounded models`.

5. **Process Cleanup Verification**:
   - Verified `ALL_CLEAN_ZERO_REMAINING` via `ps` after all test runs.

## Explicitly Not Claimed

- **Windows / Linux native desktop runtime**: Verified on macOS arm64 only.
- **Native Tauri binary rebuild**: Verified against the freshly built `apps/web/dist` renderer and `aster-desktop-host` + `aster-acp` binaries; native Rust Tauri shell was unchanged.
