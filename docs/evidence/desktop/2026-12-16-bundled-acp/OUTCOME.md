# Aster Desktop v0.7.1 with bundled ACP

macOS 27.2 arm64. Parent Rust 1.97.1, Desktop Rust 1.99.1. Parent ACP sources came from a clean git archive of be6ee811e with Studio 734ad6260 and Desktop 4f0ee4d. The parent checkout changed independently during the build. The archive used the tracked CLI pair input list from that base via ASTER_CLI_PAIR_SOURCES.

## Checks before publication

- Parent and Desktop both passed `cargo fmt --all -- --check`. Desktop passed `cargo test --locked -p aster-core --all-features bundled_tests` (1), `cargo test --locked --workspace --all-features` (446 passed, 13 ignored) and `cargo clippy --locked --workspace --all-targets --all-features -- -D warnings`.
- Desktop web passed `pnpm --dir apps/web build`, `pnpm --dir apps/web test` (87) and `pnpm --dir apps/web check:i18n` (1,140 keys, 8 locales). Native options matched Codex 0.177.4 and Claude 2.1.347.
- From specs/tla run `java -Xmx1024m -XX:+UseParallelGC -cp "$JAR" tlc2.TLC -workers 3 -metadir "$(mktemp -d)" -config "$m.cfg" "$m.tla"` with TLC 1.7.4. All six finished with zero states queued and no errors. Distinct states were DesktopAcp 256, AcpLoadPublication 63, AcpToolReplay 1,245, AcpStdioToolSettlement 116, DesktopSchedule 26,282 and DesktopWorkspace 17,877. The last two were supplemental local models.
- `scripts/build-desktop-macos.sh` built the release app and ACP 9.4.10 with default features. The signed companion matched the source build ID `aster-cli-pair-v1:b9dcce93a794353c098479beefaa4adfed00c4b1:aarch64-apple-darwin`.
- Desktop `cargo build --locked -p aster-cli --all-features --bin aster-client` built the embedded web server. In an isolated temporary app layout with this server named Aster and the signed release companion, `Aster agents` selected the bundled executable with an empty HOME and PATH limited to /usr/bin:/bin and again with a shadow executable first on PATH.
- `Aster serve --port 0` used two local test providers. Headless browser and nonactivating WKWebView runs each completed two chat turns and displayed both providers. The browser checked the requested model, prompt and connector page. Local runners were `node /tmp/071ax/scenario.cjs "$ACP" browser` and `python3 /tmp/071ax/run.py "$ACP"` from Desktop. The latter used DOM input and agent-desktop AX presses, snapshots and window screenshots, checking the panel stayed unfocused.
- Apple accepted the application (cacf734c-0583-4d7b-a818-255e39ff7a24) and DMG (7542d42a-6b3b-4866-9f91-d84c6c35e09b). Stapling, codesign, spctl, hdiutil verify, mounted app comparisons and archive membership passed. Tauri parsed the arm64 manifest. The update signature verified and a changed archive was rejected. Final DMG SHA-256 was `c9d535a902ceccce59f2a3e561b59b56c3863c6737076d4698282be32c830f21`.

## Explicitly not claimed

No foreground Tauri launch, in-place upgrade, live external inference, other operating systems or Intel Mac run. Model checking covers the stated finite abstractions. The UI runners were local test fixtures. No full parent workspace CI or exhaustive UI coverage claim.

## Public distribution

All five GitHub draft digests matched. After publication, anonymous downloads from v0.7.1 matched the original files byte for byte. The public DMG passed `shasum -a 256 -c` and `xcrun stapler validate`. After updating desktop-updates, the downloaded desktop-latest.json matched the local manifest and Tauri parsed its version, URL and signature. The downloaded archive passed signature verification. The Latest CLI compatibility manifest matched aster-cli-stable.

The homepage explains the model setup requirement. `npm --prefix apps/web test` passed 23 Python and 110 Node tests before refreshing the snapshot. `node apps/web/scripts/build_releases.mjs --refresh` selected Desktop 0.7.1 and CLI 0.5.10. The resulting Astro build and site check passed with 222 pages and seven download links.
