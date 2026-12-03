# Studio first-send and DOCX responsiveness audit

The source and fixture review ran on macOS 27.2.1 (26B131), ARM64, with parent checkout `ea450c930` and Studio `990086871` plus the current worktree changes. It produced no product source changes.

## #338 first send from New Task

Both home composers transfer the pending message to the newly created task. `AgentPage` adopts the new session and closes the home overlay within one page transition update. The test matrix exercised text and code fallback sends, preservation of the draft when creation fails, project retention until send, accessibility of the visible surface, the live composer handoff, and draft retention after worktree creation fails. Seven selected renderer tests passed. Hosts with native View Transitions follow the `document.startViewTransition` path in `transitionPage`. The test environment does not paint the native window. [Latest maintainer acceptance](https://github.com/aster-ai-lab/aster/issues/338#issuecomment-7279031126)

## #347 right-pane DOCX open and scroll

The reported loading heading and its description come from the `DocumentOpenView` workspace branch, reached via `WorkbenchFileEditor`. The regular DOCX then mounts `OfficeDocumentSurface`, which preloads the lazy editor modules while the document bytes load. The generic `WordFilePreview` plugin has separate coverage for staging and publishing DOCX markup. Its fixtures do not exercise the reported workspace editor route. All 56 workspace/editor/import tests and all 39 generic preview, inline artifact, and archive guard tests passed. [Latest maintainer acceptance](https://github.com/aster-ai-lab/aster/issues/347#issuecomment-7279031835)

The production Office importer returned nonempty document content for three checked-in DOCX files under Bun with the repository’s Happy DOM preload and its standard table constructors exposed. The following values are single, sequential importer timings collected using existing `aster-office.document.import-total` measurements.

| Workbench fixture | Archive bytes | Office import (ms) | Import path |
| --- | ---: | ---: | --- |
| `notice.docx` | 1,322 | 71.79 | Complete |
| `layout-report.docx` | 60,429 | 89.79 | Complete |
| `version-analysis-wide-table.docx` | 5,770 | 318.55 | Complete |

Source inspection showed that the large, plain DOCX worker and windowing path only applies when `word/document.xml` is the sole `word/` member and the body satisfies the 20,000 logical block threshold and format checks. Other DOCX packages take the complete OOXML route. The reporter’s `周报.docx` was absent from the repository fixture set, so its route could not be determined.

## Verification

From `apps/studio`, used `pnpm exec vitest run --project renderer` to run the named files with two focused first-send filters and the full selected DOCX files. [Renderer results](renderer-results.txt)

- First-send handoff and visibility: `WorkbenchHome.test.tsx`, `AgentPage.test.tsx`, and `AgentComposer.test.tsx`. 7 passed.
- Workspace path: `WorkbenchFileEditor.test.tsx`, `WorkspaceFileFrame.test.tsx`, `DocumentOpenView.test.tsx`, `OfficeDocumentSurface.test.tsx`, and `OfficeImportCompatibility.test.ts`. 56 passed.
- Adjacent previews and archive guard: `WordFilePreview.test.tsx`, `officeZipPreflight.test.ts`, and `MessageOfficeArtifact.test.tsx`. 39 passed.
- Ran `importWorkDocumentFile` on the three existing files with `bun --preload ./packages/ui/src/__tests__/preload.ts` in the parent checkout. [Importer measures](docx-import-metrics.jsonl)

## Explicitly not claimed

No native window was driven during this review. #338 still needs a recording in released macOS v0.2.3 with the corresponding session ID and frame timings from submit through the visible conversation and first assistant text. #347 still needs the reporter’s original DOCX opened in released macOS v0.2.3, with time to visible content and chat scrolling frame rate after opening. The importer measurements omit reading from the native workspace, WebKit layout, editor mount, first paint, and scrolling. Both issues still require their reported-scenario checks.
