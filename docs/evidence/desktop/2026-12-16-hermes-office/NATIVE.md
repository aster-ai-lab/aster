# Native Aster workspace verification

macOS 27.2 arm64. The user allowed one foreground launch and one restart of a dedicated test instance. All subsequent agent-desktop actions used accessibility references without physical mouse input. A temporary profile and a local model fixture supplied the chat. No installed app or user conversation was replaced.

## Build and launch

The following commands describe both builds from the checkout root. The second used the updated right drawer and Word layout.

```sh
acp="$PWD/target/release/aster-acp"
pnpm --dir apps/desktop/apps/web build
(cd apps/desktop/apps/desktop && CI=true pnpm dlx @tauri-apps/cli@2.12.6 build --debug --ci --bundles app --config "{\"bundle\":{\"macOS\":{\"files\":{\"MacOS/aster-acp\":\"$acp\"}}}}" -- --locked)
codesign --verify --deep --strict apps/desktop/target/debug/bundle/macos/Aster.app
```

The local fixture launcher staged a conversation using the current aster-client and headless Chromium, stopped that server, then spawned `apps/desktop/target/debug/bundle/macos/Aster.app/Contents/MacOS/Aster --new-instance` with an isolated HOME. The app used its embedded core and bundled ACP. The local launchers and captures are in apps/desktop/target/native-preview-q8yhslxd. The first native PID was 28536, window w-200632. The updated PID was 50006, window w-200773. Both startup checks used agent-desktop list-windows, snapshot and screenshot. The signed debug bundles used local ad hoc signing.

## Results

- On the first native build, `python3 drive.py home-native`, `python3 drive.py home-native 'Office 文档' chat-native`, `python3 drive.py chat-native report.docx word-native`, `python3 -u steps.py` and `python3 -u resume.py` produced 17 visually reviewed checkpoints in index.html. The first checkpoint opens a seeded chat. During the first pass the active tab changed during capture. Reacquired the window and repeated the affected cases from ledger.xlsx while the window was in the background. Inspected Word, Excel sheet changes, slide navigation, error and retry, file replacement, refresh, closing and reopening. Restored the sample files.
- Before the fix, a 1791 × 1063 headless viewport measured 210.9 px below the Word page. A drag starting 4 px left of the drawer missed its 4 px handle. After the fix, the same `node /tmp/hermes-check/resize.cjs "$acp" browser` scenario from apps/desktop measured a 12 px bottom inset and widths 480, 600 and 520 px. A second 1440 × 900 trial passed with single-step mouse moves. The browser was headless throughout.
- `pnpm --dir apps/web test` from apps/desktop passed 90 tests. The renderer build, native build, local signature check and diff checks passed.
- After restart, `python3 -u verify.py` opened the same report in the real application via AXPress. fixed-word.png shows the page filling the available height. fixed-splitters.json reports a 12 × 820 px right separator and 531 px workspace. The original native test gallery predates this change.
- Two initial browser smoke attempts timed out on the new drag assertion. Reproduction showed that CDP mouseMoved without the left button field lost the drag target. Sending button left and buttons 1 restored capture. The isolated CDP test measured 480 → 576 → 480 px. No application change was needed for this test driver issue.

- The next smoke attempt timed out on the reverse drag. The final script checks both the intermediate width before releasing and the persisted width after two animation frames. `ASTER_SMOKE_TLS_PROXY=1 TMPDIR=/tmp CHROME_PATH="$HOME/Library/Caches/ms-playwright/chromium-1255/chrome-mac-arm64/Google Chrome for Testing.app/Contents/MacOS/Google Chrome for Testing" node apps/web/scripts/smoke.mjs` from apps/desktop passed all 13 preview cases, including both directions of resizing. The production browser and HTTPS reverse proxy phases passed with overall exit code 0. A supplemental `node /tmp/hermes-check/repeat.cjs "$acp" browser` verified six consecutive round trips (12/12 changes, 480 to 576 px and back). The repeat harness waited for model detection after an initial test setup timeout.

## Explicitly not claimed

No system-level pointer drag was injected. The native window check verified appearance and accessibility geometry. The drag itself ran inside headless Chromium. The updated build was checked for the changed layout, without repeating the entire Office matrix in the second native process. No notarization, installation or public release.
