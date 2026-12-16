# Desktop v0.7.2 on Apple Silicon

macOS 27.2 arm64, Desktop f66d3a4035ffb8fa4f100f63e142557cd83d1903 (Rust 1.99.1), parent 96845431d23c25a116c48dc8f38c7b7849b0d08d (Rust 1.97.1).

## Checks from apps/desktop

- `cargo fmt --all -- --check`, `cargo clippy --locked --workspace --all-targets --all-features -- -D warnings` passed. `cargo test --locked --workspace --all-features` passed 449, failed 0, ignored 13.
- `pnpm --dir apps/web typecheck`, `pnpm --dir apps/web build`, `pnpm --dir apps/web test` (89 passed) and `pnpm --dir apps/web check:i18n` (1,143 keys, eight locales) passed.
- `npm exec --yes --package=@anthropic-ai/claude-code@2.1.347 -- node scripts/check-native-options.mjs` passed with Claude 2.1.347 and Codex 0.177.4.
- `cargo build --locked -p aster-cli --all-features --bin aster-client` followed by `ASTER_SMOKE_TLS_PROXY=1 TMPDIR=/tmp CHROME_PATH="$chrome" node apps/web/scripts/smoke.mjs` passed the production browser and HTTPS reverse proxy scenarios.
- From the parent, `scripts/build-desktop-macos.sh` built the current app and ACP. From Desktop, `node /tmp/real-final.cjs "$PWD/target/release/bundle/macos/Aster.app/Contents/MacOS/aster-acp" 072` exercised the fresh host with this bundled ACP, temporary HOME, loopback model and headless Chromium. Verified provider/model form cancellation, duplicates, additions, rename and persistence, two quick chats across restarts, slash commands and permission icon alignment (five vertical offsets of zero).
- `python3 -u /tmp/072ax/suite.py /Applications/Aster.app/Contents/MacOS/aster-acp` and `python3 -u /tmp/072ax/approve.py /tmp/072ax/approval.py` used isolated fixtures, the fresh host serving on port 0, a copy of installed ACP 9.4.10 and a nonactivating WKWebView panel. Used agent-desktop window snapshots, AX presses and screenshots plus scripted form input. No system pointer or focus changes for these tests. [86 final checkpoint expectations](checks.json) matched complete snapshots with screenshots. Covered model configuration, reasoning, permissions, chat, usage, settings, skills, connector import/removal, weekday schedule creation, pause/resume/run and workspace tabs, maximize/restore and collapse. Four synthetic approvals produced one allow-once and three reject-once decisions. Corrected exploratory selectors and checked final states. Hidden WebKit paused a menu animation, so checked mode selection through AX and layout separately in Chromium.

## Formal checks

From specs/tla, `java -Xmx1024m -XX:+UseParallelGC -cp "$JAR" tlc2.TLC -workers 3 -metadir "$(mktemp -d)" -config "$m.cfg" "$m.tla"` completed without errors or remaining states. Distinct states by model were DesktopAcp 256, AcpLoadPublication 63, AcpToolReplay 1,245, AcpStdioToolSettlement 116, DesktopSchedule 26,282 and DesktopWorkspace 17,877. The last two used local supplemental models.

## Distribution

Apple accepted the app (a24bfce8-fd1a-496f-8570-ceb726f4ae52) and DMG (e838f80e-4e71-4ae5-8fca-60a274047138). Verified tickets with `xcrun stapler validate`, signatures with `codesign --verify --strict`, Gatekeeper with `spctl --assess`, and mounted the image read-only after `hdiutil verify`. Compared app and ACP bytes against the build. Checked 12 archive entries, Tauri feed parsing and signature acceptance, including rejection of a modified copy.

DMG SHA-256 is `06fd08f8ca0ebd5a2bef33434088f6f1884b333fbc5f8b50a93deea936f9e72f`.

All five GitHub release assets matched local SHA-256 digests and public downloads matched byte for byte. Verified the public DMG ticket and archive signature before publishing the desktop-updates feed. The live feed matched local bytes, passed Tauri parsing and referenced the signed v0.7.2 arm64 archive. GitHub Latest resolved to v0.7.2 and the CLI latest.json matched aster-cli-stable.

## Installed update

Started the installed, release-matched 0.7.1 with `open -g /Applications/Aster.app`. In /tmp/072upgrade, used `python3 ui.py +设置 +关于 status`, `python3 ui.py +检查更新 status`, `python3 ui.py proofBefore`, `python3 ui.py +安装并重启 status` and `python3 ui.py progress` through agent-desktop. Observed 0.7.1 offering 0.7.2 and a progressing download. The application restarted with a different PID. Ran `python3 ui.py +设置 +关于 +检查更新 status` and `python3 ui.py proofAfter`. The running app showed 0.7.2, 已是最新版本。 and no install button. No manual app replacement. Launch and restart were allowed to take focus.

`plutil` confirmed 0.7.2. `codesign --verify --deep --strict`, `spctl -a -vv` and `xcrun stapler validate` passed on /Applications/Aster.app. Both executables matched the build via `cmp`. The bundled ACP reported 9.4.10 and build ID `aster-cli-pair-v1:d94a55fe244fab2d4c9a66ee9f06deb172aadf6e:aarch64-apple-darwin`.

## Website

`node apps/web/scripts/build_releases.mjs --refresh` resolved Desktop 0.7.2 and CLI 0.5.11. `JS_DOM_MODULE=/tmp/aster-site-test-deps/node_modules/jsdom npm --prefix apps/web test` passed the site check (seven downloads), 23 Python tests and 110 Node tests. The Pages environment refused deployment from tag v0.7.2. Use the main push workflow for deployment.

## Explicitly not claimed

No Intel, Linux or Windows runtime validation. The 86 scoped UI checkpoints do not establish exhaustive feature combinations or pixel-perfect rendering. Synthetic model responses and approval fixtures do not test external providers or real privileged actions. TLC checked finite models only. The 13 ignored Rust tests were not run. Helper scripts and window captures were temporary and are excluded from the repository.
