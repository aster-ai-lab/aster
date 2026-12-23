# Cross-document review in both desktop clients

On macOS arm64 with Bun 1.4.4, Node 26.13.1, pnpm 12.18.0, Python 3.12 and Playwright 1.66.1, from the root of the checkout:

```sh
(cd packages/office && bun test tests/agent-proposal-boundary.test.ts && bun run build)
e=docs/evidence/desktop/2026-12-23-office-batch
for app in desktop work; do
  pnpm --dir apps/$app/apps/web typecheck
  pnpm --dir apps/$app/apps/web check:i18n
  pnpm --dir apps/$app/apps/web test src/components/drawer/officeBatch.test.ts src/lib/officeProposalMessage.test.ts
  bash "$e/build.sh" "$app"
  PLAYWRIGHT_BROWSERS_PATH="$PWD/target/k-dev/pw-browsers" target/k-dev/web-driver/bin/python -B "$e/batch.py" "$app"
done
```

- The initial browser scenario rejected an otherwise valid reply that included a Markdown code block. The package regression test reproduced this with 6 passes and 1 failure. After fixing JSON extraction, all 7 tests and 63 assertions passed. Multiple matching replies still fail closed.
- Both clients passed type checking, localization (1,496 keys across 8 languages) and 12 targeted tests each. The tests cover overlapping document labels, unchecked targets, version changes, closed or unwritable drafts, duplicate or forged changes, limits and Markdown handling.
- The build script creates synthetic documents, builds the Office harness from local sources with Vite, and builds the corresponding debug client with all features. The Python driver launches that client using `aster-client serve --port 0` with an isolated home and a project path containing spaces and Chinese characters. It opens the harness in Chromium and simulates only the agent turn. The harness verifies the transmitted text matches the expanded review prompt.
- Both browser runs passed. Each started with only the active tab selected, added three documents and verified the full manifest of nine targets. Accepting four suggestions marked all four editors dirty while keeping the original bytes on disk. Individual saves were checked by reopening the ZIP parts and comparing all DOCX paragraphs, XLSX cell addresses and values, and PPTX text in the fixture. Markdown matched the expected bytes including CRLF and its code block.
- Each run then generated four more changes and manually edited Word before applying, with Word staged last. The conflict left the manual text intact and the other three documents clean. Neither scenario raised a page error.

## Explicitly not claimed

This check covers draft edits and separate saves. There is no cross-file disk transaction or rollback for unexpected exceptions during editor dispatch. The review excludes unsupported content such as mixed-style Word paragraphs, spreadsheet formulas and locked cells. Requests exceeding the proposal limits are refused. This run does not verify a remote model, native WebView2, packaged builds or other operating systems.
