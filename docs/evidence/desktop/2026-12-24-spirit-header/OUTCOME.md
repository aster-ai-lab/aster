# New task modes and panel controls

Aster Desktop and ToWork use the bundled agent's advertised YOLO choice for new interactive tasks with no remembered selection. An explicit Normal selection now survives option refresh. Existing conversations use the prior resolution path. An older preference that had already been deleted when selecting Normal cannot be reconstructed.

New bundled schedules store an explicit mode. Legacy schedules omit the field until the user chooses a mode. Planning-only schedules retain priority. External agents do not receive this setting.

## Checks

Run from each client checkout on macOS 27.2 arm64 with Rust 1.97.1 unless stated otherwise.

- `pnpm --dir apps/web test` passed 240 tests per client, including three task mode cases.
- `cargo test --locked -p aster-proto` passed 198 tests per client and regenerated the TypeScript bindings.
- `cargo fmt --all -- --check` and `git diff --check` passed in both checkouts.
- From the parent, `just desktop-shared-check` verified 71 shared sources and both identities. `python3 -B tests/desktop_shared.py` passed four tests.
- `pnpm --dir apps/web typecheck` passed in both clients.
- `cargo test --locked --workspace --lib tasks::` passed eight tests per client.
- `cargo clippy --locked --workspace --all-targets -- -D warnings` and `cargo clippy --locked -p aster-core -p aster-proto --all-targets --no-deps --all-features` passed in both clients.
- `cargo test --locked --workspace` passed 541 tests for Aster Desktop and 551 for ToWork. Each had 15 ignored and zero failed. The focused counts above overlap the full runs.

## Browser checks

The initial ToWork Windows layout at 1697 CSS pixels had a measured clearance of -125 pixels between the panel close button and the window controls. The fixture mounts the actual panel and caption buttons in Chromium, intercepts native window requests, and captures the task dialog save callback. It removes its temporary Vite entry on exit.

Both clients passed five layout cases and six schedule cases each. Windows layouts at 1697 and 1100 pixels had 11 pixels of clearance and distinct click targets. The 1099-pixel case used a dialog. macOS and browser layouts at 1290 pixels kept their usual alignment. Saves covered new YOLO, legacy, saved Auto, planning-only, external agent and manual Normal. The first ToWork rerun encountered an occupied port and timed out. The successful run used 16202.

From the parent, set `d=desktop` and `port=16173`, then repeat with `d=work` and `port=16202`. Run the Vite server and driver in separate terminals with the same variables.

```sh
(cd apps/$d/apps/web && node node_modules/vite/bin/vite.js --host 127.0.0.1 --port "$port" --strictPort)
PLAYWRIGHT_BROWSERS_PATH="$PWD/target/k-dev/pw-browsers" target/k-dev/web-driver/bin/python docs/evidence/desktop/2026-12-24-spirit-header/check.py "$d" "$port"
```

## Native acceptance on 2026-12-24

Both hosts were rebuilt on macOS 27.2 arm64 with the current Rust and TypeScript changes. Each ran on macOS arm64 and on the Windows 11 x64 console of the 4090 test machine. The four test processes used distinct temporary homes, freshly built renderer directories and existing per-platform ACP companions. The only configured model endpoint was a synthetic OpenAI-compatible loopback responder returning `MODE-CHECK-OK`, forwarded over SSH for Windows. It returned no tool calls.

From each client checkout, with the repository root in `ROOT`, run the following builds. Set `CACHE` to `$ROOT/target/kact-win64` for Aster and its `towork` subdirectory for ToWork.

```sh
pnpm --dir apps/web build
CARGO_BUILD_JOBS=2 cargo build --locked -p aster-desktop --features tauri/custom-protocol
XWIN_ARCH=x86_64 CARGO_BUILD_JOBS=3 CARGO_TARGET_DIR="$CACHE" \
RUSTFLAGS="-C force-unwind-tables=yes -C target-feature=+crt-static -C link-arg=/DEFAULTLIB:ucrt.lib" \
cargo xwin build --locked --release --target x86_64-pc-windows-msvc -p aster-desktop --features tauri/custom-protocol
```

The Windows builds emitted unused variant and linker debug information warnings. Both linked and launched. For each launch, `ASTER_WEB_DIR` pointed to the corresponding production dist. The macOS launcher staged the binary inside a temporary application bundle and ran `"$bundle/Contents/MacOS/$brand" --new-instance`. Windows used `Start-Process ".\$brand.exe" -ArgumentList '--new-instance' -PassThru` under a temporary interactive scheduled task. The test processes exited and the remote test directory was removed.

- All four hosts sent a quick chat through the native client and ACP, displayed the synthetic response and showed YOLO. On all four, selecting Normal for a new chat kept Normal on the next new chat. Reopening the original chat restored its YOLO selection and reply.
- The macOS runs used agent-desktop 1.4.1, PID-matched windows w-238386 and w-238440, snapshots, screenshots, clicks and typing. Initial pointer targeting failed on some actions. Refocusing, inspecting the new snapshots and using window-relative coordinates for ToWork resolved this. See [Aster Normal](desktop-normal.png), [Aster reopened](desktop-reopened.png), [ToWork Normal](work-normal.png) and [ToWork reopened](work-reopened.png).
- Windows WebView2 did not expose a debugging listener. Windows UI Automation and window captures verified the two real application windows, PIDs 31428 and 69100. Both activated the writer preset and opened its work panel. The panel close occupied x = 1428 through 1455. The caption controls started at 1470 and window close at 1562. Invoking panel close removed the panel and left the task page accessible. Invoking window close separately at the end exited both processes.
- Both Windows clients created a synthetic daily schedule and persisted `executionMode` as `yolo`. Editing to Normal, saving, reopening and resaving left `default` in both state files. Run counts were zero. Windows captures remain outside the evidence directory because external agent discovery displayed unrelated project names.

## Explicitly not claimed

No Linux or Windows ARM64 native run, external model availability, timed dispatch, actual host command under YOLO, installation, signing or publication was tested here.
