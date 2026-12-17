# Desktop 0.7.6 release and website

Release source 4d9d2f746fb2fde920f7ecd6ac53cc559f4e8597 pins Desktop 5a9089c6573b7d62bc508a6d4e0f20a8ebacc4e9. The earlier pre-merge candidate was excluded. The original main checkouts were used throughout the release run. Exported committed files with `git archive HEAD` and both pinned submodule revisions to a plain build directory. Uncommitted ACP and Core changes were excluded. Supplied the tracked pair input list through ASTER_CLI_PAIR_SOURCES. All 13,651 input hashes and all 700 Desktop file hashes matched on macOS and Windows. Both builds target ACP 9.4.15, pair source e974d262c1c3b77509df5b71fe298bf74e61a514.

## Verification before publication

See [the main integration outcome](../2026-12-17-main-restore/OUTCOME.md) for exact Rust, renderer and TLC commands against the merged baseline ded3e81. Desktop on macOS arm64 passed 469 Rust tests with 13 ignored, 147 frontend tests, 1,298 localization keys in eight languages and five production browser smoke groups. All 15 Desktop and three ACP bounded models passed. Windows x64 ran `cargo test --locked -p aster-core -p aster-agent-acp --lib --all-features`, with 199 core and 18 ACP tests passed and three ignored. The Windows production build ran `node apps/web/scripts/smoke.mjs` with ASTER_SMOKE_TLS_PROXY=1 and Chrome. The Spirit editor, 13 previews, folder creation and selection (#381), production interactions and HTTPS recovery passed.

Local issue drivers used the rebuilt renderer and native aster-client service, isolated profiles and temporary directories. From apps/desktop, `node /tmp/main076/NAME.cjs "$PWD/../../target/debug/aster-acp"` ran the following checks.

- forms verified environment input validation and key retention, overlay registration, displayed and copied paths, and unchanged main ACL (#376, #378). A fully isolated HOME had no default macOS keychain. The vault2 rerun retained the default OS keychain, isolated ASTER_HOME and ACP home, saved a synthetic credential, restarted the service, verified authorization at a loopback endpoint, checked the fixture files for plaintext and removed the provider.
- legacy checked editable input after unsupported Codex calls, upgrade guidance, retry and restored history (#377). The initial launch lacked its local mock.cjs fixture. Restoring that fixture and rerunning passed.
- check, toast and only383 checked editor arguments, archived projects, error display, complete clipboard text and disconnection versus interrupted response retries (#382–385).
- approve on Mac and approvewin on Windows confirmed project-relative create and overwrite, separate approval waiting time and a rejected program. Decisions were allow-once, allow-once and deny (#386, #387, #390).

## Product captures

The production frontend was built with `pnpm --dir apps/web build` and the native service with `cargo build --locked -p aster-cli --all-features --bin aster-client` from apps/desktop. Local Playwright drivers `node /tmp/main076/demo.cjs` and `node /tmp/main076/tasks.cjs` launched `aster-client serve --port 0` with the current dist, an isolated profile and a local demonstration provider. Captured the unmodified running product at 1280 × 800 with a 1.5 device pixel ratio. The twelve 1920 × 1200 originals cover home, workspace, models, skills, Spirits and scheduled tasks in two themes. The final task form uses the weekly schedule and the sample project. No real customer data, external model inference or production provider credentials were needed.

## Final sidebar and packaging

The only change from bae5eeb71 to 4d9d2f746 was the Desktop pointer. Exported the three changed files from 8e2fbc6 followed by the label revision from 5a9089c and verified every Desktop source digest again on both platforms. The pre-change smoke probe failed because there was no forward button. The final header delegates to the same guarded navigation actions as keyboard shortcuts. Both platforms reran all five production browser groups successfully, including back, forward, new chat, search and Spirit editing. The final renderer passed `pnpm --dir apps/web check:i18n`, `pnpm --dir apps/web build` and `pnpm --dir apps/web test` (147 tests). The 12 captures used the final renderer and release ACP via `node /tmp/main076/labelshots.cjs`.

The local stress driver `node /tmp/verify076/slow.cjs <release-acp> <debug-aster-client> 500 5 MODE` used a synthetic profile, 500 overlays and an injected five-second ACP delay. Single observations from navigation to model and send readiness were 2,466 and 2,476 ms with a cached model, and 5,755 and 5,758 ms with an empty cache. These are browser fixture observations, not native latency guarantees.

Built with `bash scripts/build-desktop-macos.sh` and `scripts/build-desktop-windows.ps1` from the committed source export. Checked the Mac ACP byte for byte before signing. The Windows installer passed 7-Zip integrity and extraction checks. `python labelcheck.py` found exactly the three expected UNK to NSS marker changes, an identical ACP and the matching build ID. The main program version was 0.7.6, ACP was 9.4.15. Verified the transferred installer SHA-256 before Tauri signing. All three temporary Windows test tasks were removed.

The final macOS development build ran with `sh scripts/dev-macos.sh` after `pnpm --dir apps/web build` on main. The native accessibility check identified 搜索, 返回上一视图 and 前进到下一视图 at the same vertical position, and 新建会话 on the following row. The final label build passed all 147 web tests again. `bash /tmp/main076/proof/check` repeated all 18 bounded TLC runs on the final sources with zero errors.

## Release checks and website

The macOS arm64 host ran macOS 27.2 with Rust 1.97.1 and Desktop Rust 1.99.1. Windows x64 build 22631 used Rust 1.97.1 and Desktop Rust 1.98.1. The temporary release drivers and logs were local to this run. From the exported tree, `bash /tmp/main076/label-seal`, `bash /tmp/main076/label-validate` and `bash /tmp/main076/label-artifact-check` passed. Apple accepted the app (8b67f658-b513-485b-94a4-5447fbb4f9d3) and DMG (6221091d-95af-4cce-a9c5-a3ae0f3aa9a8). Stapling, Gatekeeper and read-only mount checks passed. Both Tauri signatures verified and both altered samples were rejected.

| Installer | SHA-256 |
| --- | --- |
| Aster-0.7.6-macos-arm64.dmg | 9060b5c938d7f9a0073961554cdcb257f4bd5219ccb52c6e664fd9fa80ca7182 |
| Aster-0.7.6-windows-x64-setup.exe | dedfc90b53c09aa5b370b5b57172f6fdf82d086ee2674ca8cbbbd955a9989d63 |

The initial site commit still contained earlier screenshots with 新建聊天. Its pending deployment was canceled. Replaced all twelve files with the final 新建会话 captures and compared each file byte for byte against the Playwright output. The final website images were captured with `node /tmp/main076/labelshots.cjs` after the sidebar label change. In apps/web, `JS_DOM_MODULE=/tmp/aster-site-test-deps/node_modules/jsdom npm test` passed 23 Python tests and 111 Node tests. The local preview driver `bash /tmp/main076/visual.sh` verified all six full-size image links, dimensions, theme selection and viewport width at 320, 390 and 1440 CSS pixels in both themes. The first preview server dropped connections under load. The successful run used a larger connection queue.

The release drivers `bash /tmp/main076/label-publish` and `bash /tmp/main076/label-public` checked the draft notes, target, exact membership, eight GitHub SHA-256 digests, tag and Latest. All eight public downloads matched the originals byte for byte. Installer checksums, signatures and DMG staple passed again. The drivers `bash /tmp/main076/label-channel` and `bash /tmp/main076/label-checkchannel` verified the previous channel digest, updated desktop-updates, compared the public manifest with the generated copy and checked the update targets. The compatibility latest.json matched aster-cli-stable.

The tag deployment was rejected by the Pages environment policy. The website uses the main push workflow. The release snapshot was regenerated with `node scripts/build_releases.mjs --refresh` in apps/web. The refreshed site passed `npm run check`, the six preview combinations and `node --test tests/home.test.cjs` with the same JS_DOM_MODULE setting. The download links select Desktop 0.7.6 and CLI 0.5.17.

From the temporary evidence directory, `python3 close.py` used `gh issue close --reason completed --comment` and `gh issue view --json state,stateReason,comments` to confirm one release-specific response and completed resolution on each of #376, #377, #378, #381, #382, #383, #384, #385, #386, #387 and #390.

## Explicitly not claimed

The TLC results cover the specified bounded models. They do not prove all runtime behavior. The production browser tests exercise the shipped renderer and local service, with synthetic projects and providers. They do not measure arbitrary live-provider cold starts, guarantee a latency target, exercise paid inference, or verify an in-place upgrade of a user's installation. The Windows installer has a Tauri update signature and SHA-256 digest but no Authenticode signature. No Linux Desktop distribution was tested or released.
