# Linux system title bar

## Result

Linux now keeps the native window frame by default. `ASTER_SYSTEM_TITLE_BAR=0` or `false` explicitly selects renderer-owned frameless chrome; `1` or `true` still forces the native frame. Both desktop-capability producers report `native` for the default Linux configuration, so the renderer does not draw a competing set of controls. macOS and Windows window creation was not changed.

The Kylin Flatpak built from this checkout was installed as commit `b5a06ed8a745715698de4f4a095835662ad931b855a39d5264f4a095835662ad931b855a39d5264f043055df8dbde`. The previous main process was replaced with this installed build, and the reopened product window passed the X11 window-control checks below.

## Reproduction and implementation

The original Aster window was visible and not maximized, but had no visible title bar or window controls. X11 reported `_MOTIF_WM_HINTS` with decorations disabled and no `_NET_FRAME_EXTENTS`. The Linux main-window page-load callback explicitly called `set_decorations(false)` unless the opt-in environment override was present.

Changed files:

- `apps/studio/src-tauri/src/host_family.rs`: Linux defaults to the native frame; the platform capability test now accepts overlay chrome only on macOS.
- `apps/studio/src-tauri/src/boot_contract.rs`: the boot capability test applies the same platform contract.
- `apps/studio/src-tauri/src/lib.rs`: the Linux window comment describes the native-frame behavior.
- `apps/studio/src/renderer/components/layout/windowFrame.ts`: the renderer documentation distinguishes native and overlay hosts without describing Linux as always undecorated.

## Verification

Environment: Kylin Linux x86_64, Rust 1.97.1, `aster-kylin-build:24.04` and `aster-kylin-package:24.04`. Containers used the checkout as the build input. The linked worktree's Git metadata was mounted read-only for the ACP source identity check.

- `cargo fmt --all -- --check`: passed in the build container.
- `pnpm test:renderer src/renderer/components/layout/__tests__/windowFrame.test.ts`: **1 file, 5 tests passed**.
- Focused `oxlint --deny-warnings` and ESLint on `windowFrame.ts`: **0 warnings, 0 errors**. Focused Oxfmt check passed.
- `env -u ASTER_SYSTEM_TITLE_BAR cargo test --locked -p aster-studio --lib capabilities_match_the_compiled_family -- --nocapture`: **2 passed, 0 failed, 1604 filtered out**.
- `cargo clippy --locked -p aster-studio --all-targets --no-deps`: exit 0 with existing repository warnings. The host Rust 1.97.1 Clippy binaries were mounted read-only because the image lacked that component.
- `bash scripts/kylin-flatpak/build-host.sh`: Studio, ACP and Office release builds passed. Studio SHA-256 is `1f7d8242697c9f38e8c7db4456d8155e8db6656cb29597b739a65b4e0cae1577`; the build receipt names Studio revision `db3ab59f662375e0feccf800d5c5fadfa282dfd1` and version 0.2.5.
- `bash scripts/kylin-flatpak/package-bundle.sh`: passed with the packaging container's required privileges; the script's own Flatpak seccomp and runtime gates remained enabled. Chinese input, mixed English input, Escape cancellation, access-denied and protocol cases passed on host and Flatpak displays.
- Bundle: `apps/studio/dist/kylin/dev.aster.studio.aster.flatpak`; SHA-256 sidecar verification passed. Installed Flatpak commit matches the package commit above.
- `env -u ASTER_SYSTEM_TITLE_BAR flatpak run --env=ASTER_STUDIO_DESKTOP_SMOKE=1 dev.aster.studio.aster`: the installed binary reported `"platform":"linux"` and `"chrome":"native"` twice.
- `env -u ASTER_SYSTEM_TITLE_BAR flatpak run dev.aster.studio.aster`: launched the installed build in the normal Kylin desktop session after the old sandbox exited. A root-window screenshot of window `0x00e0000c` showed the native Aster title bar and minimize, maximize and close buttons.
- `xprop` reported `_NET_FRAME_EXTENTS(CARDINAL) = 0, 0, 38, 0`, no `_MOTIF_WM_HINTS`, and allowed move, resize, minimize, maximize and close actions.
- `wmctrl -i -r 0x00e0000c -e 0,420,180,1200,800`: moved and resized the client from 1440x920 at +96+86 to 1200x800 at +420+218; the 38-pixel top frame places the frame origin at +420+180.
- `wmctrl -i -r 0x00e0000c -b add,maximized_vert,maximized_horz`: set both maximized states and produced a 1920x996 client at +0+38. Removing both states restored the 1200x800 client at +420+218.
- `xdotool windowminimize 0x00e0000c`: set `_NET_WM_STATE_HIDDEN` and `WM_STATE` to `Iconic`. `wmctrl -i -a 0x00e0000c` restored `Normal`, focused state and the previous geometry.
- `wmctrl -i -c 0x00e0000c`: unmapped and removed the window from the window list. The Flatpak process remained alive under the application's existing close-to-tray behavior. Running the normal launch command again reopened the same fixed instance; the final visible 1200x800 window retained its native frame.

## Failed or blocked checks

- Full `pnpm lint` stopped at Oxlint with 295 errors and 241 warnings in existing documentation, artifact and source areas outside this change. Its automatic fixes to initially clean, unrelated files were reverted. No diagnostic named the changed window files.
- `cargo test --locked -p aster-studio-desktop-contract --lib` was blocked by the worktree's unrelated `folder_dialog.rs` changes: four unresolved `gtk` references. That file was not modified by this task.
- An initial unscoped Cargo filter also ran the custom `memory_host` integration main, which rejected the unknown filter after the two library tests had passed. The `--lib` rerun above is the recorded focused result.
- Direct Ubuntu-container WebKit attempts reached page load once but exited with signal 139. Isolated Flatpak attempts did not map a product window in the private desktop session. These environment failures are not counted as GUI passes.
- `wmctrl -i -r 0x00e0000c -b add,hidden` did not minimize the window under UKUI. The standard `xdotool windowminimize` request above succeeded and is the recorded minimization result.

## Explicitly not claimed

- Window operations were issued through X11 window-manager requests, not physical mouse movement or button clicks. Close means hiding the product window to the tray, not terminating the application process.
- No macOS or Windows runtime result, physical Wayland session result, full workspace CI result, or vulnerability-detection result is claimed.
