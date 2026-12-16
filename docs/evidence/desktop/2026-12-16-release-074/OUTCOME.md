# Aster Desktop 0.7.4

## Source and checks

Release tag v0.7.4 points at d7782b08d556ffe733f3169c799f44680fc2f96a
with Desktop 013d48a71838c7a8caa4077193d0687f268560c9. Compared 671 Desktop
paths to the Windows export and 13,647 paired build inputs to the parent
index, including the symlink target. Both ACP binaries reported 9.4.11
with source digest 08c1afef5d476ac3fa195c35c50b293ec92be96a.

On macOS 27.2 arm64 in apps/desktop, Rust 1.99.1, ran
`cargo fmt --all -- --check`, `cargo test --locked --workspace --all-features`
and `cargo clippy --locked --workspace --all-targets --all-features -- -D warnings`.
The first test run hit the 30-second WebSocket fixture timeout during concurrent
compilation. The unchanged full rerun passed, including the standalone WebSocket
fixture, with 451 harness tests passed and 13 ignored. Ran
`pnpm --dir apps/web` with typecheck, test, check:i18n and build.
92 tests passed, 1,158 keys across eight locales. The native options check
`npm exec --yes --package=@anthropic-ai/claude-code@2.1.347 -- node scripts/check-native-options.mjs`
passed for Claude 2.1.347 and Codex 0.178.0.

See [provider and compatibility checks](../2026-12-16-issues-376-378/OUTCOME.md)
and [Windows session reproduction and regression](../2026-12-16-windows-session-stdin/OUTCOME.md)
for the pre-release visual, browser, model-checking and Rust runs.

## Artifacts

Built with `bash scripts/build-desktop-macos.sh` and
`powershell.exe -NoProfile -NonInteractive -File build.ps1` on Windows 11
x64 build 22631. The Windows scratch wrapper extracted the source,
installed locked web dependencies, ran `scripts/build-desktop-windows.ps1`
and used `7z t` and `7z x` on NSIS. Both source exports supplied the
tracked input manifest via ASTER_CLI_PAIR_SOURCES and used Rust 1.97.1 for ACP.
The extracted Windows host was 0.7.4 and differed from the built host only
at the three-byte UNK to NSS marker. ACP matched byte for byte.
`python probe.py minimal git fullpath fullnative` against the final extracted
ACP passed 4/4 session creations, 1.016–2.000 s including initialization.

Signed the macOS companion and host with Developer ID and hardened runtime.
Apple notarytool accepted the application (7badcd6c-0079-4bce-8967-192ddbffd91e)
and signed DMG (946c8f04-e56e-475d-92c4-b20c30a1a8ed). Checked the submitted DMG
digest against the notary log before stapling. Stapler validation, codesign,
hdiutil verification, read-only mount, binary comparisons and Gatekeeper passed.
The update archive contained 12 members. Checked required binaries, modes,
metadata, icon, assets and signature resources before generating the feed.

- Final DMG SHA-256 `7d55716af99d8406b4d4757079995eb328d1cb91cc821f969e193307899e4668`
- NSIS SHA-256 `0f0fa7f6f8cb979a681b6d7d005fef4f3fbc3963333d96e48a6121e4088a60c9`

## Distribution

Compared GitHub asset digests and all eight public downloads to local files.
Confirmed repository Latest v0.7.4 and the compatibility latest.json matched
aster-cli-stable. Re-fetched desktop-updates/desktop-latest.json, compared
bytes, parsed both platform entries with Tauri RemoteRelease and verified both
update signatures using the embedded public key. Modified bytes were rejected.

In apps/web, `node scripts/build_releases.mjs --refresh` selected Desktop 0.7.4
and the existing CLI 0.5.12 release. `npm test` with JS_DOM_MODULE set to
the local jsdom package passed 23 Python and 111 Node tests. Verified 222
generated pages, eight download links and both Desktop URLs in dist/index.html.

## Explicitly not claimed

No Windows Authenticode signature, in-place upgrade on a user installation,
paid provider calls, Linux or Intel Mac build, or exhaustive GUI coverage.
The final Windows package check exercised the extracted ACP directly.
