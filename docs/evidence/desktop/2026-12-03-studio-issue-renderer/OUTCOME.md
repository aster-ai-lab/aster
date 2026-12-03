# Studio issue renderer verification

Studio baseline `990086871364621af44ec177cb7a389711ef9ca1`. macOS arm64, Node 26.13.1, pnpm 12.6.0. The renderer results use this checkout's Studio source. The native ACP read uses the recorded CLI 0.4.10 artifact.

| Issue | Observed in this pass |
| --- | --- |
| [#335](https://github.com/aster-ai-lab/aster/issues/335) | Prior source-built macOS verification physically dragged PNG, HTML and Markdown from Finder outside the input and kept the Aster UI. Current MainApp renderer tests passed. [Prior Finder evidence](../2026-11-27-open-issue-regressions/OUTCOME.md) |
| [#336](https://github.com/aster-ai-lab/aster/issues/336) | Reproduced three missing KaTeX renders in the actual Aster task reply component. The separate task renderer now uses the shared math, bracket parser and stylesheet, and honors the existing single-dollar preference. Four tests pass, covering the reported arithmetic, inline and multi-paragraph display math during streaming, and both preference states. |
| [#337](https://github.com/aster-ai-lab/aster/issues/337) | Reproduced Home text leaking into the previous session editor and being cleared when returning. Home and conversation composers now restore drafts from their respective stores. Returning via New Task preserves a Home draft. Clicking New Task from Home retains its existing explicit clear behavior. |
| [#338](https://github.com/aster-ai-lab/aster/issues/338) | The Home first-send transfer, pending-scope handoff and composer transition contracts passed. Actual white-frame duration needs a native recording across a fresh first send. |
| [#339](https://github.com/aster-ai-lab/aster/issues/339) | All 33 permission renderer tests passed. The exact packaged macOS ACP reported mode `yolo`, returned the expected bytes from a synthetic file inside the active workspace and ended the turn, with zero permission requests. The issue thread's original denial cited an out-of-workspace path. [Wire receipt](permission-wire.json) |
| [#347](https://github.com/aster-ai-lab/aster/issues/347) | All 12 Word preview unit tests passed, including the detached render/commit transitions. Real scroll performance and the original attachment's time to render remain separate observations. |
| [#348](https://github.com/aster-ai-lab/aster/issues/348), [#350](https://github.com/aster-ai-lab/aster/issues/350) | Reproduced a newly selected project being routed to the mounted previous session's workspace callback. Home now keeps the choice pending for adoption by the next task. Verified pending selection, the prior callback staying untouched and the existing new-task scope handoff. |

## Test results

- Six reported-path assertions failed against the pre-fix sources, including both draft/navigation paths, the project callback path and the three math cases. The existing literal-dollar case passed.
- Five draft/project focused cases passed. The broader routing selection passed 18 cases. Four math cases passed.
- Four existing MainApp/markdown/Word preview files passed 84 tests. Three permission renderer files passed 33. Nine Studio land performance/layout files passed 183.
- Four composer/project files yielded 206 passed and 9 failed. The same command with the affected files loaded from their exact Studio HEAD blobs yielded 204 passed and the same 9 failures.
- Forty-three task-conversation and markdown files yielded 488 passed, 13 failed and one skipped. The same command with the affected math component and test loaded from the exact Studio HEAD blobs yielded 484 passed, the same 13 failures and one skipped.
- The scoped diff passed `git diff --check`. Scoped ESLint reported no errors and warnings on existing imports and hooks. The scoped composer OXLint flagged an existing default React import. The repository web typecheck remains red. Comparing the same TypeScript project through a compiler host that substituted the six exact HEAD blobs counted the same 309 diagnostics by path, error code and message.

[Counts and named failures](tests.tsv)

## Commands

Run the Studio checks from `apps/studio`. The test-file filters select the existing renderer test files. The comparison substituted only the relevant source and test blobs at Vite's pre-transform, retaining this checkout and its installed dependencies.

```sh
pnpm test:renderer --maxWorkers=2 src/renderer/components/composer/variants/__tests__/AgentComposer.test.tsx src/renderer/pages/agents/__tests__/WorkbenchHome.test.tsx -t 'keeps the home and existing session drafts|keeps a picked home project|returns from a session without clearing|clears the draft without|hosts the Cherry composer and clears'
pnpm test:renderer src/renderer/pages/agents/taskConversation/__tests__/TaskConversationMessage.test.tsx -t 'LaTeX|single-dollar'
pnpm test:renderer src/renderer/pages/agents/taskConversation/__tests__ src/renderer/components/markdown/__tests__/AppMarkdown.test.tsx src/renderer/components/markdown/__tests__/remarkLatexMath.test.ts
pnpm test:renderer --maxWorkers=2 src/renderer/components/composer/variants/__tests__/AgentComposer.test.tsx src/renderer/pages/agents/__tests__/WorkbenchProjectTray.test.tsx src/renderer/pages/agents/__tests__/WorkbenchProjectPicker.test.tsx src/renderer/pages/agents/__tests__/WorkbenchScopePicker.test.tsx
pnpm test:renderer --maxWorkers=2 src/renderer/windows/main/__tests__/MainApp.test.tsx src/renderer/components/markdown/__tests__/remarkLatexMath.test.ts src/renderer/components/markdown/__tests__/AppMarkdown.test.tsx src/renderer/components/FilePreview/plugins/word/__tests__/WordFilePreview.test.tsx
pnpm test:renderer WorkbenchPermissionPicker workbenchPermissionPostures
pnpm typecheck:web
```

Run the land contracts and ACP wire replay from the Aster repository root. The archive argument is the directory of extracted, verified official macOS CLI files.

```sh
python3 scripts/studio_land_guard.py contracts
python3 -B docs/evidence/desktop/2026-12-03-studio-issue-renderer/permission-wire.py docs/evidence/code/2026-12-02-tui-recovery-acceptance/replay.py "$ASTER_CLI_ARCHIVE_DIR"
```

[Official native pair provenance](../../code/2026-12-03-tui-release-acceptance/release-cli-macos/artifact-source.json)

## Explicitly not claimed

- Released macOS Studio Finder non-input and composer-target drops, the exact reporter session rendered in an installed Studio package, or OS process restart retaining drafts.
- Native frame timing on first send, native permission picker through the Studio host into the tool, or the reporter's original DOCX rendering time and scroll performance.
- An installed Studio package containing these patches, a clean full renderer suite, or remote issue closure.
