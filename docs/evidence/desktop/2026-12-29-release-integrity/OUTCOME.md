# Desktop Release Integrity Verification

Date: 2026-12-29
Root checkout: `fb98023928ea542158c8647ba01137f055e5bc08` (`origin/main`)
Aster desktop submodule: `232cdd4fe467606bf153dcafcbae3b32243b22a4`
ToWork desktop submodule: `3078df895600453cd9efde7b98e0a608465e0690`
Host: macOS 27.2.1, arm64, Xcode 27.3

This pass covers release artifact integrity, native Tauri WebView interaction, and
the currently configured six-target build matrix. It uses the current checkout
and a KOffice checkout selected explicitly with `ASTER_KOFFICE_ROOT`.

## Build inputs and application bundles

The matching renderer and native binaries were rebuilt before the GUI checks.
The default system Python was 3.9.6, while the build scripts require Python
3.11 or newer. A temporary PATH shim selected `/opt/homebrew/bin/python3.12`.
No repository files were changed for that shim.

```sh
PATH=/tmp/aster-python312-bin:$PATH \
ASTER_KOFFICE_ROOT=/Volumes/GXF-Q-8T/kense/koffice \
bash scripts/build-desktop-macos.sh

PATH=/tmp/aster-python312-bin:$PATH \
ASTER_KOFFICE_ROOT=/Volumes/GXF-Q-8T/kense/koffice \
TOWORK_ACP="$PWD/target/desktop-acp/darwin-arm64/aster-acp" \
TOWORK_K_HOST="$PWD/target/desktop-host/darwin-arm64/aster-desktop-host" \
sh apps/work/scripts/build-macos.sh
```

Both builds completed. The bundle checks reported `Verified 2 web + 7 KOffice
resources`. The resulting bundles were `Aster.app` and `ToWork.app`, both
version `0.8.4`, with arm64 Mach-O executables and the expected web and KOffice
resources. The built-in Tauri signing step used `-` and skipped notarization
because no Apple credentials were configured.

## Developer ID signing and package checks

For this pass, copies of the freshly rebuilt bundles were placed under the
ignored directory `target/release-integrity/` and signed with the installed
identity `Developer ID Application: Lijin Zhu (5L9P7TS6DM)`. Nested ACP, host,
and engine binaries were signed before the outer application bundle.

| Artifact | Bundle identifier | Signature verification | Architecture |
| --- | --- | --- | --- |
| `target/release-integrity/Aster.app` | `ai.aster.client` | `codesign --verify --deep --strict`, designated requirement | arm64 |
| `target/release-integrity/ToWork.app` | `com.toyou.towork.client` | `codesign --verify --deep --strict`, designated requirement | arm64 |

The application bundles were archived with `ditto`, packed into signed DMGs,
and checked with both `codesign --verify --strict` and `hdiutil verify`.
The generated package digests were:

| Package | Size | SHA-256 |
| --- | ---: | --- |
| `Aster.dmg` | 72,939,599 bytes | `085d47f5c823af088a243db3dcb7dcb4df5a5aecd382ad16fd972366597f8eda` |
| `ToWork.dmg` | 71,122,286 bytes | `ec97c1b49d4dfb44895b4681205d235ed7d54155bcc2b53f14750122a8a51497` |

These are local verification artifacts and were not added to Git.

## Notarization and Gatekeeper result

The signing identity is valid, but the local keychain has no `aster-notary`
credential profile. `xcrun notarytool history --keychain-profile aster-notary`
returned `No Keychain password item found for profile: aster-notary`.

Consequently, neither application has a stapled ticket:

```text
Aster.app does not have a ticket stapled to it.  (stapler exit 65)
ToWork.app does not have a ticket stapled to it. (stapler exit 65)
```

Gatekeeper rejected both local bundles and both DMGs with
`source=Unnotarized Developer ID`. This is an expected, explicit limitation of
this host session. The artifacts are Developer ID signed, but they are not
notarized release artifacts.

## Native Tauri WebView interaction

The signed applications were launched as native macOS `.app` bundles through
the computer-use application surface. Accessibility state showed a real app
window with the Tauri HTML document, rather than a headless browser page.

| Application | Native document | Interaction result |
| --- | --- | --- |
| Aster | `Aster`, `127.0.0.1:59814/` | Focused the composer, typed `native WebView smoke`, confirmed the value through accessibility state, collapsed and restored the sidebar, deleted the unsent draft, and quit cleanly. |
| ToWork | `ToWork`, `127.0.0.1:60080/` | Focused the composer, typed `native WebView smoke`, confirmed the value through accessibility state, deleted the unsent draft, and quit cleanly. |

No message was sent to an external agent. Both app processes were absent after
quit. This verifies native window/WebView input and basic controls. It does not
verify a live model conversation or the external native KOffice window launch.

## Build matrix

The matrix planner accepted all six configured targets:

```text
darwin-arm64, darwin-x64, win32-arm64, win32-x64, linux-arm64, linux-x64
```

`kact build --project aster --release-version 0.8.4 --ref HEAD --mode
candidate --targets darwin-arm64,darwin-x64,win32-arm64,win32-x64,linux-arm64,linux-x64
--dry-run --wait` succeeded with run `83`, planning nine jobs. This is a DAG
planning result and does not produce binaries.

The corresponding non-dry run (run `84`) did not build any target. All stage-0
jobs failed during `Resolve` with `missing workflow step or CI script`, so the
Linux and Windows packaging jobs were skipped. This is an orchestrator/workflow
configuration failure, not a successful or failed product compilation result.

The local cross-toolchain probe returned `ok:12`, `drift:0`, `missing:2`.
`cargo-xwin` is absent and the xwin CRT/SDK cache is not populated. The host
also has no QEMU commands for direct guest execution. The registered Kact VMs
are stopped and were not used to claim runtime coverage.

The only platform binaries built and exercised in this pass are macOS arm64
Aster and ToWork bundles. `scripts/build-koffice.py` currently stages
`libkoffice.dylib` and links the bridge with `@loader_path`, and the current
release scripts that stage KOffice resources are the macOS arm64 scripts. The
macOS x86_64, Windows arm64/x64, Linux arm64/x64, and Kylin KOffice runtimes
were not built or tested. Their release packages are therefore not verified.

## Checks run

- `codesign --verify --deep --strict` and designated-requirement checks for both app bundles: **PASS**.
- Signed DMG `codesign --verify --strict`: **PASS** for both packages.
- `hdiutil verify`: **PASS** for both packages.
- `spctl` application and install assessments: **REJECTED as unnotarized**, as expected without Apple credentials.
- Native Tauri WebView interaction for Aster and ToWork: **PASS**.
- `kact env --profile tauri-cross`: **PASS with two missing host prerequisites**.
- Six-target Kact dry-run planning: **PASS**.
- Six-target Kact execution: **BLOCKED during Resolve** by missing workflow steps/scripts.
- The prior KOffice integration evidence remains authoritative for Bombadil fixture/live E2E, Playwright OfficeEditor 8/8, frontend checks, and KOffice host smoke.

## Explicitly not claimed

- Apple notarization, stapled tickets, or Gatekeeper acceptance for Aster or ToWork.
- A notarized DMG, updater package, channel manifest, or notarization submission.
- Windows Authenticode signing or Windows installer verification.
- Linux, Kylin, macOS x86_64, Windows arm64/x64, or Linux arm64/x64 runtime/build success.
- Native Tauri WebView behavior on platforms other than this macOS arm64 host.
- A live model conversation, ACP authentication, or external native KOffice GUI launch from the native apps.
- Headless Chromium results as evidence of native Tauri GUI behavior.

## Aster-only release rebuild and local Developer ID check

The Aster Desktop package was rebuilt again from the current checkout with the
explicit KOffice root below. The script completed its ACP, K Desktop Host,
DeskDive, renderer, KOffice resource, and arm64 bundle checks.

```sh
PATH=/tmp/aster-python312-bin:$PATH \
ASTER_KOFFICE_ROOT=/Volumes/GXF-Q-8T/kense/koffice \
bash scripts/build-desktop-macos.sh
```

The resulting `Aster.app` reports version `0.8.4`, contains 2 web and 7
KOffice resource groups, and passed `codesign --verify --deep --strict` before
and after packaging. The nested KOffice Mach-O files, ACP, host, and DeskDive
were signed before the outer bundle with the installed identity
`Developer ID Application: Lijin Zhu (5L9P7TS6DM)`. The outer bundle reports
the same Developer ID chain, Team ID `5L9P7TS6DM`, a secure timestamp, and
arm64-only executables.

A locally created package was verified with `hdiutil` and deep code-signature
checks:

| Package | Size | SHA-256 |
| --- | ---: | --- |
| `target/release/bundle/macos/Aster-0.8.4-aarch64.dmg` | 73,220,682 bytes | `7ea5c343b257311c09f6985a1e38f9a58614b5ee56b94b71485ba73f7f8c2fa6` |

`spctl --assess` rejected the mounted app as `source=Unnotarized Developer ID`.
`xcrun stapler validate` reported no stapled ticket. A direct submission attempt
with profile `aster-notary` failed because the local keychain has no password
item for that profile. This remains a signed, unnotarized local artifact.

## Native Aster release WebView harness follow-up

The freshly rebuilt Aster release bundle was started from its native executable
with `--new-instance` while the checkout's Aster Dev process remained open.
The bundled K Desktop Host and ACP children started on loopback, and
`agent-desktop` observed a visible Tauri window for the release process.

Semantic native UI actions selected Claude Code, Codex, and Gemini CLI in fresh
sessions. Claude Code and Codex both returned `OK` for `Reply exactly OK`, with
idle host threads and `turn_end` `end_turn`. Gemini CLI was discovered and
started, then returned the explicit missing-key error. The K Host WebSocket
reported `core: "k"` and installed paths for all three harnesses.

This is native arm64 WebView and K Host evidence for the current Aster package.
The `--new-instance` argument was used to isolate the release process from the
other Aster instance. Standard LaunchServices startup without that isolation
remains unverified in this session. No notarization, cross-platform runtime, or
full feature-coverage claim is added.

## 2026-12-30 Aster Desktop follow-up

### Native Aster UI

The current Aster Desktop release process was exercised through the native
Tauri WebView with `agent-desktop`. `Reply exactly OK` returned `OK`, a task
workspace opened, the root workspace tree was displayed, `AGENTS.md` opened as
a document tab, Markdown edit mode was entered and cancelled without changing
the file, and the workspace panel collapsed successfully. The proxy picker
listed Aster, Claude Code, Codex, Gemini CLI, and Devin. A close-workspace click
timed out with `APP_UNRESPONSIVE`; the safe action was not delivered, and
`agent-desktop restore` brought the app back. This interaction remains a native
UI limitation to investigate and is not counted as a close-workspace pass.

### KAct and Windows cross-builds

The current local KAct environment reports all required tools except the stale
xwin CRT/SDK cache probe. A two-target dry run (`darwin-arm64,win32-x64`)
succeeded as run `85` and planned three jobs. The corresponding Windows actual
run `86` stopped in `Resolve` with `missing workflow step or CI script`. The
repository workflow exists, so this is an unresolved KAct resolver/configuration
limitation and no KAct run is claimed as a produced release.

Aster Windows x64 was built from the current checkout with the pinned
Rust toolchain, Zig 0.17.1, and `cargo-xwin` 0.25.0:

```sh
PATH=/tmp/aster-python312-bin:$PATH \
RUSTUP_TOOLCHAIN=1.97.1-aarch64-apple-darwin \
WINDOWS_ARCH=x64 CARGO_BUILD_JOBS=4 \
bash scripts/build-desktop-windows-cross.sh compile
```

The NSIS installer is
`target/kact-win64/x86_64-pc-windows-msvc/release/bundle/nsis/Aster_0.8.4_x64-setup.exe`
with SHA-256
`599122fe555eb5b245663cbc436a665860ada349bcd8478058ea52b99c5cf3f7`.
`check-desktop-windows-cross.py`, the Office resource checker, and
`kact vm verify-win-pe` passed. The PE is AMD64 GUI, the bundle contains 2 web
and 7 KOffice resource groups, and no `VCRUNTIME140` import was found.

The first Aster Windows ARM64 link attempt exposed missing `neon_*` helper
symbols from the K C runtime. The existing source comment requires the scalar
fallback for MSVC ARM64, but the cross clang predefines selected the NEON path.
The build now defines `K_NO_NEON` for the Windows ARM64 target and the C source
uses its portable path. `cargo fmt --all -- --check`, `cargo check --locked -p
aster-core --manifest-path apps/desktop/Cargo.toml`, and the ARM64 rebuild all
passed. The resulting installer is
`target/kact-win-arm64/aarch64-pc-windows-msvc/release/bundle/nsis/Aster_0.8.4_arm64-setup.exe`
with SHA-256
`97a97e9873e4f3ae5065c9cb7698c92cf043b52381d4f6f32ffbb3c30bf68714`.
The ARM64 PE reports `IMAGE_FILE_MACHINE_ARM64` and GUI subsystem,
`check-desktop-windows-cross.py`, the Office resource checker, and
`kact vm verify-win-pe` passed with no `VCRUNTIME140` imports. Both Windows
installers are unsigned because the build host is macOS.

These Windows results are cross-compiled and statically inspected artifacts.
The registered Windows VMs were stopped, Wine was unavailable, and no native
Windows runtime, WebView, KOffice runtime, or GUI result is claimed. Linux,
macOS x86_64, ToWork Windows packages, and Kylin remain outside this follow-up.

## 2026-12-30 Aster Desktop MCP stdio and native smoke follow-up

### GUI-launched MCP stdio resolution

Issue `#433` identified a release GUI environment whose PATH contained only
system directories. MCP stdio declarations using `npx`, Bun, Cargo-installed
tools, or another executable under the user's standard tool directories then
failed with `ENOENT`, while the UI reported no connected servers.

The K Desktop Host process layer now builds a portable augmented PATH, keeps a
declaration's explicit `PATH` override authoritative, resolves the executable
before spawning, and supports the normal Windows executable suffixes. MCP
stdio is the only caller that opts into this behavior, so existing ACP and
other process launches retain their previous environment contract.

The implementation was locked and rebuilt with:

```sh
cd k && k lock --offline
python3.12 scripts/build-desktop-acp.py darwin-arm64
```

Two hermetic comparisons against the previous bundled ACP were run with a
minimal `/usr/bin:/bin` PATH. A fake `mcp-probe` under `$HOME/.local/bin`
changed from `No MCP servers connected.` to `MCP: 1 server(s), 1 tool(s)` with
`path_probe`. A second declaration supplied an explicit custom `PATH` and
changed from the same failure to one discovered `explicit_probe` tool. The
explicit-path case used an absolute interpreter in its fixture, confirming that
the declared PATH remains the launch boundary rather than being silently
expanded.

`cargo fmt --all -- --check` and `git diff --check` passed. The K test command
could not complete in this environment because its TinyCC JIT reports that it
does not support threads. The filtered build-mode MCP run completed 2 tests and
reported 7 failures because `verification/tui/dispatch_test.k` cannot resolve
the existing `ktui`, `aster_tui`, and related modules in this checkout. Neither
is counted as a complete K test suite pass. The failures are unrelated to the
MCP process-layer files changed here. A focused build-mode regression for the
new resolver passed independently as `1 passed; 0 failed`.

### Fresh native Aster build and WebView interaction

The Aster arm64 release bundle was rebuilt from the current checkout with the
KOffice checkout supplied through `ASTER_KOFFICE_ROOT`. ACP, K Desktop Host,
DeskDive, the renderer TypeScript build, Tauri release build, and KOffice
staging completed. The bundle checker reported `Verified 2 web + 7 KOffice
resources`. The native executable was launched with `--new-instance` and
`agent-desktop` observed the Tauri window and its WebView.

In the native UI, entering `Reply exactly OK` and submitting it opened a task
workspace and displayed the assistant reply `OK`. The accessibility tree showed
the running WebView URL on the loopback K Desktop Host and the task's completed
state. This is native macOS Tauri WebView evidence. It does not convert prior
headless Playwright results into native GUI coverage.

The current local rebuild was ad-hoc signed because the Tauri build selected
identity `-`. Apple notarization credentials were unavailable, so this build
does not add notarization or Gatekeeper evidence. The earlier signed,
unnotarized Developer ID DMG remains the release-integrity artifact recorded
above.

The following local checks also passed after the rebuild:

```text
python3.12 scripts/kact/desktop_host.py smoke
python3.12 scripts/check_desktop_office.py apps/desktop/target/release/bundle/macos/Aster.app/Contents/MacOS/Aster apps/desktop/apps/web/dist
python3.12 -m unittest scripts/kact/test_desktop_backend.py   # 9/9
cargo fmt --all -- --check
git diff --check
```

Explicitly not claimed here are complete closure of issue `#433`'s error
reporting behavior, all harness and feature coverage, Apple notarization,
native Linux or Windows GUI execution, or a 100% test-coverage result. The
existing Windows artifacts remain cross-compiled and statically inspected, and
the KAct Windows resolver limitation remains documented above.
