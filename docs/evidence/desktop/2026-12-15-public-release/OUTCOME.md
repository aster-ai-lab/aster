# Desktop v0.7.0 for Apple Silicon

The parent gitlink pins the Desktop checkout. The release uses the public
`desktop-updates/desktop-latest.json` feed. The Studio publisher was disabled
with `gh workflow disable release-aster-desktop.yml`.

## Checks

- In apps/desktop, `cargo fmt --all -- --check`,
  `cargo clippy --locked --workspace --all-targets --all-features -- -D warnings`
  and `cargo clippy --locked -p aster-core -p aster-desktop --all-targets --all-features --no-deps -- -D warnings` passed.
  `cargo test --locked --workspace --all-features` reported 445 passed, 13 ignored.
- `node scripts/check-native-options.mjs` with Codex 0.177.4 and Claude Code
  2.1.347 passed after removing the obsolete unused overflow field from the
  drift inventory. No adapter read this field.
- In apps/desktop/apps/desktop, `CI=true pnpm dlx @tauri-apps/cli@2.12.6 build --bundles app --ci -- --locked`.
  Developer ID signature, hardened runtime, audio entitlement, arm64 architecture,
  Assets.car, icon.icns and main executable checked. Apple notarytool accepted
  app 98764d78-6b13-426a-8ecd-375af18adfcb and DMG cabd4ada-1ef0-47ea-8a1e-f5bad6f07167.
  `xcrun stapler validate`, `codesign --verify --deep --strict`, `hdiutil verify`
  and `spctl --assess` passed. Read-only mount matched the signed executable.
  Final DMG SHA-256 is 25376274d45fce9f92e3fccf7b95afe8f985fa51ae65edb4483a2b956249bc4b.
- Extracted the update tarball and verified the same executable, signature and ticket.
  `pnpm dlx @tauri-apps/cli@2.12.6 signer sign --app-version 0.7.0` and
  minisign-verify with the embedded public key accepted the archive and rejected a
  one-byte change. All seven CLI stable asset hashes matched the versioned release.
- `python3 tests/release_governance.py` passed 20 tests.

## Explicitly not claimed

No native Windows, Intel Mac or Linux release, upgrade from Studio, or live
upgrade to a future Desktop version was tested.

## Website

- Used headless Chromium against a local `target/debug/aster-client serve --port 0`
  with an isolated temporary home, loopback example responses and sample project.
  Captured four actual product views. No user windows, credentials or existing
  conversations were used. This checks rendering with example data, not provider quality.
- `JS_DOM_MODULE=/tmp/aster-site-test-deps/node_modules/jsdom npm --prefix apps/web test`
  passed 22 Python and 109 Node tests. The 222 pages included seven distinct
  release links using a candidate v0.7.0 snapshot. Headless Chromium at widths
  1440 and 390 decoded all four images, switched all four tabs and verified the
  three DMG links, absence of Studio downloads and no horizontal overflow.
- The five GitHub draft digests matched local release files before publication.

## Public distribution and branding

Anonymous HTTPS downloads of the five v0.7.0 assets matched local bytes.
The public desktop-updates manifest signature verified against the public
tarball. The previous desktop-stable endpoint returned HTTP 404 after the
release was unpublished. GitHub Latest returned v0.7.0 and its CLI manifest
matched aster-cli-stable. Refreshing the site snapshot from live GitHub
metadata gave an identical file.

The first Pages install failed on missing optional esbuild packages after a
local npm 11.19 lockfile refresh. Regenerating with the workflow's npm 11.6.2
reproduced the original lockfile exactly. An isolated npm 11.6.2 ci installed
306 packages. The newer npm still expects two additional optional emnapi
entries. Use the website's documented npm version. With the Desktop SVG and
favicon copied byte for byte from Desktop, the site built 222 pages and
`node --test tests/home.test.cjs tests/releases.test.mjs` passed all 21 tests.

## Distinct homepage and workspace images

The hero and first scenario previously requested the same URL as the
retired Studio screenshot. GitHub Pages returned max-age=600. This permits
reuse of old bytes but does not establish the state of any visitor's cache.
Captured the quick chat home view from the same isolated Desktop build using
headless Chromium. The hero and workspace now have distinct content-derived
paths. No changes to the website theme or the TUI captures.

- In apps/web, `npm run build` built 222 pages, `python3 scripts/check_site.py`
  passed, and `node --test tests/home.test.cjs tests/releases.test.mjs`
  passed 21 tests with the isolated jsdom dependency.
- At 1440 and 390 pixels, headless Chromium decoded the hero and four scenario
  images, verified five distinct URLs and the hero link, and switched each tab.

## Desktop screenshots by color scheme

The old homepage forced light colors but always loaded dark Desktop images.
Used the same checkout's isolated `target/debug/aster-client serve --port 0`
and headless Chromium with `?lang=zh&theme=light` to capture five light
views at 1920×1200. Existing dark captures are used for the dark scheme.
The TUI images remain original terminal captures.

- `JS_DOM_MODULE=/tmp/aster-site-test-deps/node_modules/jsdom npm --prefix apps/web test`
  passed 23 Python tests and 110 Node tests. The homepage checker accepts
  individual allowlisted dark sources and rejected remote and multiple URLs.
- After removing duplicate event registration and adjusting tab borders,
  `npm --prefix apps/web run build` built 222 pages, `python3 apps/web/scripts/check_site.py`
  passed and `node --test apps/web/tests/home.test.cjs` passed 17 tests with jsdom.
- Headless Chromium switched between light and dark in each direction at
  1440 and 390 pixels. All 20 combinations of preview, theme and width had
  matching decoded image and zoom URLs without horizontal page overflow.

### Explicitly not claimed

No changes to terminal captures or documentation themes. Browser checks used
Chromium with scripting enabled. With JavaScript disabled the picture element
still selects by theme but the link destination defaults to the light image.
