# Desktop #408 — Arrow controls after Chinese text entry

On macOS 27.2 arm64 I replayed the reported input at the textarea boundary.
The unmodified Desktop renderer at `e434e04` accepted five U+001D insertions
after “另外”. Its change handler copied the value into the draft. The WebKit
probe returned code points `[21478, 22806, 29, 29, 29, 29, 29]`. Standard
left and right navigation alone produced no control characters in Chromium.

Desktop `a990bab` restores the pre-edit value and selection when a direct
`insertText` event consists entirely of U+001C through U+001F. The early return
keeps those events out of history, suggestions and persisted drafts. Paste,
composition and ordinary typing still follow their existing paths.

## Checks

The source snapshot contained `git archive e434e04 apps/web` and then only the
two changed files from the fix. Both were compared byte for byte with
`git show a990bab:apps/web/<file>`. I used the installed web dependencies
and the existing Office output, separate Vite output directories, Node
24.21.0, Vitest 5.1.2 and Vite 8.3.8. The first pnpm invocation refused a
linked dependency directory, so the commands below used the installed
executables directly. Playwright 1.62.1 required the explicit installed
Chrome for Testing headless shell path (161.0.8219.4).

Run from the Desktop `apps/web` snapshot. Set `E` to this evidence directory,
`B` to an empty temporary directory, `PW` to Playwright's absolute
`index.mjs` path and `CHROME_PATH` to the installed headless shell. Use
`baseline` on the original revision and `final` on the fixed revision.

```sh
export B PW CHROME_PATH
./node_modules/.bin/vite build --mode mock --outDir "$B/$build"
node "$E/composer.mjs" "$build"
SDKROOT="$(xcrun --sdk macosx26.5 --show-sdk-path)" swiftc "$E/webkit.swift" -o "$B/wk"
./node_modules/.bin/vite preview --mode mock --outDir "$B/$build" --host 127.0.0.1 --port 53408 --strictPort
# While the preview is running, in a second shell
"$B/wk" 'http://127.0.0.1:53408/t/codex%3A019a7f3e-raw-log?lang=en' "$E/webkit.js" "$build"
```

- [Chromium replay](composer.mjs) failed at the first width on the baseline.
  Both widths (1200 and 390 px) passed after the change. The checks include
  CDP composition and commit, caret movement, repeated control input, storage,
  selection replacement, mid-string edits, paste including a literal control,
  slash and empty drafts.
- The [system WebKit replay](webkit.js) failed on the baseline and passed
  1/1 on the fix. The freshly compiled nonpersistent WKWebView loaded each
  corresponding mock renderer build from loopback.
- `./node_modules/.bin/vitest run src/components/chat/composerHistory.test.ts src/components/chat/composerFit.test.ts`
  passed 9/9. `./node_modules/.bin/vitest run` passed 184/184 in 29 files.
- `./node_modules/.bin/tsc --noEmit`, `./node_modules/.bin/vite build --outDir "$B/product"`,
  `node --check scripts/smoke.mjs` and `git diff --check` passed. Vite
  reported existing large chunks and browser externalization of crypto.

## Explicitly not claimed

The reported physical keyboard and Chinese IME sequence on macOS 26.5.1
was not reproduced. Control insertion was synthetic. The tests used the
actual web composer and mock transport, without running the full WebSocket
smoke suite, installed Desktop application or a live agent. Existing drafts
were not migrated. No Linux or Windows native input behavior was tested.
