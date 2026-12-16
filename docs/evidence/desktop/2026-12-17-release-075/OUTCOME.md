# Desktop 0.7.5 release verification

## Source and build

The release uses Desktop 763f035448105e35ed22bd03d37b4f9af8607146 and the parent commit recorded by v0.7.5. Compared 687 Desktop paths and 13,648 paired source inputs for the Windows export, with the symlink represented by its target string. After the session tracing fix, substituted the updated session_open.rs in both inputs and rechecked the whole paired digest on Windows. Both final packaged ACP binaries report 9.4.12 and source identifier 058eb19b9b1cc40adf70b1627f6f9e510c843180, with their respective target triples. The first Windows build had retained a cached ACP and was discarded.

macOS 27.2 arm64 and Windows 11 x64. From the parent ran `bash scripts/build-desktop-macos.sh` and on 4090 `powershell -NoProfile -NonInteractive -File wait.ps1`, which ran the final next.ps1 wrapper around `scripts/build-desktop-windows.ps1`. Tested NSIS with 7-Zip and extracted the app. Verified version 0.7.5, byte-identical ACP and the expected three-byte Tauri bundle marker difference from UNK to NSS in Aster.exe.

## Verification

- In apps/desktop ran `cargo fmt --all -- --check`, `cargo test --locked --workspace --all-features` (462 passed and 13 ignored, plus process fixtures), and `cargo clippy --locked --workspace --all-targets --all-features -- -D warnings`. Ran `pnpm --dir apps/web test` (124 passed), `pnpm --dir apps/web check:i18n` (1,218 keys in eight locales) and `pnpm --dir apps/web build` including type checking. Ran `npm exec --yes --package=@anthropic-ai/claude-code@2.1.347 -- node scripts/check-native-options.mjs`.
- Both platforms ran the production browser smoke with ASTER_SMOKE_TLS_PROXY=1 and a fresh renderer. All four groups passed, covering 13 file previews, project folder creation, conversation streaming and controls, and HTTPS proxy recovery. The Mac wrapper was `bash /tmp/issue381/smoke.sh`, Windows ran `run.ps1 smoke075`. On the final packaged ACP ran the loopback stream scenario with `node /tmp/aster-stream/verify.cjs "$PWD/target/release/bundle/macos/Aster.app/Contents/MacOS/aster-acp" normal mac075` and `run.ps1 stream075`. Both saw blur, settled text, a peak of 12 runs, and zero violations after switching to reduced motion. Final rendered text matched byte for byte.
- From the parent ran `cargo fmt --all -- --check` and `cargo clippy --locked -p aster-acp --all-targets --no-deps` (warnings remain). TLC 1.7.4 checked all 10 Desktop and 3 Acp modules using `bash /tmp/a075/tlc`. These are bounded models.
- The default stack overflowed in plan replay. An expanded suite reproduced missing ownership on catalog reads. Added an explicit session span to the deferred indexing task. The unchanged actual_phase_traces_keep_request_owners_and_redact_payloads test then passed both alone and in the suite.
- `RUST_MIN_STACK=16777216 cargo test --locked -p aster-acp --no-fail-fast -- --test-threads=3` ran 47 test targets including doc tests. The aggregate was 1,201 passed, 10 failed and 188 ignored. The five affected targets were rerun intact after pairing both debug executables with `cargo build --locked -p aster --bin aster -p aster-acp --bin aster-acp` and reducing concurrent work. Using the same stack and cargo test command, `--lib -- --test-threads=1` passed 598 (10 ignored), `--test shipped_tui_e2e --test tui_913_hermetic -- --test-threads=2` passed 76 (2 ignored), `--test tui_mouse_scroll_recovery_e2e -- --test-threads=1` passed 1, and `--test unattended_e2e -- --test-threads=1` passed 35. The initial failures included an index deadline, mismatched CLI/ACP debug build IDs, and unattended timing and observation assertions under concurrent compilation. Compared test names against the reruns to confirm all ten passed. No changes to timeouts, fixtures or assertions.

## Artifacts

Signed the bundled ACP and app with Developer ID, runtime protection and timestamp using the project entitlements for the app. Apple accepted app submission edf855d1-e380-4444-afd0-c246f84fd926. Stapled the ticket and checked the signed and extracted update app using codesign, stapler and Gatekeeper. Built a read-only UDZO image with an Applications symlink.

Apple accepted DMG submission 501547c1-1e4c-47cb-9830-3c01801bf79e. Verified the submitted digest against the notary log. After stapling, checked `xcrun stapler validate`, `codesign --verify --strict`, `hdiutil verify`, `spctl --assess --type open --context context:primary-signature` and read-only mount. The mounted main binary and ACP matched the signed app, and both app and DMG passed Gatekeeper.

| File | SHA-256 |
| --- | --- |
| Aster-0.7.5-macos-arm64.dmg | bfbf829e5d1916e7cfea26b9c4cfaecf5bbee92aec1e2f6cc9367d571523996c |
| Aster-0.7.5-windows-x64-setup.exe | 42a6769f149244d83b79d26b664aa1e9b0db76490e52416fd3e8a0b7fba432a0 |

The local packaging and validation wrappers were `bash /tmp/075seal`, `bash /tmp/075validate` and `bash /tmp/075artifact-check`. The first concurrent upload lost its connection. Sequential uploads resumed the same draft. All eight draft digests matched and `bash /tmp/075public` compared the public downloads byte for byte. Verified the packaged updater public key against both signatures, including rejection of modified data. `bash /tmp/075channel` changed the rolling manifest after public verification. `bash /tmp/075checkchannel` rechecked v0.7.5 as Latest, CLI compatibility latest.json, both installer checksums, platform URLs and signatures using the Tauri updater parser and Minisign verification.

The site snapshot was refreshed with `node scripts/build_releases.mjs --refresh` in apps/web. `JS_DOM_MODULE=/tmp/aster-site-test-deps/node_modules/jsdom npm test` passed 23 Python and 111 Node tests. Checked 222 built pages and eight release links. Both Desktop installer filenames are present on the generated home page. The release-event workflow passed validation but could not deploy. The updated main snapshot triggers the branch deployment.

## Explicitly not claimed

No Windows Authenticode signature, in-place installation over user data, exhaustive native GUI automation, Intel Mac or Linux release. The aggregate ACP pass relies on the five full-target reruns above. No claim of a single clean parallel pass, paid model tests, or coverage of ignored cases.
