# ToWork desktop and ToBot

The Aster checkout tracks the ToWork main branch at apps/work. The replacement tree derives from desktop 5a9089c6573b7d62bc508a6d4e0f20a8ebacc4e9. ToWork 312b3c2a9d53f9cec700a9cd99250ed44b770c65 supplied the application icons, welcome artwork and English and Chinese welcome copy. The client uses com.toyou.towork.client and ~/.towork/client. Agent executable names, RPC keys and stored avatar indices remain compatible.

## Checks

Local macOS 27.2 arm64, Rust 1.99.1, pnpm 12.18.0. Commands ran in apps/work.

- `pnpm --dir apps/web install --frozen-lockfile`, `pnpm --dir apps/web check:i18n` and `pnpm --dir apps/web build` passed. All eight locales have 1,311 keys.
- `pnpm --dir apps/web test` passed 149 tests in 20 files.
- `pnpm --dir apps/web dev:mock --port 5827` served Chromium checks. At 1280 and 390 pixels the first welcome card filled and focused the draft. All six avatar buttons selected their respective ToBot in the dark creation dialog. Refreshed 48 localized screenshots with mock data.
- `cargo build --locked -p aster-desktop --features tauri/custom-protocol` and `sh scripts/dev-macos.sh` built and launched ToWork.app. Inspected the 1280 × 820 native window with the ToBot sidebar, pixel wordmark, composer and four cards. Compared the macOS and Windows icons and welcome SVG byte for byte with ToWork.
- `cargo fmt --all -- --check` passed. Corrected the voice hotword case fixture and WebSocket snapshot root after the rename.
- The replacement diff reports whitespace in 60 ts-rs bindings and three other source files. All reported locations match pre-existing whitespace in the desktop checkout.
- `cargo test --locked --workspace --all-features` passed with 469 harness tests, 13 ignored and separate transport, fake-agent and WebSocket fixtures. The mixed-case executable fixture now checks ToWork. `cargo clippy --locked --workspace --all-targets --all-features -- -D warnings` passed.
- `pnpm --dir apps/web typecheck` passed. The 149 tests include two finite enumerations against the actual ToBot implementation. They cover 54 terminal-state combinations and 288 draft eligibility combinations across stages, thread identities, task IDs, targets and revisions.
- `npm exec --yes --package=@anthropic-ai/claude-code@2.1.347 -- node scripts/check-native-options.mjs` passed with Codex 0.178.0 and Claude Code 2.1.347. The direct command lacked Claude on PATH. `node scripts/check-acp-registry.mjs` reported one unmapped local aster preset. No external registry identity was inferred.
- `ASTER_SMOKE_TLS_PROXY=1 node apps/web/scripts/smoke.mjs` with CHROME_PATH pointing to Google Chrome for Testing passed using the default macOS temporary directory. Updated the old canvas check for the wordmark bounds, animation, reduced motion and editable starter. Fixed the sidebar classification for canonical /private/var/folders paths.

## Acceptance coverage

The 39 numbered items in apps/work/docs/ACCEPTANCE.md are the source checklist. Historical passes in that document were not counted as new runs.

- Items 1–20 have partial coverage through Rust fixtures, the browser smoke and the native preview. The browser run covered streaming, approvals, cancellation, draft recovery, ToBot editing, project picking, 13 file types, search, navigation and settings. Private native history samples were not imported.
- Items 21–30 and 38–39 have partial coverage through simulated media input and the HTTPS proxy smoke. It exercised pairing recovery, reconnect, mobile layout, history restoration, receipts, restart and revocation. Real vendor logins, native paid model chats, physical iPhone interaction and OS lifecycle checks remain unverified.
- Items 31–37 remain partial. Folder creation and selection worked in Chromium. Native device and distribution limits are below.

## Release candidate 0.7.7

ToWork main c2d031f2d96f0a427ba03d45f5ebf0bc3933da3a retains 312b3c2a as its parent. The private source workflow requires manual dispatch. The public download repository has no release.

- Verified the Aster 0.7.6 macOS arm64 update archive against the release SHA-256 and checked the app signature. The paired ACP 9.4.15 build ID was `aster-cli-pair-v1:e974d262c1c3b77509df5b71fe298bf74e61a514:aarch64-apple-darwin`.
- `TOWORK_ACP="$PWD/target/publish/Aster.app/Contents/MacOS/aster-acp" sh scripts/build-macos.sh` produced the app. The same selection with `sh scripts/dev-macos.sh` bundled the companion in the development build. `open target/release/bundle/macos/ToWork.app` and an isolated `--new-instance` both created windows. The signed companion returned five JSON records for `--list-provider-settings`. A Chromium check using `target/debug/aster-client serve --port 0` and fresh client directories reproduced the catalog error with 9.4.10 and loaded the default model and provider list without that error with 9.4.15.
- Developer ID signing with timestamp and hardened runtime succeeded. Verified the microphone entitlement. `codesign --verify --deep --strict`, `hdiutil verify` and a read-only mount verified the preview DMG, Applications link, executable and ACP. The unstapled archive passed minisign verification with the embedded updater public key. A one-byte mutation failed verification.
- GitHub Actions run 50051601489 could not start any of five jobs due to account billing or spending limits. The release workflow passed local YAML parsing and shell syntax checking only.

## Explicitly not claimed

No universal correctness proof, full feature coverage, physical microphone test, native post-fix Models screenshot, Windows or Linux native pass, real account or private corpus run, or production update installation. The final native interaction was blocked by the locked macOS session. The 13 ignored tests require live agents, private data or installed voice models.

Apple submission via `xcrun notarytool submit --keychain-profile aster-notary --wait` could not access the previously working profile. The preview is signed but not notarized or stapled. Regenerate both distribution files from the stapled app and notarize the DMG before release. No version tag, GitHub release or production update feed was published. Release requires the user's decision after review.
