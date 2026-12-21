# Outcome: Aster Office Real-Model Visual End-to-End Test Suite (`aster · inkstone/deepseek-v4.1-flash-1214-3rd`)

- **Date**: 2026-12-21
- **Execution Mode**: Plan A — 100% real `aster-client serve` + real `target/debug/aster-acp` (`v9.5.0`) + real **`inkstone/deepseek-v4.1-flash-1214-3rd`** (`DeepSeek Flash 1214`) + production `apps/desktop/apps/web/dist` driven by headless Chromium Playwright (**zero mouse movement, zero window focus theft**).
- **Host / Toolchain**: macOS arm64 (`darwin arm64`), Node.js v26.13.1, Playwright v1.66.1 (`chromium_headless_shell-1260` + `ffmpeg-1013`)
- **Repos / Branch**: `/Users/roylin/code/aster` (`main`) and `/Users/roylin/code/aster/apps/desktop` (`main`)
- **Interactive Real-Model HTML Dashboard**: [real-model-e2e-report.html](file:///Users/roylin/.gemini/antigravity/brain/a979a297-4cf4-40eb-8193-1e3122925bb1/real-model-e2e/real-model-e2e-report.html)

## Real-Model Production Edge Cases Caught & Fixed

Running a real LLM (`inkstone/deepseek-v4.1-flash-1214-3rd`) immediately exposed two real-world formatting/layout edge cases that mock tests never triggered:

1. **Unfenced & Single-Line Proposal JSON in Chat Timeline** ([officeProposalMessage.ts](file:///Users/roylin/code/aster/apps/desktop/apps/web/src/lib/officeProposalMessage.ts), [officeProposalMessage.test.ts](file:///Users/roylin/code/aster/apps/desktop/apps/web/src/lib/officeProposalMessage.test.ts)):
   - Real `inkstone/deepseek` sometimes emits `aster-work-proposal/v1` as a bare trailing JSON object (no fences), a single-line `` ```json {...}``` `` fence, or inline backticks `` `json {...}` ``.
   - Extended `parseOfficeProposalReply` to match fenced (multi-line & single-line), inline backtick, and bare trailing `aster-work-proposal/v1` JSON objects cleanly while preserving ordinary chat messages untouched. Added unit tests covering all 3 real-model variants.
2. **Long Real Model Identity Pill Clipping** ([Suggestion.tsx](file:///Users/roylin/code/aster/apps/desktop/apps/web/src/components/drawer/Suggestion.tsx#L316-L320)):
   - Long strings like `aster · inkstone/deepseek-v4.1-flash-1214-3rd` previously centered inside `<Badge>` and clipped both left (`ast`) and right (`rd`). Switched to `justify-start` with inner `truncate` and `title={agentIdentity}` tooltip so it cleanly truncates at the end (`aster · inkstone/deepseek-v4.1-flash-12…`).

## Real-Model Scenario Results (`R1`–`R6`, 6/6 PASS · 29 Assertions · 61.1s)

| ID | Format / Scope | Real Model Turn Latency | Real Model Output (`inkstone/deepseek-v4.1-flash-1214-3rd`) | Verified Artifacts & Proofs |
|---|---|---:|---|---|
| **R1** | Handshake, FilesPanel Badges & Lazy Preview | `2744 ms` | `READY` (thread `aster:b3dc15ba-b86e-440f-b0e4-014be6e62c7b`) | `videos/R1.webm` · `traces/R1.zip` · `officeChunkLoadedBeforeEdit=false` · `W/X/P/M` badges |
| **R2** | Word Co-Writing Loop | `9906 ms` | `"Aster Q4 Launch Readiness"` | `videos/R2.webm` · `traces/R2.zip` · Left Chat folded + Right blue anchor · **DOCX ZIP surgical diff `1/18` (`word/document.xml`)** |
| **R3** | Excel Formula Diff + Dark Grid + `Escape` | `1349 ms` | `"=A1*3"` | `videos/R3.webm` · `traces/R3.zip` · Monospace formula diff + calibrated dark grid + `Escape` dismisses floating ribbon + valid XLSX save |
| **R4** | PowerPoint Rewrite + `42.7` + Anchored Ring | `4853 ms` | `"Q4 Product Roadmap"` | `videos/R4.webm` · `traces/R4.zip` · Font size `42.7` + blue element ring + **PPTX ZIP surgical diff `1/28` (`ppt/slides/slide1.xml`)** |
| **R5** | Markdown Split + Disk Conflict Compare | `4891 ms` | `"Our engineering team delivered human-AI co-writing in four formats."` | `videos/R5.webm` · `traces/R5.zip` · Single-row `38px` toolbar + sans-serif diff + TS code untouched + 412 Compare |
| **R6** | Real-Model T03 Conflict + Recovery + Dark/520px `de` | `5382 ms` | `"Aster Sample Overview"` | `videos/R6.webm` · `traces/R6.zip` · Amber T03 anchor + crash recovery card + dark menu lum `17.4` + 520px `de` overflow `0px` |

## Additional Verification Commands (Final Build)

| Check | Command | Actual Result |
|---|---|---|
| Desktop Web i18n, Vitest & Build | `(cd apps/desktop/apps/web && npm run check:i18n && npm test && npm run build)` | **PASS** — **1415 keys × 8 locales**; **27/27 files, 173/173 tests** passed (`officeProposalMessage.test.ts` 5/5); Vite build clean in `1.78s` |
| Interactive HTML Dashboard Self-Check | Chromium load check on `real-model-e2e-report.html` | **PASS** — `17/17` images loaded (`brokenImgs: []`), `6` WebM videos, `6` scenarios, `0` JS errors |
| Git Hygiene | `git diff --check && git -C apps/desktop diff --check` | **PASS** — both on `main`, exit code 0 |

## Explicitly Not Claimed

- **Native `agent-desktop` macOS window automation**: As empirically verified prior to Plan A, `agent-desktop@1.4.1` in strict non-focus-stealing headless mode on macOS was blocked by 3 platform constraints: `screen_recording: denied` (`PERM_DENIED` on screenshots), `WKWebView` ignoring `AXValue`/`AXSelectedText` on unfocused `<textarea>` (`ACTION_FAILED`), and `combobox`/menu popups requiring `--headed` (`POLICY_DENIED`). Per user approval, real-model visual E2E ran via Plan A (real `aster-client serve` + real `aster-acp` + production `apps/web/dist` in headless Chromium, zero mouse/focus theft).
- **Re-embedding the two final web fixes into `Aster Dev.app`**: The two fixes discovered during real-model testing (`officeProposalMessage.ts` and `Suggestion.tsx`) are built into `apps/desktop/apps/web/dist` and verified by `R1`–`R6`, but `Aster Dev.app` (built earlier before those 2 web edits) was not re-linked with `cargo build -p aster-desktop` yet. `/Applications/Aster.app` was not modified.
- **Windows / Linux runtimes**: Executed on macOS arm64 only.
