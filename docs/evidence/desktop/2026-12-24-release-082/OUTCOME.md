# Desktop 0.8.2 release

Local kact 0.6.0 ran on macOS 27.2 arm64. Times are UTC+8 on 2026-12-24. Elapsed times include preflight, retries, validation and network transfer. Jobs overlap.

| Milestone | Time | Elapsed |
| --- | --- | --- |
| Preflight | 11:49:41 | 0:00:00 |
| All kact jobs complete | 12:27:01 | 0:37:20 |
| Installers and update signatures verified | 12:31:54 | 0:42:13 |
| Both drafts verified | 12:46:19 | 0:56:38 |
| Private release published | 12:46:40 | 0:56:59 |
| Public release published | 12:46:52 | 0:57:11 |
| Public downloads checked | 12:50:02 | 1:00:21 |
| Updater and CLI compatibility checked | 12:50:13 | 1:00:32 |
| Website verified | 13:00:42 | 1:11:01 |

## Source and checks

Remote main commits verified with git ls-remote before release

- desktop `9cfe6f5cf4e62936630b4e2cda6e595fd6ed11d9`
- work `f37568fc3f86d5d8bc5b6727fccc367d0213bd20`
- parent `b2d98fde42fd67be926112669dbd4f6e7757def5`

Both clients passed `cargo fmt --all -- --check`, `cargo clippy --locked --workspace --all-targets -- -D warnings` and `cargo test --locked --workspace --no-fail-fast`. Aster passed 541 tests and ToWork passed 551, with 15 ignored in each. The first Aster test build lost the renderer directory during a concurrent rebuild. After comparing the rebuilt dist to the kact renderer snapshot, the same test command passed.

Each client passed `pnpm --dir apps/web typecheck`, `pnpm --dir apps/web test` (240 tests), `pnpm --dir apps/web check:i18n` (1,494 keys in eight locales) and `node scripts/check-native-options.mjs --no-claude-models` with Codex 0.180.0 and Claude Code 2.1.357. The latter was installed in a temporary release directory. `just desktop-shared-check` verified 71 shared sources and brand identities. `python3 -B tests/desktop_shared.py` passed four tests. [Native task and panel acceptance](../2026-12-24-spirit-header/OUTCOME.md) preceded the version bump.

## Packaging

Run `kact workflow_dispatch -W .kact/desktop-<workflow>.yml -j <job> -P self-hosted=-self-hosted --action-offline-mode --env PATH="$PATH" --env CARGO_BUILD_JOBS=3`. All 15 jobs succeeded.

- release ran renderers, darwin-arm64 and darwin-x64.
- windows ran windows with `--matrix arch:<arch> --env DESKTOP_WEB_BUILT=1` for x64 and arm64.
- linux ran linux-acp, linux-engines, linux-hosts, linux-work and linux-debs with `--env DESKTOP_ARCH=<arch>` for arm64 and x64 using the local sysroots.

The paired ACP source ID was `5e41aadc257ac4e53441da1a3966344ec978d63f`. Installers were checked for platform, application, companion, brand and embedded Office assets. Local Developer ID signing used timestamps and hardened runtime. Apple accepted the eight submissions below. Checks included stapling, `codesign --verify --deep --strict`, Gatekeeper assessment, read-only DMG mounting and updater archive extraction. Update signature checks used each client's configured public key.

| Product | App submission | DMG submission |
| --- | --- | --- |
| Aster-0.8.2-macos-arm64 | 9debb1f4-6821-4afa-b55c-053bd72cb0a8 | e5b9d9a1-2cc8-4a60-8903-77be55413d6b |
| Aster-0.8.2-macos-x64 | 0a49e5a6-9fa2-41b7-8b25-06487fe92a5e | c3c237a4-7304-4f8b-a849-2f0acce99552 |
| ToWork-0.8.2-macos-arm64 | 486b0d90-3cae-479c-bd09-9685a61a7a50 | 6b4603c8-1819-4256-a9f9-7d2b46a9660b |
| ToWork-0.8.2-macos-x64 | 90d6ec49-15b0-473e-99ca-05072ac69d9f | 00d0d13b-52ae-4a72-ae9a-e6069fb61671 |

| Installer | SHA-256 |
| --- | --- |
| Aster-0.8.2-macos-arm64.dmg | `d0c828e213a2906c9eae57a7d16fcf73fdac1cb8e301c7970f0d6eba629f4c57` |
| ToWork-0.8.2-macos-arm64.dmg | `2ae21edd5496aa5c8964442d5384cae554dfb53e38e64aec2a7366efbc12d02c` |
| Aster-0.8.2-macos-x64.dmg | `d8b32ee311d69389f42e055d0e19a580f15e4d6ef7578558f702815b39b8c24b` |
| ToWork-0.8.2-macos-x64.dmg | `372b260805221b617e462f14159cf7f079643d458c03eb4658ddd397028ca23e` |
| Aster-0.8.2-linux-arm64.deb | `05d7a05201495066fabb361a2323aeb84117e81b6034e685c54884218ba8049b` |
| ToWork-0.8.2-linux-arm64.deb | `15f5d2daa40671b789123a35b731ac01088bba8be2d866d88a47a0f42a4e81dc` |
| Aster-0.8.2-linux-x64.deb | `39909c600804e77d32ddaac79951ef3920abca7d216360c61c4893be18293836` |
| ToWork-0.8.2-linux-x64.deb | `c9b971b2cf9000185a758dd2589f6a61b25c1b7f12f6e53954455c04c259a4d1` |
| Aster-0.8.2-windows-arm64-setup.exe | `d7eabdd68651afacdabb7e4c9bae228c66a3cb42a386707ccb48576cbfb16918` |
| ToWork-0.8.2-windows-arm64-setup.exe | `600c4e9dc5ec8def29324aae50fe15d972802e0f6642bb1455853d06f2915aa3` |
| Aster-0.8.2-windows-x64-setup.exe | `209df8173f733b98bc6fa16f6e03e81f3e0230b24d6ef32b0b01dc09b146bbfd` |
| ToWork-0.8.2-windows-x64-setup.exe | `909aa1b1f44dbfd36bd455af4093a3a44f9ac7a0e007f9ca427347cdd7a824b3` |

## Distribution

Both repositories published v0.8.2 as Latest. The [Aster release](https://github.com/aster-ai-lab/aster/releases/tag/v0.8.2) targets the parent release commit and the [private release](https://github.com/kense-labs/towork/releases/tag/v0.8.2) targets the work commit. The observed publication interval was 57 minutes 11 seconds. End-to-end elapsed time through website verification was 1 hour 11 minutes 1 second, excluding this report commit.

Each draft and published release had 21 assets with matching names, sizes and SHA-256 digests. All 21 public assets were downloaded and hashed before switching the desktop-updates manifest. The downloaded six-platform manifest matched the local file byte for byte. The CLI stable manifest was unchanged. Private downloads were verified by authenticated GitHub metadata.

The site refresh changed exactly six desktop entries and retained the six CLI entries. The website command `npm --prefix apps/web test` passed 23 Python and 115 Node tests. The tag deployment was rejected by Pages environment protection. The [main deployment](https://github.com/aster-ai-lab/aster/actions/runs/51513276990) succeeded. The live homepage included all six desktop links for this release and no private brand mention.

## Explicitly not claimed

Full parent CI did not pass. Cross-platform text and qualification passed. The [Ubuntu Rust job](https://github.com/aster-ai-lab/aster/actions/runs/51506081182/job/159175999806) failed in `apps/aster/tests/cli_p0.rs:1104`. The ambiguous-title resume test received a missing-session result. This desktop release did not change that CLI path. Windows builds emitted unused code, linker debug information and NSIS character set warnings. No Windows Authenticode signing, installed-client update, or per-target native installation test is claimed.
