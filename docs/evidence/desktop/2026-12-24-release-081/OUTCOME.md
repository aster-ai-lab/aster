# Desktop 0.8.1 release

On 24 December 2026, local kact 0.6.0 ran on Apple Silicon macOS 27.2.
Times use UTC+8. Timing begins at the corrected desktop request and includes preflight,
retries, validation, signing, notarization, upload and release verification.
The jobs overlapped.

| Milestone | Time | Elapsed |
| --- | --- | --- |
| Desktop release started | 00:47:20 | 0:00:00 |
| Twelve installers and update signatures checked locally | 02:50:21 | 2:03:01 |
| Both GitHub drafts verified | 03:05:51 | 2:18:31 |
| ToWork published | 03:06:07 | 2:18:47 |
| Aster published | 03:06:20 | 2:19:00 |
| Release downloads and updater verified | 03:09:55 | 2:22:35 |
| Website verification complete | 03:16:44 | 2:29:24 |

## Source and validation

- Parent release commit `512bb3dd40b431b4d9298b5f365290a86b1449fa`. Client gitlinks are `82ad0fb8db2cbf4e95d141fbef1c525e1957eb7c` and `2ae8ce140ea0155dbbc80e494de16bd2aa2cf77b`. Remote main checked in each repository. The ACP build ID contains `5e41aadc257ac4e53441da1a3966344ec978d63f` and the corresponding target triple.
- `just desktop-shared-check` verified 69 shared sources and two product identities. `python3 -B tests/desktop_shared.py` passed four tests. Both clients passed `node scripts/check-native-options.mjs --no-claude-models` after restoring Claude CLI to PATH. Each passed `pnpm --dir apps/web typecheck`, `pnpm --dir apps/web test` (237 tests) and `pnpm --dir apps/web check:i18n` (1,494 keys across eight locales).
- `cargo fmt --all -- --check` passed in the three workspaces. `cargo test --locked --workspace` in Aster Desktop passed 539 tests. ToWork passed 549 with `--no-fail-fast`, both with 15 ignored. Prior Git and WebSocket timeouts cleared on rerun. The package-only WebSocket invocation lacked ACP, so the desktop workspace feature set was used. Both passed `cargo clippy --locked --workspace --all-targets -- -D warnings`. ToWork needed a rerun after renderer assets were in place.
- `cargo test --locked -p aster-core --lib provider_failure` passed six tests. `cargo clippy --locked -p aster-core -p aster-acp --all-targets --no-deps` completed with existing warnings, including argument counts in stream_turn and drain_turn. Neither signature changed.
- In packages/office, `bun run test` passed 143 tests with 841 assertions. Earlier runs under concurrent compilation had timeouts and UI assertions. The isolated suites passed, followed by the unmodified full suite with the original five-second limit.

## Packaging

Run `kact workflow_dispatch -W .kact/desktop-<workflow>.yml -j <job> -P self-hosted=-self-hosted --action-offline-mode --env PATH="$PATH" --env CARGO_BUILD_JOBS=3`.

- release used renderers, darwin-arm64 and darwin-x64. The initial Intel TypeScript check could not resolve Office declarations. Rerunning the workflow regenerated the declarations and passed.
- windows used windows with `--matrix arch:ARCH --env DESKTOP_WEB_BUILT=1`. linux used linux-acp, linux-engines, linux-hosts, linux-work and linux-debs with `--env DESKTOP_ARCH=ARCH`. Both ran arm64 and x64. Existing Debian sysroots were reused.
- Verified packaged executables, architecture, ACP, AsterDive, brand isolation and 20 Office resources per target. macOS apps and DMGs used the local Developer ID identity, timestamped signatures, hardened runtime for executables, `xcrun notarytool submit --wait`, `xcrun stapler validate`, `codesign --verify --strict`, `spctl --assess`, read-only DMG mounts and update archive readback. Tauri 2.12.6 signed twelve update payloads, each verified against the product updater public key.

| Product and architecture | App submission | DMG submission |
| --- | --- | --- |
| Aster-0.8.1-macos-arm64 | 4458aea7-6b89-4c33-907e-de7ddafac271 | 6b7c1ceb-1f0c-4f5b-b757-7f5732669b36 |
| Aster-0.8.1-macos-x64 | f19eaa45-2544-41af-b459-5d288f6708a9 | c3cbf8ff-6ce0-4de1-a7e6-0a6c25bae976 |
| ToWork-0.8.1-macos-arm64 | 01b286d6-315c-4b39-b7dd-d6454d768ba6 | 60cf9c97-4037-40f7-ad1a-77b5af4e6746 |
| ToWork-0.8.1-macos-x64 | e46c1832-071b-445b-b3bd-1e38b6667505 | 24e136f3-2401-4e04-94f6-b7964a83e13c |

## Installers

| File | SHA-256 |
| --- | --- |
| Aster-0.8.1-macos-arm64.dmg | `095f66f7ace284cecc0920f19e0e6f3ab387cf16882da95e4a2a5dd097896cc7` |
| ToWork-0.8.1-macos-arm64.dmg | `86eb70c7257a6e5ab1b5291ad50fd89e8f3e0d9fadfcd35f6097ad67bbc1a919` |
| Aster-0.8.1-macos-x64.dmg | `c7011d7bdce23ede8a8631b2822dd6a31be25c4c088d47f2e39a11779c45e812` |
| ToWork-0.8.1-macos-x64.dmg | `bfb12ec91c485d637b26c2ecf9e31dab61aef6642a73f8c7134a1a094eedbf83` |
| Aster-0.8.1-linux-arm64.deb | `063464239f002881e369949892912c0ab2e7c7a8f8b17cce981dae42f7706a07` |
| ToWork-0.8.1-linux-arm64.deb | `17a0d5f19fd636ad47eb92304db052a5405a6c967164c20021dc41fcb68887d4` |
| Aster-0.8.1-linux-x64.deb | `5491f7d7047bc15fc46df34cb4cb1589ee4eaa9734b319f34088c6be23729afb` |
| ToWork-0.8.1-linux-x64.deb | `93682ad4a1445b848caa82598043fb08f22890037e3cbc3d71705e5d0cfbafe7` |
| Aster-0.8.1-windows-arm64-setup.exe | `48e5144233f34e275d4b97689a09c4c6d74adb0899b812c11bd10f5ee1e322ea` |
| ToWork-0.8.1-windows-arm64-setup.exe | `d5314fa01948d4ba72269937fe4a22e41c2088f6e127e94fece888cf1ed0c5f4` |
| Aster-0.8.1-windows-x64-setup.exe | `3d98106d60dd7c26d5dc3c2a0b72725a28544fe47f4b32491cc92d6bc5f455f1` |
| ToWork-0.8.1-windows-x64-setup.exe | `56efb63f851ffe7817698ccb160a066d0ceca02483a79663ef701d4ef79ef053` |

## Distribution and website

- The two v0.8.1 drafts each had 21 assets. GitHub sizes and SHA-256 digests matched the local files before and after publication. Both tags resolved to the intended release commits and both releases were marked Latest. Each manifest covered six targets. The public release retained the CLI compatibility file and the private client retained manual updates.
- All 21 [Aster release](https://github.com/aster-ai-lab/aster/releases/tag/v0.8.1) downloads were fetched over HTTPS and hashed. The desktop-updates manifest was replaced only after that comparison. The downloaded manifest matched the signed payload metadata and the CLI stable manifest remained identical. The private release was verified by authenticated asset metadata.
- `node apps/web/scripts/build_releases.mjs --refresh` changed six desktop downloads and retained CLI 0.6.3. `npm --prefix apps/web test` passed 23 Python and 115 Node tests. The tag deployment was rejected by Pages environment protection. The [main deployment](https://github.com/aster-ai-lab/aster/actions/runs/51415639667) passed. The live home page contained all six expected desktop URLs and no private brand references.
- `python3 tests/line_endings.py` passed six tests. The tag cross-platform text run passed. The parent push run had a cancelled macOS job, the qualification workflow was cancelled and the Rust workflow was still running when checked. Full remote CI success is not claimed.

## Explicitly not claimed

This release run did not exercise interactive installation, automatic updates on an installed client, or native GUI behavior on every target. Cross-compilation and payload checks do not establish those behaviors. No Windows Authenticode signing is claimed.
