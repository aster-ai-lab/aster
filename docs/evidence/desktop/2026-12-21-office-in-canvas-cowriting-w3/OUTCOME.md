# Wave 3 Outcome: Aster Office In-Canvas Native Human-AI Co-Writing

Date: 2026-12-21
Host: macOS arm64 (`node` v26.13.1, `pnpm`, `rslib` v0.23.2, `vite` v8.3.8)
Model under real E2E: `aster` (`target/debug/aster-acp`) + `inkstone/deepseek-v4.1-flash-1214-3rd`

## Summary of Changes
1. **Protocol (`packages/office`)**:
   - Extended `WorkEditorAgentRequest` (`work-agent-request.ts`, re-exported in `core.ts`) with `WorkAgentAnchorRect`, `WorkAgentPresence`, `getAnchorRect`, `subscribeAnchor`, and `setAgentPresence`.
   - **Word (`work-document-selection-menu.ts`, `document-editor.tsx`)**: Added view-layer ProseMirror `Decoration.widget` AI collaborator caret + floating actor flag, zero-pollution in-paragraph red-deletion + green-insertion inline diff, live `coordsAtPos` anchor tracking, `BubbleMenu` suppression while AI review is active, and `Cmd/Ctrl+K` in-canvas trigger.
   - **Markdown (`work-markdown-selection-menu.ts`, `markdown-workspace.tsx`, `markdown-editor.tsx`)**: Added mirrored source collaborator overlay (`MarkdownSourceAgentOverlay`) aligned to `<textarea>` scroll/wrap metrics, live anchor rect tracking clipped cleanly across Split/Source/Visual, and `Cmd/Ctrl+J` trigger (preserving standard `Cmd/Ctrl+K` Add Link).
   - **Excel (`spreadsheet-editor.tsx`)**: Added AI collaborator selection frame overlay + smart top/right corner actor badge + hovered cell focus pulse ring + offscreen sheet-switch detection + `Cmd/Ctrl+K` trigger.
   - **PowerPoint (`presentation-editor.tsx`, `presentation-workspace.tsx`)**: Added scale-invariant Figma-style collaborator tag on the targeted slide element, zero-mutation live Ghost Preview inside `<SlideElementTextPreview>`, `.work-slide-stage`-scoped anchor rect tracking (never overlapping the left thumbnail rail), slide-switch offscreen detection, and `Cmd/Ctrl+K` trigger.
2. **Host In-Canvas Popover Engine (`apps/desktop/apps/web`)**:
   - Added zero-dependency deterministic placement engine (`floatingAnchor.ts` + `floatingAnchor.test.ts`).
   - Replaced the top docked suggestion banner in `OfficeEditor.tsx` & `Suggestion.tsx` with a zero-layout-shift anchored floating popover featuring directional arrow, drag-to-nudge handle, compact streaming pill, inline preview / diff toggles, and 34px `OffscreenReturnPill` (`Jump to target`).
   - Added 8 new Wave 3 i18n keys across all 8 locales (`1423/1423` exact key parity).
   - Added light/dark calibrated collaborator cursor, inline diff, Excel frame, and PPT Ghost Preview CSS in `index.css`.

## Verification Commands & Actual Results
- `packages/office` build: `(cd packages/office && ./node_modules/.bin/rslib build)` → **PASS** (exit 0, library + worker + DTS).
- `apps/desktop/apps/web` typecheck & build: `pnpm --dir apps/desktop/apps/web exec tsc --noEmit && pnpm --dir apps/desktop/apps/web run build` → **PASS** (exit 0, built in 4.89s).
- Focused Vitest unit suite: `pnpm --dir apps/desktop/apps/web exec vitest run src/components/drawer/floatingAnchor.test.ts src/components/drawer/officeFormatBadge.test.ts src/components/drawer/suggestionDiffMode.test.ts src/lib/officeProposalMessage.test.ts` → **PASS** (`4/4` files, `17/17` tests).
- 8-locale i18n key parity check → **PASS** (`1423` keys across `en`, `zh`, `zh-Hant`, `ja`, `ko`, `de`, `fr`, `es`; `missing=0, extra=0`).
- Real-model full-stack Visual E2E (`run-wave3-real-e2e.cjs` against real `aster-client serve` + `aster-acp` + `inkstone/deepseek-v4.1-flash-1214-3rd`):
  - `W3-Word`: **PASS** (8852ms, 0 pageErrors; `Cmd+K` anchored popover + compact streaming pill + zero-pollution in-paragraph diff + surgical DOCX ZIP diff `1/18` `word/document.xml`).
  - `W3-Excel-Dark`: **PASS** (8573ms, 0 pageErrors; dark grid collaborator frame + right-edge badge + beside-cell formula diff `=A1*2 → =A1*3` without overlap).
  - `W3-PPTX`: **PASS** (9693ms, 0 pageErrors; Figma collaborator tag + live Ghost Preview + Slide 2 34px Offscreen Return Pill + `Jump to target` + surgical PPTX ZIP diff `1/28` `ppt/slides/slide1.xml`).
  - `W3-Markdown`: **PASS** (7168ms, 0 pageErrors; Split mirror collaborator caret + anchored popover + disk `.md` update).
  - `W3-T03-Conflict`: **PASS** (6633ms, 0 pageErrors; amber conflict collaborator caret + amber floating conflict popover).
- Showcase site verification (`http://127.0.0.1:48720/`): **PASS** (`39/39` images loaded, `0` broken, `6` interactive compare tabs, `9` Wave 3 real-model cards + `5` WebM videos, `28` gallery cards, `0` page/console errors).
- `git diff --check` & `git -C apps/desktop diff --check`: **PASS** (exit 0).

## Explicitly Not Claimed
- Did not rebuild the native Tauri `.app` bundle (`Aster Dev.app`) or re-run native macOS `WKWebView` / Windows / Linux headed GUI E2E after the Wave 3 web/office changes.
- Did not run `cargo test` (no Rust files were modified in Wave 3).
- Multi-cell Excel hover-to-pulse focus ring was unit-wired and visually verified on single-cell `B1`, not separately screenshotted on a 3+ cell batch proposal in Wave 3.
