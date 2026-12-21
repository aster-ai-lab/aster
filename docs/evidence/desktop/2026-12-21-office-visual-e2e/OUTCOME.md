# Outcome: Aster Office Full-Stack Visual End-to-End Test Suite (Track 1)

- **Date**: 2026-12-21
- **Host / Toolchain**: macOS arm64 (`darwin arm64`), Node.js v26.13.1, Bun v1.4.4, Playwright v1.66.1 (`chromium_headless_shell-1260` + `ffmpeg-1013`), native macOS `WKWebView`
- **Repos / Branch**: `/Users/roylin/code/aster` (`main`) and `/Users/roylin/code/aster/apps/desktop` (`main`)
- **Approved Plan**: [office-visual-e2e-plan.md](file:///Users/roylin/.gemini/antigravity/brain/a979a297-4cf4-40eb-8193-1e3122925bb1/office-visual-e2e-plan.md)
- **Interactive HTML Dashboard**: [visual-e2e-report.html](file:///Users/roylin/.gemini/antigravity/brain/a979a297-4cf4-40eb-8193-1e3122925bb1/visual-e2e/visual-e2e-report.html)
- **Visual Walkthrough**: [visual-e2e-walkthrough.md](file:///Users/roylin/.gemini/antigravity/brain/a979a297-4cf4-40eb-8193-1e3122925bb1/visual-e2e-walkthrough.md)

## Real Full-Stack Bug Caught & Fixed During Visual E2E

- **Root cause**: Running `S3` inside the real full-stack `Workspace` + `Shell` revealed that pressing `Escape` failed to dismiss a temporarily expanded collapsed Ribbon panel because [Workspace.tsx](file:///Users/roylin/code/aster/apps/desktop/apps/web/src/components/drawer/Workspace.tsx#L166-L170) calls `e.stopPropagation()` on `Escape` in React's bubble phase before `document` bubble listeners fire.
- **Fix**: Updated [work-office-chrome.tsx](file:///Users/roylin/code/aster/packages/office/src/internal/features/work/editors/work-office-chrome.tsx#L231-L250) to listen in capture phase (`true`) following the existing [office-task-pane.ts](file:///Users/roylin/code/aster/packages/office/src/internal/features/work/editors/office-task-pane.ts) precedence contract (deferring to open dialogs, popovers, menus, listboxes, and `[data-office-escape-consumer="true"]` inputs, and stopping propagation once the temporary ribbon dismisses).

## Verification Commands & Actual Results (Final Build)

| Check | Exact Command | Actual Result |
|---|---|---|
| Full-Stack Visual E2E (`S1`–`S8`) | `node "$SCRATCH/visual-e2e/run-visual-e2e.cjs"` | **PASS (8/8)** — **36 hard assertions**, **21 annotated frames**, **7 recorded WebM videos** (`S1.webm`–`S7.webm`), **7 Playwright Traces** (`S1.zip`–`S7.zip`), `0` pageerrors, `0` console errors, `0` external requests, total `62.1s` |
| Disk Surgical ZIP Proofs (`S2`, `S4`) | Verified inside `run-visual-e2e.cjs` via `JSZip` byte diff | **PASS** — DOCX changed **1/18** parts (`word/document.xml`); PPTX changed **1/28** parts (`ppt/slides/slide1.xml`) |
| Interactive HTML Dashboard Generation & Smoke Check | `node "$SCRATCH/visual-e2e/build-visual-report.mjs"` + Chromium load check | **PASS** — `visual-e2e-report.html` (`45.9 KB`), **5** interactive Before/After comparison pairs, `23/23` loaded images (`brokenImgs: []`), `7` videos, `8` scenario cards, `0` JS errors |
| `S8` 30× Open/Close Leak & Offline Boundary | Invoked by `S8` via `verify-open-close-30x.cjs` | **PASS** — `officeChunkLoadedBeforeEdit: false`, `blockedExternal: 0`, `offlineDocxDownloadValid: true`, `openToReadyMs p50=108ms / p95=809ms / max=818ms`, C10→C30 growth: `jsHeapUsedMB: +2.46 MB`, `nodes: 0`, `listeners: 0` |
| `S8` Native macOS arm64 `WKWebView` Suite | Invoked by `S8` via `run-wkwebview-suite.cjs` | **PASS (16/16)** — `WK-1` through `WK-16` all green |
| `packages/office` typecheck, build & unit tests | `(cd packages/office && bun run typecheck && bun run build && bun run test)` | **PASS** — `tsc --noEmit` 0 errors; Rslib built; **142 pass, 0 fail, 830 `expect()` calls** across 30 files |
| Official 7-group Chromium E2E | `(cd apps/desktop/apps/web && node scripts/office/run.cjs workspace md docx formatted rich xlsx pptx)` | **PASS (7/7)** — `workspace`, `md`, `docx`, `formatted`, `rich`, `xlsx`, `pptx` all green |
| Desktop Web i18n, Vitest & production build | `(cd apps/desktop/apps/web && npm run check:i18n && npm test && npm run build)` | **PASS** — **1415 keys × 8 locales**; **27/27 files, 172/172 tests** passed; Vite build clean |
| Git Hygiene | `git diff --check && git -C apps/desktop diff --check` | **PASS** — both on `main`, exit code 0 |

## Per-Scenario Visual E2E Breakdown

| ID | Category | Duration | Assertions | Frames | Media & Key Metrics |
|---|---|---:|---:|---:|---|
| **S1** | Full-Stack | `2.8s` | 5 | 4 | `videos/S1.webm` · `traces/S1.zip` · `officeChunkLoadedBeforeEdit=false` · `docxEditReadyMs=259ms` |
| **S2** | Word | `4.4s` | 7 | 5 | `videos/S2.webm` · `traces/S2.zip` · Bubble pill `128×28px` · ZIP diff `1/18` (`word/document.xml`) |
| **S3** | Excel | `6.1s` | 7 | 3 | `videos/S3.webm` · `traces/S3.zip` · Calibrated dark grid + monospace formula diff + `Escape` ribbon dismiss |
| **S4** | PowerPoint | `4.0s` | 5 | 3 | `videos/S4.webm` · `traces/S4.zip` · Font size `42.7` · ZIP diff `1/28` (`ppt/slides/slide1.xml`) · Responsive layers toggle |
| **S5** | Markdown | `4.1s` | 4 | 2 | `videos/S5.webm` · `traces/S5.zip` · Single-row ribbon `38px` · Sans-serif prose diff · 412 Disk Compare |
| **S6** | Recovery | `5.5s` | 3 | 2 | `videos/S6.webm` · `traces/S6.zip` · T03 amber conflict anchor + crash draft recovery card |
| **S7** | Theme & i18n | `2.9s` | 3 | 2 | `videos/S7.webm` · `traces/S7.zip` · Dark menu luminance `17.4` · 520px German overflow `0px` |
| **S8** | Stability | `23.7s` | 2 | 0 | 30× leak (`nodes +0`, `listeners +0`, `p50=108ms`) + Native macOS `WKWebView` `16/16` |

## Explicitly Not Claimed

- **Track 2 (`Aster Dev.app` Tauri native shell bundle) & Track 3 (`live.sh --live-codex` live LLM call)**: Approved plan executed **Track 1** (deterministic local WebSocket turn replay over real `aster-client serve` + production `apps/desktop/apps/web/dist`). Live remote LLM calls, signed Tauri `.app` packaging, and `scripts/check_desktop_office.py` embedded-binary byte checks were not executed in this run. `/Applications/Aster.app` was not modified.
- **Windows & Linux WebView engines**: Verified on macOS arm64 (`WKWebView` + Headless Chromium). Windows `WebView2` and Linux `WebKitGTK` were not executed on this host.
- **Rust workspace tests**: No Rust source files were modified; `cargo test` was not re-run.
