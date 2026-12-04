# Word preview in Studio

Word import reuses the parsed document body for section layout and model creation. The importer keeps the existing semantic normalizers for notes, links and fields. The editor chunk starts loading while the workspace reads the file. The side pane preserves conversation focus, and loaded inline Word previews retain their containment when they enter the viewport. [Studio PR 19](https://github.com/aster-ai-lab/studio/pull/19) · [Issue #347](https://github.com/aster-ai-lab/aster/issues/347)

Four imports of the synthetic weekly report each used four HTML parses in production code, compared with seven in the retained baseline. The probe used one additional parse per import to verify the visible marker. HTML, page layout and model root digests matched the baseline on all four imports. Office passed 75 tests, TypeScript checking and the library build. Studio passed 56 focused renderer cases and 183 layout contracts. [Synthetic report](周报.docx) · [Baseline](import-baseline.json) · [New import replay](import-samples.json)

The broader, locally notarized macOS ARM64 package previously opened this report with its marker readable at 553.90 ms after the second mouse-down. The successful guarded replay recorded 1,422 window frames across eight 24-event wheel bursts. Median changing chat samples per second went from 48.33 to 46.87 upward and from 49.27 to 49.45 downward after opening the preview. These are observations of the sampled conversation region. [Notarized preview receipt](notarized-preview.json)

```sh
(cd packages/office && bun run test && bun run typecheck && ./node_modules/.bin/rslib build)
(cd apps/studio && ./node_modules/.bin/vitest run --project renderer \
  src/renderer/pages/agents/taskConversation/__tests__/MessageOfficeArtifact.test.tsx \
  src/renderer/pages/documents/__tests__/OfficeDocumentSurface.test.tsx \
  src/renderer/pages/documents/__tests__/WorkspaceFileFrame.test.tsx)
just studio-contracts
bun --preload ./packages/ui/src/__tests__/preload.ts \
  docs/evidence/code/2026-12-04-word-preview/replay-import.ts "$PWD" \
  docs/evidence/code/2026-12-04-word-preview/周报.docx
```

## Explicitly not claimed

The Word input is the generated fixture. The caller's original document, refresh rates between sampled frames and public Desktop performance remain unverified.
