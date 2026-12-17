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

ToWork main c2d031f2d96f0a427ba03d45f5ebf0bc3933da3a retains 312b3c2a as its parent. The private source workflow requires manual dispatch. The public download repository initially contained only a README.

- Verified the Aster 0.7.6 macOS arm64 update archive against the release SHA-256 and checked the app signature. The paired ACP 9.4.15 build ID was `aster-cli-pair-v1:e974d262c1c3b77509df5b71fe298bf74e61a514:aarch64-apple-darwin`.
- `TOWORK_ACP="$PWD/target/publish/Aster.app/Contents/MacOS/aster-acp" sh scripts/build-macos.sh` produced the app. The same selection with `sh scripts/dev-macos.sh` bundled the companion in the development build. `open target/release/bundle/macos/ToWork.app` and an isolated `--new-instance` both created windows. The signed companion returned five JSON records for `--list-provider-settings`. A Chromium check using `target/debug/aster-client serve --port 0` and fresh client directories reproduced the catalog error with 9.4.10 and loaded the default model and provider list without that error with 9.4.15.
- Developer ID signing with timestamp and hardened runtime succeeded. Verified the microphone entitlement. `codesign --verify --deep --strict`, `hdiutil verify` and a read-only mount verified the preview DMG, Applications link, executable and ACP. The unstapled archive passed minisign verification with the embedded updater public key. A one-byte mutation failed verification.
- GitHub Actions run 50051601489 could not start any of five jobs due to account billing or spending limits. The release workflow passed local YAML parsing and shell syntax checking during preflight.

## ToWork 0.7.7 for macOS arm64

After approval to publish, signed the paired ACP and application locally with Aster Desktop’s Developer ID Application identity (team 5L9P7TS6DM). Used `codesign --timestamp --options runtime` and submitted the app ZIP, then the signed DMG, with `xcrun notarytool submit --keychain-profile aster-notary --wait`. Both returned Accepted.

| Artifact | Apple submission ID |
| --- | --- |
| ToWork.app | cbec5f71-412b-409b-9ff2-e4710c8086dc |
| ToWork-0.7.7-macos-arm64.dmg | 51337b8b-43e1-4daa-ac45-7ab5e1e7108d |

- Ran `xcrun stapler staple` and `xcrun stapler validate` on both artifacts. Gatekeeper accepted both via `spctl -a -vv` with `-t open --context context:primary-signature` for the DMG.
- Created the update archive from the stapled app. Verified the extracted app with `codesign --verify --deep --strict` and `xcrun stapler validate`. The embedded updater public key verified the final archive with minisign_verify and rejected a one-byte mutation.
- Ran `hdiutil verify`, checked the Applications symlink on a read-only mount and used `cmp` on both executables against the signed originals in each distribution.
- DMG SHA-256 from `shasum -a 256` was `202b9141d97c33fadfc6dcc66f963ffa8c081def8e4e736d08f87f6ee2ac67d8`.
- Update archive SHA-256 was `4c457e1e562beaed9c8d1483798e9aee1df48c253e643c0c3fc9e1ab54106695`.
- Private Actions [run 50058329835](https://github.com/kense-labs/towork/actions/runs/50058329835) was denied before execution for billing or spending limits. Ran the release workflow shell block locally on the same main commit with the same digest inputs. It downloaded the four private assets again, verified them, generated the manifest and published the private release.
- Published [macOS 0.7.7](https://github.com/kense-labs/towork-releases/releases/tag/v0.7.7) and verified anonymous downloads of all four assets with `curl -q -fsSL` and `cmp`. Published the rolling manifest last. Its signature verified the downloaded archive and rejected a one-byte mutation. The linked client function `aster_core::updater::check_github_latest()` returned current and latest 0.7.7 with no upgrade offered. The first standalone check used an incompatible cached Tokio library. Relinking with the matching build resolved the runtime error.

## Subsequent changes held from distribution

The shipped macOS assets above have not been replaced. The following checks concern a newer source tree. Its local test builds retain the 0.7.7 version string and must not be confused with the released binaries.

### Agent diagnostics

- The cropped report showed JSON-RPC -32603 during trusted ACL loading. Direct initialize calls with the signed ACP succeeded from the home directory, the repository, apps/work and / on macOS. A fresh isolated home initialized successfully too.
- With a synthetic missing/model default, a Chromium test using `target/debug/aster-client serve --port 0` reproduced the disabled menu row and clipped error. Rebuilt with `pnpm --dir apps/web build` and `cargo build --locked -p aster-cli --all-features --bin aster-client`. The failure now opens agent settings and the expandable detail includes the specific missing model. The failed agent is not selected.
- Built the macOS app again using the paired command above. Started `target/release/bundle/macos/ToWork.app/Contents/MacOS/ToWork --new-instance` with HOME and TOWORK_HOME pointing to isolated temporary directories. Via macOS Accessibility, opened the agent menu, pressed the startup error and expanded its disclosure. In this setup the log identified a default available only in an untrusted workspace layer. Removed only the synthetic ACL in the temporary directory and let the bundled ACP initialize its normal user template there. After refresh, the error disappeared, 9.4.15 was visible and Models showed the default, model count and Add provider. No trust rule or real user configuration was changed.
- `pnpm --dir apps/web typecheck`, `test` (149/149), `check:i18n` (8 locales), `cargo fmt --all -- --check`, the locked all-feature workspace tests (469 passed, 13 ignored) and Clippy with warnings denied passed on macOS. Repeated the HTTPS smoke with the WebSocket executable from the current all-feature build. Chromium passed the production and reverse proxy scenarios.

### Windows x64

- Stopped the initial local cross-build and tool installation at the user's direction. No cross-build output was used. Transferred a git archive to a fresh directory on SSH host 4090, then synchronized the changed UI and build script. Used native x86_64-pc-windows-msvc Rust 1.98.1, Node 26.8.1 and pnpm 10.33.2.
- Verified the Aster 0.7.6 Windows installer checksum and updater signature before extracting ACP. Matched build ID `aster-cli-pair-v1:e974d262c1c3b77509df5b71fe298bf74e61a514:x86_64-pc-windows-msvc`. Ran `pnpm.cmd --dir apps/web install --frozen-lockfile`, `pnpm.cmd --dir apps/web test` (149/149 before the menu change) and `./scripts/build-windows.ps1` with TOWORK_ACP. Used a separate Cargo output directory.
- Extracted the rebuilt NSIS installer with 7-Zip. Verified the uninstaller, ToWork 0.7.7 version and ACP bytes. The host matched the build after accounting for the documented Tauri bundle marker changing from UNK to NSS, with zero other differing bytes. Ran ACP initialize, `--build-id` and `--list-provider-settings`. Started the extracted `ToWork.exe --new-instance` with an isolated TOWORK_HOME in the interactive Windows session. A responsive window appeared and created its own index. Closed only the test instance.
- Before the file lock fix, the Windows candidate SHA-256 was `c356b0d4102c35ba065a11b7b0985c549c5d114e9fbc280b15dd022094346457`. Confirmed after transfer. Local Tauri signing and verification passed and a one-byte change failed verification. Authenticode status is NotSigned. No Windows code-signing certificate was available.
- Windows test runs exposed intermittent access denied on device revocation, a fake ACP timeout and two Tailscale fixture failures on remote.set. The standalone `cargo test --locked --workspace --all-features --test websocket` passed. Two noninteractive SSH Edge runs timed out waiting for the approval prompt. The interactive Windows desktop run with ASTER_SMOKE_TLS_PROXY=1 passed. No test timeout or assertion was relaxed.

### Windows file replacement

- A further Windows workspace run failed at prefs.set with the same OS error 5 previously observed at remote.revokeDevice. A new test holding a real Windows file handle without FILE_SHARE_DELETE reproduced that exact error at the final replacement. The original processes holding files in the workspace runs were not identified.
- The Windows state writer retries only access denied and sharing violations on the already synchronized temporary file. The delay budget totals 75 ms. The calling thread and the state lock can be held during those delays. Persistent failures return an error. No delete-before-rename or unlocked overwrite is used.
- `cargo test --locked -p aster-core --all-features --lib home_persistence_tests` passed 2/2 on 4090, covering both the short and persistent lock, preservation of the old file, temporary file cleanup and a non-ASCII filename with a space. Before the fix the same new test failed on Windows. Windows `cargo clippy --locked -p aster-core --all-targets --no-deps --all-features -- -D warnings` passed. On macOS the package Clippy run, workspace Clippy, rustfmt and workspace tests passed again (469 passed, 13 ignored).
- Rebuilt using the Windows script and reran the archive, ACP and isolated native window checks. The final test installer had SHA-256 `932bad4805bd0089cca05fba8185d1089dc8ba872d579a76bcb5d62b3583c150`. After transfer to the signing machine, verified the same hash, signed the installer for Tauri, verified the signature and confirmed a single changed byte was rejected. It remains local.
- MSVC encountered LNK1104 on test executables during rebuilds. A previous failed WebSocket fixture from this isolated test directory was still running and held its output path. Stopped that instance and rebuilt.

### Bounded verification

- Parsed release.yml and checked the shell with `bash -n`. Executed the actual candidate count and digest checks and manifest generator extracted from the workflow against synthetic files. `python3 /tmp/towork-gate.py` covered 128 subsets of seven required artifacts, seven single-file corruptions, seven wrong-name substitutions and one extra file. Only the intact set passed. Checked both platform keys, exact URLs and paired signatures. No release command was run for this test.
- The existing ToBot checks exercise 342 combinations. These finite checks do not prove end-to-end correctness of the whole application.

## Final verification and release hold

- Verified ToWork main at `aec4debcb645682a1e6c74f68ed48013af04497c`. The existing tag v0.7.7 remains at `c2d031f2d96f0a427ba03d45f5ebf0bc3933da3a`. The anonymous rolling manifest still contains only darwin-aarch64.
- On 4090 the final `cargo test --locked --workspace --all-features` completed with exit code 0, 470 passed and 13 ignored, including the previously failing suite in the same run. The separate WebSocket executable completed successfully. The updated interactive Edge `ASTER_SMOKE_TLS_PROXY=1 node apps/web/scripts/smoke.mjs` also passed both the production and HTTPS scenarios. The temporary scheduled jobs were removed after use. Earlier failures are retained above because the final pass alone does not demonstrate their permanent elimination.
- All five jobs in [CI run 50065724104](https://github.com/kense-labs/towork/actions/runs/50065724104) failed before starting due to the account payment or spending limit. No replacement installer or update manifest was published.

## Explicitly not claimed

The 39-item checklist remains partial. The finite checks cover specified subsets only. No whole-product formal specification or proof was established. The actual ACL failure on the reporting device remains unidentified without its full diagnostic. No claim of a completed live vendor chat matrix, private history or corpus validation, physical microphone or iPhone test, Linux AppImage verification, native Windows installation and removal, or real update installation. A pre-existing Windows install was preserved. The 13 ignored tests require live agents, private stores or locally installed speech models. The next distribution must use a new version and newly signed artifacts from the tested revision, including fresh macOS notarization.

## Standalone first launch, ToWork 9a20b6d1

Reproduced JSON-RPC -32603 with the shipped 9.4.15 companion and an invalid user ACL, a missing default model, an invalid workspace default and a stale ASTER_DEFAULT_MODEL. Fresh and empty homes and a valid custom configuration initialized. The cropped screenshot does not identify which particular input failed on that device.

The macOS and Windows bundled presets now use a packaged towork.acl for agent startup, provider queries and connector queries. This uses the companion's explicit configuration mode. No implicit Aster home or project ACL is merged into the packaged preset. Valid implicit Aster providers also require explicit selection if desired. ToWork's configured agent overrides and provider overlays remain available. No API key ships with the app.

- Ran `python3 /tmp/tw-first.py` before the change and with the proposed base selected. All seven cases initialized with the isolated base or an explicitly selected custom file. Tested a loopback provider using `python3 /tmp/tw-chat.py` with a syntactically broken home ACL and checked initialize, session/new, session/prompt, streamed content and end_turn.
- macOS arm64 `cargo fmt --all -- --check`, `cargo clippy --locked -p aster-core -p aster-desktop --all-targets --all-features --no-deps`, the workspace Clippy check with warnings denied and `cargo test --locked --workspace --all-features` passed. The harness reported 470 passed and 13 ignored. Both focused registry tests passed. Parsed release YAML, checked the shell blocks and repeated the 143 candidate file cases.
- Rebuilt with `TOWORK_ACP="$PWD/target/publish/Aster.app/Contents/MacOS/aster-acp" sh scripts/build-macos.sh`. Verified the packaged resource with cmp. Launched `target/release/bundle/macos/ToWork.app/Contents/MacOS/ToWork --new-instance` in isolated profiles via `bash /tmp/tw-native.sh` for broken, clean and obsolete defaults. The AX checks observed 9.4.15, no startup error, DeepSeek Flash, GLM and the default model control. No original ACL was created or rewritten. Early checks before the WebView was ready were inconclusive. Repeated them on the populated view.
- Signed a separate local preview with the same Developer ID as above and verified it with `codesign --verify --deep --strict`. Using `python3 /tmp/tw-window-test.py` with a synthetic broken ACL, an explicit loopback provider overlay and a fresh client directory, pressed the first welcome card and Send in the native window. Observed a streaming HTTP request at the local fixture and its TW_LOOP_OK response in WKWebView. No paid endpoint was used. Launched `open -n target/publish/acl-test/ToWork.app` under the normal user profile and confirmed ToWork and DeepSeek Flash in the composer.
- Rebuilt on SSH 4090 with `scripts/build-windows.ps1`. Verified the extracted ACL against the source, both executables, ACP build ID, initialization, provider query and uninstaller. Started the extracted app under an isolated profile with a broken home ACL and stale inherited settings. Verified the responsive native window, database, unchanged invalid ACL and absence of trusted configuration errors in the log. Windows `cargo test --locked --workspace --all-features` reported 471 passed and 13 ignored. Windows package Clippy for aster-core and aster-desktop passed with warnings denied. The local test installer SHA-256 is `e8507fd9fd6ccb3a5304eeacbf09b320d01a8c6963535e04b21a8bc9d241bb29`. Its updater signature verified and the mutation was rejected.

### Explicitly not claimed

No paid provider availability, native Windows chat, full formal proof, or replacement release. These builds are local previews. The new Mac preview is signed but has not been submitted for notarization. The Windows installer has a Tauri update signature and no Authenticode signature. The earlier release tag and manifest remain unchanged.

## 2026-12-17 · macOS arm64 DMG replacement

Replaced the v0.7.7 DMG and checksum in kense-labs/towork-releases and kense-labs/towork using ToWork commit 9a20b6d12407548e84ea719618f6f9e6528025f6. GitHub API comparisons verified all 7 public and 8 private asset names and all other digests remained unchanged. The new DMG SHA-256 is `123107387b298b797e87a65f5eff719b46afd0caac971ee428ecd5c3eea9877c`.

Apple accepted both notarizations, app `ce7e39ae-69be-4bef-a5dc-70a98eeb0f3c` and DMG `8af4902e-534f-451d-8a01-da5b80b23cfa`. On macOS 27.2 arm64, anonymous `curl -q -fLsS` downloads from the original public URLs passed `cmp`, `shasum -a 256 -c` and `hdiutil verify`. Both objects passed `codesign --verify --strict`, `xcrun stapler validate` and `spctl -a -vv` with the appropriate object types. Mounted host, ACP and towork.acl matched the signed build byte for byte.

One mounted `ToWork.app/Contents/MacOS/ToWork --new-instance` UI check passed with malformed user ACL, stale project model and missing inherited configuration. The agent menu showed ToWork 9.4.15, the composer showed DeepSeek Flash, and the malformed file remained unchanged.

### Explicitly not claimed

This same-version manual installation leaves the automatic update archive, signature and tag unchanged. The startup test does not establish successful provider inference or full product verification.

## 2026-12-17 · Model selection and removal

Reproduced the reported failure on the previous signed macOS companion. With the packaged ACL and no key, initialize advertised DeepSeek Flash, then session/new returned -32603. Adding a configured second provider still failed before session/set_model could run.

ToWork `80f91179` requests a configured catalogue from the paired companion. Settings still sees unconfigured connections. New sessions carry the selected provider/model ID at creation. In the absence of a configured model, the new chat opens model settings. Managed models and providers have separate removal controls.

- macOS 27.2 arm64, root pinned toolchain. `cargo fmt --all -- --check`, `cargo check --locked --workspace --all-targets` and `cargo clippy --locked -p aster-acp --all-targets --no-deps` completed. Existing warnings included dead code and future incompatibility warnings for block and proc-macro-error2. No Clippy diagnostic identified in the changed lines.
- `cargo test --locked -p aster-acp --bin aster-acp --test acp_conformance_stdio` passed 21 binary tests and 15 conformance tests. `cargo test --locked -p aster-acp --test local_model_responses_stdio` passed 2, including a rejected unavailable model and successful non-default selection in the same process.
- From apps/work, `cargo test --locked --workspace --all-features` passed 473 with 13 ignored. `cargo fmt --all -- --check` and `cargo clippy --locked -p aster-agent-acp -p aster-core --all-targets --all-features --no-deps` passed. `pnpm --dir apps/web test` passed 150 in 20 files. `pnpm --dir apps/web build` passed.
- Bounded verification exercised 8 credential masks × 3 configured defaults × 2 explicit pin states. The 48 cases check exact catalogue membership, default agreement, and rejection of unavailable pins. Six adapter cases cover empty/populated catalogues and absent/valid/stale choices. Model deletion covers standalone, connection, override and extension scopes with one or two remaining input models.
- Built `cargo build --locked --release -p aster-acp --bin aster-acp` from the root and `TOWORK_ACP="$PWD/../../target/release/aster-acp" sh scripts/build-macos.sh` from apps/work. Launched `target/release/bundle/macos/ToWork.app/Contents/MacOS/ToWork --new-instance` with isolated HOME and TOWORK_HOME. Accessibility checks opened model setup with no credentials, removed a disabled custom model and its provider through confirmation dialogs, verified persisted configuration, restarted and sent a prompt through the surviving connection. A second run selected inkstone over other with identical model names. A synthetic loopback gateway received the user prompt at the inkstone route, and the chat displayed the streamed reply. No requests reached the other route.
- On SSH host 4090, Windows x64 MSVC, native `cargo build --locked --release -p aster-acp --bin aster-acp` and `cargo build --locked --release -p aster-desktop --features tauri/custom-protocol` succeeded. `cargo test --release --locked -p aster-core --all-features --lib providers` passed 8. The initial companion lacked the new metadata handler and failed the selection test. After rebuilding it, the same-model-name collision test routed only to inkstone and returned the streamed reply. A Windows fixture cleanup failure on forced termination was resolved by closing stdin, draining stdout and waiting for exit. Launch from the noninteractive SSH desktop failed. Launching `ToWork.exe --new-instance` from the interactive console with the paired companion and packaged ACL produced a responsive window, initialized an isolated database and preserved the invalid user ACL.

### Explicitly not claimed

The matrix checks are bounded verification. No full product proof, live paid provider inference, validity of arbitrary credentials, recovery from malformed explicit ACL syntax, or Windows UI send and deletion interaction is claimed. The macOS build included concurrent local Aster work outside the scope of these commits. The Windows source snapshot used the parent baseline with the relevant ACP changes only. No new public package, tag or updater manifest is part of this verification.
