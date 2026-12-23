# Desktop v0.8.0 release verification

Build host was macOS 27.2 on Apple Silicon. The two client commits are
`53941810a96a70a02d3adb936a5bc9433ec73282` (Aster) and
`a0b42e32b86bded63bb6345331066621b13b6280` (ToWork).
All six ACP targets have the same pair source fingerprint
`3ba5dc2f65c7b7779ba5a2021d56e5518e036e3d` with the matching target triple.

## Checks on the build host

- `just desktop-shared-check` verified 50 files and two product identities.
  `python3 -B tests/desktop_shared.py` passed 4 tests and
  `python3 tests/line_endings.py` passed 6. Both client workspaces passed
  `node scripts/check-native-options.mjs --no-claude-models`.
- Used `kact workflow_dispatch -W .kact/desktop-release.yml -j JOB -P self-hosted=-self-hosted --action-offline-mode --env PATH="$PATH" --env CARGO_BUILD_JOBS=2`
  with renderers, darwin-arm64 and darwin-x64. The Intel build initially
  failed on unsigned nested tools. Signing the staging copies before Tauri
  packaging fixed it. After Cargo rejected cloned third-party cache files,
  the Intel ToWork target dependencies were rebuilt in an isolated directory.
- Used the same local runner for `.kact/desktop-windows.yml` with
  `-j windows --matrix arch:ARCH` for x64 and arm64. Checked all four
  final NSIS payloads with 7zz and `scripts/check-desktop-windows-cross.py`.
  A script edit during the first x64 job caused a shell parsing error after
  packaging. A separate kact readback of the actual two installers passed.
  Verified PE architecture, product version, brand, both companions, ACP
  identity and configuration separation. x64 ACP also ran under Wine 10.
- Used `.kact/desktop-linux.yml` with `--env DESKTOP_ARCH=ARCH` for both
  architectures. See [Debian checks](../2026-12-23-linux-080/OUTCOME.md).
  On x64, the two overlapping writes in the Aster executable reconstruct
  the exact application identifier from tauri.conf.json.
- Compared 20 Office resource URLs and bytes on each Aster target.
  Verified ToWork's role, 20 resource URLs and their CRC/length ETags
  against its own renderer on each target.
- Signed both nested executables and each app using Developer ID Application,
  `codesign --timestamp --options runtime` and the app entitlements.
  Submitted each app ZIP and each signed DMG with `xcrun notarytool submit --wait`.
  All eight were accepted. Verified with `xcrun stapler validate`,
  `codesign --verify --strict`, `spctl --assess`, `hdiutil verify` and
  read-only mounts. Compared all three executables after mounting and again
  after extracting each single-root update archive.

| macOS product | App submission | DMG submission |
|---|---|---|
| Aster-0.8.0-macos-arm64 | fddc1044-1e2f-4a7b-bc54-cb7d0a9129b2 | 25b5742e-3721-4ffe-a14c-e364f3c51120 |
| Aster-0.8.0-macos-x64 | 7966fdaf-1e02-4680-b0d4-e76b085c5c55 | 07225cae-40dd-41c0-83e0-26afe92ea6e8 |
| ToWork-0.8.0-macos-arm64 | f1f2af00-ea06-4b7c-ad43-87532838eda7 | 8726a610-cce1-4c17-8dde-c290e8919498 |
| ToWork-0.8.0-macos-x64 | 4dacf0b4-3484-4b2c-b5ed-8581e32f8c2d | 118d833f-68be-4c5b-a0ef-74c989c57cdb |

## Installer checksums

Each product has two DMGs, two NSIS installers and two Debian packages.
Tauri CLI 2.12.6 signed four Mac update archives, four NSIS and four Debian
packages with `signer sign --app-version 0.8.0`. Verified all 12 detached
signatures with minisign-verify and the corresponding embedded updater key.

| Installer | SHA-256 |
|---|---|
| Aster-0.8.0-macos-arm64.dmg | `992ebabdfd3c53e4f494b2abe3f18a167d5bba30bb408651d72f4164985ef46b` |
| ToWork-0.8.0-macos-arm64.dmg | `80a57e23c9071deab7ae745616d68bdd3c3c6af9abba0a8ddc2b8c0218f5a688` |
| Aster-0.8.0-macos-x64.dmg | `3a3d3b0b5b9c98801f2da620e0bf9852851030c1bb8b07b7941292f7796d80dd` |
| ToWork-0.8.0-macos-x64.dmg | `3503754402d9e1abcb2e2f14e41d57b09bd2b41e7901c8b81617f0cdf1e50699` |
| Aster-0.8.0-linux-arm64.deb | `bea3b28b07d47f41c34ddaf2f7afb4bb7780f0acb2f3ce6f1e4353e8db67ef67` |
| ToWork-0.8.0-linux-arm64.deb | `9501f9c6df15fd5b414e47f821fb67e8eeeba6b7ffc147b95d6779a9c0695b39` |
| Aster-0.8.0-linux-x64.deb | `97665fd222893827bad3dad14a1282116ad4dacda3cbd99a2599f4f09894adca` |
| ToWork-0.8.0-linux-x64.deb | `995878ca2621d6c96878a904878410f35913ee908186814eb8263c3882212700` |
| Aster-0.8.0-windows-arm64-setup.exe | `c6009d1f31e48e01d1312cf34ec29cd121707a57ed6ad2a05047cc3b0d127ae9` |
| ToWork-0.8.0-windows-arm64-setup.exe | `83ad9033a9427d7d9f2977e021264b94503075aa25f07bb9da2ec17eb7cad3ab` |
| Aster-0.8.0-windows-x64-setup.exe | `cddefb5e0fccb29b15a874141625b06d238a9bb332a7fcb87c338fc16712b6c5` |
| ToWork-0.8.0-windows-x64-setup.exe | `8faefb61f16e01d9a342496f10d2469e39d7fa56d6e9d2c458c75adb840b9f16` |

## Published assets and website

Both versioned releases were created as drafts, then published as Latest
in their respective repositories. The public tag points to
`9e029c113af440ec36121347bf999ca5602bc20f`. The private tag points to the
ToWork commit above. For each repository,
`gh release view v0.8.0 --json assets,isDraft,tagName` confirmed 21 uploaded
files with matching byte counts and SHA-256 digests before and after publication.
All 21 public files also matched on anonymous HTTPS download using `curl -fsSL`.
The public rolling `desktop-updates/desktop-latest.json` was updated after
the downloads and matched all six signed payloads. The GitHub Latest
`latest.json` remained byte-identical to CLI stable 0.6.3.

`node apps/web/scripts/build_releases.mjs --refresh` resolved six public
desktop installers and six CLI downloads. `npm --prefix apps/web test`
passed 23 Python and 115 Node tests. The release event passed validation
but the Pages environment rejected deployment from a version tag. The
[main deployment](https://github.com/aster-ai-lab/aster/actions/runs/51321845790)
succeeded without changing environment protection. The downloaded Pages
artifact contained 279 files. No file name or payload contained the private
product or its repository owner. Each installer URL appeared three times on
the live homepage. Chrome through Playwright checked 90 actionable links
with trial clicks in three locations at five viewport sizes.

## Explicitly not claimed

No native Windows GUI install or uninstall, Windows Authenticode signature,
physical Intel Mac or Linux GUI run, in-place client upgrade, or production
provider coverage is established by this packaging run. The private client
retains manual updates. Repository-wide CI was still pending at verification.
