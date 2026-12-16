# Desktop workspace Office previews

macOS 27.2 arm64, rustc 1.99.1, Node 26.13.1 and pnpm 12.18.0. Run from apps/desktop. The renderer uses adapted HermesOffice sources pinned in apps/web/public/licenses/hermesoffice/NOTICE.

## Checks

- `cargo test --locked -p aster-proto` regenerated the bindings and passed 183 tests.
- `cargo test --locked -p aster-core --all-features --lib workspace::` passed 9 tests.
- `cargo fmt --all -- --check` and `cargo clippy --locked --workspace --all-targets --all-features -- -D warnings` passed.
- `pnpm --dir apps/web check:i18n` checked 1,148 keys in eight languages. `pnpm --dir apps/web test` passed 90 tests in 14 files.
- Built the renderer and server with `pnpm --dir apps/web build` and `cargo build --locked -p aster-cli --all-features --bin aster-client`.
- `node /tmp/hermes-check/visual.cjs "$PWD/target/release/bundle/macos/Aster.app/Contents/MacOS/aster-acp" browser` exercised five Chinese workspace previews in headless Chrome. The harness staged the freshly built server in a temporary home with a bundled ACP, ran `Aster serve --port 0` and used a loopback model fixture. Local screenshots are under target/preview-e2e/office. Inputs included formatted-layout.docx, evaluation-numeric-display.xlsx, simple-deck.pptx, an invalid ZIP and an XLSX one byte over 16 MiB.
- `cargo test --locked --workspace --all-features` passed 449 Rust tests, with 13 ignored and no failures. The focused runs overlap this count.
- `python3 -u /tmp/hermes-ax/run.py "$PWD/target/release/bundle/macos/Aster.app/Contents/MacOS/aster-acp"` drove the same five fixtures via agent-desktop accessibility references in a nonactivating WKWebView panel. It checked the AX content and active editor DOM for each click. The panel stayed unfocused. The system window captures repeated a stale frame, so they were excluded from visual evidence.
- `ASTER_SMOKE_TLS_PROXY=1 TMPDIR=/tmp CHROME_PATH="$HOME/Library/Caches/ms-playwright/chromium-1255/chrome-mac-arm64/Google Chrome for Testing.app/Contents/MacOS/Google Chrome for Testing" node apps/web/scripts/smoke.mjs` passed 13 headless file preview cases, including Word text and table, Excel C3 leading zeros and second sheet cached value, slide ordering and navigation in both directions, and a broken DOCX. The production browser scenario passed.
- The initial HTTPS reverse proxy phase timed out waiting for the fake remote approval dialog at smoke.mjs line 1216. An unchanged full rerun passed the file previews, production browser and HTTPS reverse proxy phases with exit code 0. The timeout cause was not isolated.
- Rebuilt the temporary nonactivating panel with `swiftc /tmp/hermes-ax/AXAster.swift -o /tmp/hermes-ax/AXAster` and repeated the agent-desktop run. The occluded WKWebView had paused the drawer-in animation. After the content assertions, the capture harness finished that CSS animation and exported the viewport via WKWebView.createPDF. Reviewed five distinct local exports in target/preview-e2e/office/snap-*.pdf. Word showed the formatted heading, table and Chinese content. Excel showed three empty columns before D1 and 12000 in D2. PowerPoint showed AsterDeckOpen and Chinese pagination. Both error states showed Chinese text and a retry button.

## Planned agent-desktop run

The follow-up [test plan](PLAN.md) covers 17 scenarios. Rebuilt the current checkout with `pnpm --dir apps/web build` and `cargo build --locked -p aster-cli --all-features --bin aster-client` inside apps/desktop before launch. From the checkout root, ran `python3 -Bu docs/evidence/desktop/2026-12-16-hermes-office/ax/run.py` and the same command with `--tabs`, setting AGENT_DESKTOP to the local CLI path. The runner builds a Swift nonactivating test panel, starts the freshly staged server, then opens /new without a language parameter. WebKit reported zh-CN.

- Cases 01–13 passed in office-ax-qrd53rhn. The initial action for 14 on a scrolled-out tab did not complete. The runner now requests semantic scrolling first.
- Cases 14–17 passed with two tabs in office-ax-pkuhco4u after repeating 01–03. Intervening runs hit an incomplete accessibility tree, a window-only snapshot and an accessibility IPC timeout. These were excluded. The runner now waits for a complete tree containing the web area and retries transient read timeouts.
- Reviewed all 17 agent-desktop window images. The local gallery at apps/desktop/target/preview-e2e/office/ax/index.html contains those 17 images, 17 independent viewport PDF exports and 17 semantic AXPress records. No pointer events, key presses or application activation requests were sent. The panel ignored mouse events and could not become key or main. No panel activation was observed. The two runs sampled 3,863 and 941 times. Both observed changes in pointer coordinates and frontmost application relative to startup. Sampling cannot attribute those changes or prove that the desktop was idle.
- The formatted report and numeric sheet came from repository files. The multi-sheet workbook and reverse-order two-slide presentation used minimal generated parts. The refresh and retry cases replaced temporary files only.

- A continuous rerun stopped on an AXParent timeout during case 04. The focused `--overflow` run in office-ax-1zkv0i12 passed all eight steps including case 14 with six open tabs. agent-desktop reported a verified semantic scroll-to followed by AXPress on the first tab. The monitor observed no activation and recorded 1,975 samples, 1,969 differing pointer positions and 797 differing foreground PIDs relative to startup. The gallery directory includes overflow.png. Overall 17 of 17 planned cases passed across groups. No uninterrupted 17-case run is claimed.

## Explicitly not claimed

No edits, legacy DOC/XLS/PPT support, exact Office layout, formula recalculation, chart or animation fidelity. The renderer previews available values and supported document elements. No Windows or Linux native run, signed application launch, installation, release or exhaustive file coverage. The initial Chinese and English checks selected locales explicitly. The follow-up tested the macOS Chinese default. Other languages received dictionary checks only. The follow-up runner is in ax/. Local screenshots and earlier temporary scripts are outside version control. The headless browser cases are in apps/web/scripts/smoke.mjs.
