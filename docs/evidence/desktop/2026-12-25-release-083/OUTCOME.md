# Desktop and ToWork 0.8.3 local acceptance

2026-12-25 · Apple Silicon macOS build host · release_eligible: false

## Client changes

Both desktop repositories use version 0.8.3 in the Cargo workspace, web package and Tauri configuration. Cargo refreshed each workspace lock. The public product keeps its own identity and update feed. ToWork keeps its private brand, account configuration and release destination. These are working-copy checks.

| Issue | Change or decision | Evidence and remaining scope |
| --- | --- | --- |
| [#421](https://github.com/aster-ai-lab/aster/issues/421#issuecomment-8067895125) and [#416](https://github.com/aster-ai-lab/aster/issues/416#issuecomment-8067898794) | The built-in agent can dispatch the local `/mcp` command on its first prompt. The composer projects it into the global or restored command list if missing and uses the same list for warnings. Existing native metadata and other agents are preserved. | Both clients passed a real first-prompt dispatch with no model requests and a separate skill, connector and MCP tool test. A stale list is covered by unit tests. |
| [#420](https://github.com/aster-ai-lab/aster/issues/420#issuecomment-8067895994) | Expanded work logs provide top, bottom and collapse controls scoped to their own log. | Browser interaction checks with 121 entries, two viewport sizes and both brands passed 20/20 on macOS Chromium and 20/20 on Windows x64 Edge with fixture data. See [navigation](navigation.log). |
| [#419](https://github.com/aster-ai-lab/aster/issues/419#issuecomment-8067896869) | A negotiated task draft opens the local scheduler editor. Only user confirmation persists it. Repeated submissions use a stable source identifier. | See [task checks](scheduled-tasks.md). An external OS job created before this change is outside the task store. No import of arbitrary jobs. |
| [#418](https://github.com/aster-ai-lab/aster/issues/418#issuecomment-8067897896) | The YOLO hint distinguishes approval behavior, workspace file checks and host command execution. A common workspace ancestor permits work on sibling projects. | K ACP accepted an in-workspace read and refused absolute, relative, linked and write attempts outside the workspace before execution. All 5 checks passed using temporary names with spaces and Chinese characters. The requested unrestricted mode would violate the path contract. |
| [#410](https://github.com/aster-ai-lab/aster/issues/410#issuecomment-8067901739) | Clarified the scope of blocking account imports. Kept explicit denials, revocation and manual resumption of the preserved queue. | Both clients passed real service checks with temporary accounts, including restart and a single delivery after resuming. Per-client sandboxing and general process-level access control remain outside the host contract. |
| [#413](https://github.com/aster-ai-lab/aster/issues/413#issuecomment-8067899672) | Verified the Codex path without adding hidden instructions. | Both clients kept the Chinese user message through compaction and English tool output with a real Codex app server and local model fixture. No production GPT language guarantee. |
| [#411](https://github.com/aster-ai-lab/aster/issues/411#issuecomment-8067900701) | The existing Kylin native Flatpak path uses its own runtime and qualification. | 4/4 packing tests and 4/4 Flatpak readbacks, with guest tool diagnostics recorded below. Debian packaging does not establish that the GUI runs on Kylin V10 SP1. |

## Verification

The commands used the same source-verified ACP as [the terminal](../../code/2026-12-25-k-backend-promotion/OUTCOME.md). The service hosts were rebuilt after both web bundles. The browser checks ran with a temporary profile, local provider fixtures and the project Playwright environment. No installed window was reused.

```sh
G="$PWD/target/k-ga"
D=docs/evidence/desktop/2026-12-25-release-083
P="$G/083/pinned/aster-acp"
export PLAYWRIGHT_BROWSERS_PATH="$PWD/target/k-dev/pw-browsers"
just desktop-shared-check
python3 -B tests/desktop_shared.py
python3 -B tests/desktop_kylin_native.py
python3 -B tests/desktop_promotion.py
python3 -Bu "$D/boundary.py" "$P"
for app in desktop work; do
  cargo build --manifest-path "apps/$app/Cargo.toml" --locked -p aster-cli --all-features --bin aster-client -j 2
  (cd "apps/$app" && cargo fmt --all -- --check && pnpm --dir apps/web test --maxWorkers=2 &&
   pnpm --dir apps/web check:i18n && pnpm --dir apps/web typecheck &&
   node scripts/check-native-options.mjs --no-claude-models)
  for mode in menu dispatch; do python3 -Bu "$D/mcp.py" "$app" "$P" "$mode"; done
  service=docs/evidence/desktop/2026-12-24-issue-e2e/service.mjs
  node "$service" "apps/$app/target/debug/aster-client" "$P"
  node "$service" "apps/$app/target/debug/aster-client" "$P" "$(command -v codex)"
done
for group in interaction models office; do
  python3 -Bu docs/evidence/code/2026-12-25-k-client-e2e/desktop.py "$G/web5-$group" "$P" "$group"
done
```

- 77 shared sources verified, both identities verified, 4/4 shared-source tests and 6/6 release inventory tests. The first shared check caught an incomplete edit. The final shared check returned 0.
- Each client passed 252/252 web tests, type checking, formatting and the 1,501-key translation check for eight locales. The native schema checks exited 0 with Codex 0.180.0 and Claude Code 2.1.357.
- 10/10 interaction and 8/8 Office scenarios passed. The first model run passed 35/36. The ToWork revoke case recorded the original queued text and the paused state, then timed out finding the model option after reload. Three standalone reruns and the full second matrix passed using the same assertions and timeouts. The cause of the initial miss is unconfirmed.

```sh
driver=docs/evidence/code/2026-12-25-k-client-e2e/desktop.py
for i in 1 2 3; do TEST_ACP="$P" python3 -Bu "$driver" models --app work --queue revoke; done
python3 -Bu "$driver" "$G/web5b-models" "$P" models
```

The last full model run passed 36/36, covering error messages, interruption, transient failure, model switching and preserved queues. The combined final desktop runs passed 54/54. Additional task, MCP, workspace and navigation tests above are separate.

## Packaging

Local kact uses self-hosted jobs. The initial Cargo graph checks for macOS arm64 and Windows hit the 90-second cache lock limit. Retries used a separate offline dependency preflight. The first Linux arm64 step also failed when an in-progress shell script changed. The frozen script was run again from a fresh ACP staging directory. Both Linux ACP steps and independent identity checks returned 0.

```sh
kact workflow_dispatch -W .kact/desktop-release.yml -j renderers -P self-hosted=-self-hosted --action-offline-mode --env PATH="$PATH" --env CARGO_BUILD_JOBS=2
for arch in arm64 x64; do
  kact workflow_dispatch -W .kact/desktop-linux.yml -j linux-acp -P self-hosted=-self-hosted --action-offline-mode --env PATH="$PATH" --env CARGO_BUILD_JOBS=2 --env DESKTOP_ARCH="$arch"
  python3 scripts/build-desktop-acp.py "linux-$arch" --verify
done
```

The Linux arm64 retry also used `--env CARGO_NET_OFFLINE=true`. Both client public keys verified a local synthetic file signed by the Tauri signer for 0.8.3. This check covers the signing setup only.

## Native client and package checks

Each of the following ran inside each client repository. Clippy exited 0 for both clients. Aster had 542 passes and 15 ignored tests. ToWork had 552 passes and 15 ignored tests. Neither suite had a failure.

```sh
export CARGO_NET_OFFLINE=true CARGO_BUILD_JOBS=2 RUST_TEST_THREADS=2
cargo clippy --locked --workspace --all-targets -- -D warnings
cargo test --locked --workspace --no-fail-fast
```

The [Linux build record](linux.md) covers all four Debian packages. The target-specific results from [Windows](../../code/2026-12-25-k-backend-promotion/windows.py) include 18/18 native ACP checks on Windows 11 x64. The Windows SSH login ran in a noninteractive session. The full app's agent discovery also consults the current user's system registry. No production installation or interactive WebView2 launch was attempted there.

The following commands describe the successful local workflow invocations and source checks. The first attempts are retained separately in the run logs.

```sh
desktop_job() {
  recipe=$1
  job=$2
  shift 2
  kact workflow_dispatch -W ".kact/desktop-$recipe.yml" -j "$job" -P self-hosted=-self-hosted \
    --action-offline-mode --env PATH="$PATH" --env CARGO_BUILD_JOBS=2 "$@"
}
desktop_job release darwin-x64
desktop_job release darwin-arm64 --env CARGO_NET_OFFLINE=true
for arch in x64 arm64; do
  desktop_job windows windows --matrix "arch:$arch" --env DESKTOP_WEB_BUILT=1 --env CARGO_NET_OFFLINE=true
  python3 scripts/build-desktop-acp.py "win32-$arch" --verify
  python3 scripts/build-desktop-acp.py "darwin-$arch" --verify
done
```

## Independent checks of packaged code

The two NSIS packages per Windows architecture passed extraction and brand checks. Each group of six PE files matched the build outputs apart from the permitted Tauri installer marker. The four Mac apps and four Windows executables passed an additional 160/160 embedded Office checks, including the WASM kernel and fonts. Together with the Linux checks this covers 240/240 resources in the twelve target executables. The following Bash fragment consolidates the four Windows readbacks. The ARM64 checks used Python SHA-256 against the sidecars, with the same checksums as the command below.

```bash
for brand in Aster ToWork; do
  repo=apps/desktop
  suffix=""
  if [[ $brand == ToWork ]]; then repo=apps/work; suffix=/towork; fi
  for arch in x64 arm64; do
    t=x86_64-pc-windows-msvc
    cache=target/kact-win64$suffix
    if [[ $arch == arm64 ]]; then t=aarch64-pc-windows-msvc; cache=target/kact-win-arm64$suffix; fi
    release="$cache/$t/release"
    file="$brand-0.8.3-windows-$arch-setup.exe"
    (cd "dist/win32-$arch" && shasum -a 256 -c "$file.sha256")
    (
      tmp=$(mktemp -d)
      trap 'rm -rf "$tmp"' EXIT
      7zz x -y "-o$tmp" "dist/win32-$arch/$file"
      python3 -B scripts/check-desktop-windows-cross.py "$t" "$repo" "$tmp" \
        "target/desktop-acp/win32-$arch/aster-acp.exe" "$release/desktop-engine/asterdive.exe" "$release/$brand.exe"
    )
  done
done
```

```bash
office_rc=0
for name in Aster ToWork;do
 client=desktop; branch=""; if [[ "$name" = ToWork ]]; then client=work; branch="/towork"; fi
 for arch in arm64 x64;do
   if [[ "$arch" = x64 ]];then
      win="target/kact-win64$branch/x86_64-pc-windows-msvc/release"; apple=x86_64-apple-darwin/release
   else
      win="target/kact-win-arm64$branch/aarch64-pc-windows-msvc/release"; apple=release
   fi
   echo "$name $arch"
   python3 -B scripts/check_desktop_office.py "$G/083/candidates/$arch/$name.app/Contents/MacOS/$name" "apps/$client/apps/web/dist" "apps/$client/target/$apple/build" || office_rc=1
   python3 -B scripts/check_desktop_office.py "$win/$name.exe" "apps/$client/apps/web/dist" "$win/build" || office_rc=1
 done
done
exit "$office_rc"
```

The Mac app bundles were copied to a private staging directory before signing. The first Aster x64 signing wrapper stopped on an empty array in Bash 3.2. The second signed the app but could not parse the default entitlement display. The separate XML check and all subsequent readbacks succeeded. The [local input inventory](artifacts.json) records the submitted ZIP bytes, three signed executable hashes per app, bundle and build identities, and the eight Linux and Windows installers. The four ZIPs are submission inputs only. All four extracted K agents completed an isolated synthetic provider exchange on the Mac, including the two Intel agents under translation. All eight updater signatures and their version and filename comments matched. The script [inspect_artifacts.py](inspect_artifacts.py) reads the public updater key for each client. Its local verifier uses the existing minisign-verify library to verify the payload and print the authenticated comment.

```sh
PYTHONPATH=scripts:scripts/kact python3 "$D/inspect_artifacts.py" > "$G/083/artifacts.strict.json"
cmp "$G/083/artifacts.json" "$G/083/artifacts.strict.json"
```

## Promotion controls

The local workflow validates one reviewed SHA-256 receipt per destination. The disabled legacy workflows were left alone. A channel recovery rerun verifies the same released inventory, tag commit, Latest release ID and public downloads. It can update the public rolling manifest only. When a replacement upload fails, the uploader attempts to restore the previous bytes without overwriting an existing manifest. The private product retains its own manifest and its existing disabled online update policy.

The original inventory tests passed 6/6. Three additional recovery tests failed before implementation and the revised suite passed 9/9. The four local desktop workflows and both promotion workflows passed validation with the checksum-verified local kact 0.7.2 executable. The main build commands above ran with the installed kact 0.6.0.

```sh
python3 -B tests/desktop_promotion.py
for workflow in .github/workflows/publish-desktop.yml apps/work/.github/workflows/publish-desktop.yml .kact/desktop-{release,windows,linux,kylin}.yml; do
  kact --validate -W "$workflow"
done
```

## Signed local release sets

The first Keychain profile lookup failed and the separate key-only authentication attempt returned HTTP 401. A later retry of the original profile succeeded. All eight previous 0.8.2 submission IDs matched the service history. No credential replacement or access to prior conversation logs was required. The reason for the initial lookup failure was not established.

The following commands describe the local per-target signing and submission steps. The four signed apps were submitted as ZIPs. Each signed disk image was submitted separately after stapling its app. The attachment was read-only and the Applications link had to point to the system Applications directory. The host, K ACP and AsterDive in each mounted image and extracted update archive were compared byte for byte with the signed source. The helper checked the executable signatures and microphone entitlement and refused mismatched bundle IDs.

```bash
xcrun notarytool history --keychain-profile aster-notary --output-format json
# For each product and architecture, with the local Developer ID identity and client entitlements
codesign --force --timestamp --options runtime --sign "$identity" "$app/Contents/MacOS/aster-acp"
codesign --force --timestamp --options runtime --sign "$identity" "$app/Contents/MacOS/asterdive"
codesign --force --timestamp --options runtime --sign "$identity" --entitlements "$entitlements" "$app"
codesign -d --entitlements - --xml "$app"
ditto -c -k --keepParent --sequesterRsrc "$app" "$zip"
xcrun notarytool submit "$zip" --keychain-profile aster-notary --output-format json --wait --timeout 40m
xcrun stapler staple "$app"
codesign --verify --deep --strict "$app"
xcrun stapler validate "$app"
spctl --assess -vv --type execute "$app"
ditto "$app" "$tmp/folder/$name.app"
ln -s /Applications "$tmp/folder/Applications"
hdiutil create -quiet -volname "$name" -fs HFS+ -format UDZO -srcfolder "$tmp/folder" "$image"
codesign --force --timestamp --sign "$identity" "$image"
xcrun notarytool submit "$image" --keychain-profile aster-notary --output-format json --wait --timeout 40m
xcrun stapler staple "$image"
codesign --verify --strict "$image"
xcrun stapler validate "$image"
spctl --assess -vv --type open --context context:primary-signature "$image"
hdiutil attach -readonly -nobrowse -mountpoint "$tmp/mount" "$image"
# The same app checks ran before detach and on the extracted update archive.
hdiutil detach "$tmp/mount"
COPYFILE_DISABLE=1 tar -czf "$archive" -C "$source" "$name.app"
tar -xzf "$archive" -C "$tmp/unpacked"
pnpm dlx @tauri-apps/cli@2.12.6 signer sign --app-version 0.8.3 -f "$KEY_PATH" "$ARCHIVE"
```

[Apple receipts and release file hashes](seal.json) contain 8/8 accepted jobs with distinct IDs and matching submission hashes. The DMG submission hash precedes stapling. The installer checksum is for the final stapled file. The four targets passed 16/16 staple validations and 16/16 Gatekeeper checks covering the app, disk image, mounted app and update archive readback. All 12/12 application updater signatures, authenticated filenames and versions verified, along with all 12 installer checksums. The [seal checker](seal_check.py) ran on the signing host with the read-only notary log lookup. It uses the pre-staple hashes captured from the signed disk images and the signed ZIP inventory.

The two local directories under `target/k-ga/083/release` each hold six installers, six checksums, two Mac updater archives, six signatures and one manifest. Aster's compatibility manifest matches the CLI stable asset with SHA-256 `68132f75f91b0debc59c25edf4677030284e8961f3084d187592366d2de3cdad`. The private package has its own six-platform manifest. The [local rehearsal](rehearsal.py) passed 3/3 scenarios using the actual release files, simulated GitHub responses and local download copies. It exercised public promotion, recovery after interruption between publication and feed delivery, and private promotion.

```sh
gh release download aster-cli-stable -R aster-ai-lab/aster -p latest.json -O "$G/083/compat-latest.json" --skip-existing
export PYTHONPATH=scripts:scripts/kact
python3 "$D/seal_check.py" > "$G/083/seal.pending.json"
mv "$G/083/seal.pending.json" "$G/083/seal.json"
python3 "$D/rehearsal.py"
```

## Additional native Kylin candidates for issue 411

The two architectures used the matching Linux K agents and hosts above. These four native Flatpaks are outside the 12 standard installers and both 21-file inventories. The initial VM startup waiter did not finish even though the VM reported ready and SSH showed cloud-init complete. The local waiter was stopped (137). The direct guest readiness check passed, then the package-only run used kact 0.7.2 on the Mac and a local x86_64 Ubuntu 24.04 QEMU guest. The workflow ran from 22:11:02 to 22:39:56 UTC+8. The VM was stopped and its state rechecked.

```bash
kact vm ssh --user ubuntu towork-x64-verifier 'cloud-init status --wait && test "$(uname -m)" = x86_64'
kact workflow_dispatch -W .kact/desktop-kylin.yml -j kylin -P self-hosted=-self-hosted \
  --action-offline-mode --env PATH="$PATH" --env KYLIN_VM=towork-x64-verifier \
  --env KYLIN_USER=ubuntu --env KYLIN_STAGE=package --env DESKTOP_ARCH=all
for arch in arm64 x64; do (cd "dist/kylin-$arch" && shasum -a 256 -c *-0.8.3-*.sha256); done
kact vm stop towork-x64-verifier
```

All four imports and OSTree checkouts passed payload comparisons, desktop entry, metadata, executable bit, exported icon and ELF architecture checks. The command returned 0 and all four sidecar checks passed. Each import emitted three critical diagnostics about null arguments in `g_str_has_prefix`, `_ostree_repo_get_remote` and `g_propagate_error`. These remain unexplained. No Kylin GUI, runtime installation or target user environment was tested.

| File | SHA-256 |
| --- | --- |
| Aster-0.8.3-kylin-arm64.flatpak | `845ba0cfa1dc5f4c070a5c8a3e42bde812f42b758ba87bebc4902215edbc63d0` |
| ToWork-0.8.3-kylin-arm64.flatpak | `d925a448a183fa37d9bd4eed500c6d8eca2114a25ca80566122f15b4fae1c823` |
| Aster-0.8.3-kylin-x64.flatpak | `2f52a16ae0abdaee7694737158eef5750c0eb398dacba5344d999ade34cda233` |
| ToWork-0.8.3-kylin-x64.flatpak | `d32b96d6842864d205000ed6afc99d9b5d7c9b32e7e06d03ed5b68ae9f2ec73d` |

## Timing and source provenance

All times are 2026-12-25 UTC+8. The version preflight started at 20:02:18. The twelve target builds and first round of signing finished at 22:03:23. Apple submission, stapling, verification and remaining update signing ran from 22:07:20 to 22:23:30. The elapsed interval from preflight to all signed packages was 2 h 21 min 12 s. Final receipt reconciliation and the local release simulation ended at 22:24:19, 2 h 22 min 01 s from preflight. Test suites ran concurrently. Neither figure measures time to public availability.

The remote main revisions observed before staging were `e73ecbc1320d3aa589c6f5da6dcc0bff51628334` for the parent, `61892ac51ceeba8175bb1762c20ea8a16685091f` for the public client and `fc5d7a4e663c935d78d5d40afabf30c8bb57be31` for the private client. All local packages include uncommitted sources. No draft was made against an older revision. The subsequent authorized promotion is recorded below.

The complete K unit rerun ended at 23:16:36, 3 h 14 min 18 s after the version preflight. See [the K test report](../../code/2026-12-25-k-backend-promotion/results.json) for the initial failed assertion and successful repetitions. A final read of GitHub at 23:10 UTC+8 showed 8/8 issue replies present, 8 open issues and both latest release tags at v0.8.2.

## Publication on 2026-12-26 (UTC+8)

The public [v0.8.3](https://github.com/aster-ai-lab/aster/releases/tag/v0.8.3) points to `79182ba89955d89d7581352fed6890454d1c9c95`. The client gitlinks at that commit are `aa4b6f5185b557fb1948c729cda1d9741c140925` and `e01f2c99a065d41b939964bf66efbf13df2a190d`. The private tag points to the latter. The local builds preceded their source commits. All 293 K source inputs were reconciled, including the externally pinned QuickJS source. The staging review excluded unrelated local edits. No separate clean-checkout rebuild is claimed.

Following HTTP 408 responses, the final three private files were uploaded over an SSH tunnel in 32, 38 and 39 seconds. Authentication and TLS termination stayed with the local client and GitHub. Each draft matched 21/21 local asset hashes. The [public Actions job](https://github.com/aster-ai-lab/aster/actions/runs/51813332279) succeeded. The private hosted job 51813345807 was refused before execution by GitHub billing. The signing host ran the same checked-in private script with the original private draft ID, main SHA and inventory receipt. No billing or runner settings changed.

- Public Latest at 00:18:34 and private Latest at 00:20:37. Elapsed from version preflight to both publications was 4 h 18 min 19 s, including verification and waiting for authorization.
- After publication, both Latest IDs, tag SHAs, names, sizes and GitHub digests matched. All 42/42 assets matched and both six-entry manifests matched the exact versioned URLs and local signatures. The public workflow additionally downloaded and hashed all eight public binary payloads. CLI stable and Latest compatibility files matched byte for byte.
- The initial site workflow 51807198728 exposed a stale main-branch Rust example link. Correcting the live source path preserved historical references. After `node apps/web/scripts/build_releases.mjs --refresh`, all six desktop links changed to 0.8.3 and all six CLI entries were unchanged. `npm --prefix apps/web test` passed 23/23 Python and 115/115 Node tests.

## Explicitly not claimed

No installed updater, Authenticode, universal OS coverage or comprehensive account isolation is inferred from these checks. Browser tests do not cover a native WebView on every platform. No live model was needed for these client checks.
