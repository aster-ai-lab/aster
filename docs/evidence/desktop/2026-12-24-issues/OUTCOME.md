# Desktop issue review, 24 December 2026

Host: macOS arm64. Both web clients were rebuilt from this checkout.
The only client changes are timeline layout and a browser smoke assertion.

## #415 Jump to latest

The old button extended 36 CSS pixels into the scroller at 1280 × 720.
The new button has a dedicated row only while visible. The top of the
button cleared the bottom of the scroller by 4 CSS pixels in all four cases
(two clients, 1280 × 720 and 800 × 720). Clicking it hid the button and
left the remaining scroll distance at most 1 CSS pixel in each case.

Commands from each client root:

- `pnpm --dir apps/web build` (includes TypeScript checking) passed.
- `pnpm --dir apps/web test --maxWorkers=2` passed 240/240 tests in 42 files.
- `node --check apps/web/scripts/smoke.mjs` passed.
- `cargo test --locked -p aster-core --all-features --test websocket --no-run`
  built the fixture. Launch the resulting executable with `--browser-fixture`.
  The focused headless Chromium run authenticated via the fixture URL fragment
  on the fake agent's new thread page, opened `/t/fake%3Ahistory?lang=en`,
  and scrolled the timeline up 500 pixels. It compared the button and scroll
  container rectangles, clicked the button and checked the remaining distance.
  The same non-overlap check is now in the client smoke suite.

From the parent, `just desktop-shared-check` verified 71 sources and both
identities. `python3 -B tests/desktop_shared.py` passed 4/4.

## Remaining reports

- #410: `python3 docs/evidence/desktop/2026-12-23-410-access/verify.py <binary>`
  passed with the ACP binary extracted from Aster-0.8.2-macos-arm64.app.tar.gz.
  The disposable account fixture survived allow, deny, restart and two
  conflicting launch argument orders unchanged.
- #411: `dpkg-deb -f Aster-0.8.2-linux-x64.deb Depends` in Debian bookworm
  showed libc6 >= 2.36 and WebKitGTK 4.1. In the desktop checkout,
  `cargo tree --offline --locked --target x86_64-unknown-linux-gnu -p aster-desktop -i glib-sys -e features`
  showed v2_70. The local e1a491c browser candidate passed
  `shasum -a 256 -c aster-client.sha256` (1/1).
- #413: `cargo test --locked -p aster-agent-codex --test fake_app_server`
  passed the native adapter fixture, including the exact mixed-language input.

## Explicitly not claimed

No native WebView run, full browser smoke run, new installer, operating
system isolation, Kylin target validation or live GPT-6.3 language test.
