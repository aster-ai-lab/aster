# macOS permissions on the action that needs them

Studio's workbench opens before screen recording, microphone or Accessibility is needed. The recording command validates the requested target, obtains screen capture permission and then requests microphone access. It waits for the AVFoundation callback asynchronously so the main thread can deliver the decision. Automatic scrolling in a visual capture requests Accessibility when the first valid scroll needs it. A denied request returns the existing guidance and leaves manual capture available. [Studio PR 23](https://github.com/aster-ai-lab/studio/pull/23) · [Issue #324](https://github.com/aster-ai-lab/aster/issues/324)

## Results

Twenty-two native capture, microphone and computer-use tests, 153 renderer tests and 183 Studio contracts passed. Workspace formatting and the locked workspace all-targets compile passed. Studio Clippy completed with existing warnings in unchanged functions. The Info.plist check and staged whitespace check passed.

Fresh macOS ARM64 Studio builds with matching production renderers provided the native receipts. A normal conversation, a disabled screenshot shortcut and switching on the screenshot preference made zero permission requests. The enabled screenshot action called the screen-recording request once. A valid scroll attempted one Accessibility request on the main thread. An invalid scroll stopped without requesting access.

In the recording replay, an AVFoundation fixture delivered its decision on the main queue after 500 ms. Before the change the main thread blocked and the command failed to return within the replay's three-second deadline. After the change the recording entry point returned the expected response on denial, and a repeat reused the existing denial. The affirmative control delivered the callback and reused the authorization. A separate probe passed the microphone request through to real AVFoundation. macOS logged one microphone prompt on recording and zero on startup. Screen capture authorization was simulated for that probe. The destination guard stopped it before producing a recording. [Native permission and launch receipts](native-receipts.json)

## Commands

```sh
export CARGO_TARGET_DIR="$PWD/target/studio/aster" ASTER_TENANT_SLUG=aster STUDIO_COMPANIONS_STAGED=1 CARGO_BUILD_JOBS=4
TAURI_CONFIG=$(python3 apps/studio/scripts/studio_product.py aster tauri-config --target-dir "$CARGO_TARGET_DIR")
export TAURI_CONFIG
cargo fmt --all -- --check
cargo test --locked -p aster-studio --lib --no-default-features --features tenant-aster -- \
  capture:: macos_permissions:: agent_plane::computer_use_tests:: --test-threads=2
cargo clippy --locked -p aster-studio --all-targets --no-deps --no-default-features --features tenant-aster
cargo check --locked --workspace --all-targets
(cd apps/studio && ./node_modules/.bin/vitest run --project renderer \
  src/renderer/components/composer/screenshot/__tests__/VisualFeedbackEditor.test.tsx \
  src/renderer/components/composer/recording/__tests__/ComposerRecordingControl.test.tsx \
  src/renderer/components/layout/__tests__/AppShell.test.tsx \
  src/renderer/hooks/__tests__/useWindowCommands.test.tsx src/renderer/shell/studioMainBridge.test.ts --maxWorkers=3)
plutil -lint -- apps/studio/src-tauri/Info.plist
just studio-contracts
just studio-land-check
```

The earlier replays used the Studio fresh-build helper to build the native host and the matching production renderer, then verified the build stamp and staged launcher before launching a disposable profile.

```sh
(
  cd apps/studio
  for probe in 324-permission-demand 324-ax-demand 324-recording-mic-after 324-real-consent; do
    export STUDIO_RENDERER_DIST=".studio/dist/issue-$probe" CARGO_BUILD_JOBS=4
    node scripts/e2e-fresh-build.mjs --build
    node scripts/e2e-fresh-build.mjs --verify
    python3 scripts/studio_product.py aster stage-launcher --target-dir ../../target/studio/aster
  done
)
```

## Explicitly not claimed

The real microphone prompt was attributed to iTerm as the responsible process for the debug-bundle launch. Consent through the installed Desktop bundle, direct interaction with the system prompt, and the public Desktop build remain unverified. Screen and Accessibility denials were simulated in the isolated WebView probes.
