# Scheduled-task previews and save confirmations

New manual Cron tasks use the local IANA time zone. Editing a saved schedule preserves its evaluation zone, including the implicit UTC default. The Agent can preview the next run with the native scheduler before asking for confirmation. The preview returns the trigger kind, the next UTC instant and the time with its local offset. [Studio PR 21](https://github.com/aster-ai-lab/studio/pull/21) · [Issue #354](https://github.com/aster-ai-lab/aster/issues/354) · [Issue #355](https://github.com/aster-ai-lab/aster/issues/355)

The conversation verifies the native create response and links to the saved task. A finished turn with a failed or missing create response offers a draft for the user to review and send. An identical Agent retry returns the saved task, including its session reuse setting. Reopening Automation refreshes tasks saved while the view was closed. [Issue #356](https://github.com/aster-ai-lab/aster/issues/356)

## Results

Twenty-two focused Rust tests, 164 renderer tests for the scheduler, four confirmation and receipt tests, and 183 Studio contracts passed. The locale check validated 25,302 entries. The workspace formatter and diff whitespace checks passed. Locked Studio Clippy completed with existing warnings. The warnings in the edited Rust files point to unchanged code, including the nested model check and the scheduler module's existing test-module placement. The locked workspace all-targets compile check completed in 6 minutes 20 seconds with existing warnings.

Earlier fresh macOS ARM64 Studio builds and a broader locally notarized 0.2.5 candidate supplied the native receipts. The manual and Agent daily paths both saved 20:39 JST as 11:39 UTC. The exact reported annual Cron preview returned a recurring schedule and 20:42 JST on its next matching date. A native one-shot task executed once, stored its reply and completed. The confirmation retry prepared an unsent draft, then saved one task after the user's explicit submission. Its visible receipt opened that task. The retry tests preserved two native run replies in one reused session. [Native receipts and build identities](native-receipts.json)

## Commands

The focused source checks ran on macOS ARM64 with Rust 1.97.1, the Aster tenant feature and staged companions.

```sh
export CARGO_TARGET_DIR="$PWD/target/studio/aster" ASTER_TENANT_SLUG=aster STUDIO_COMPANIONS_STAGED=1 CARGO_BUILD_JOBS=4
TAURI_CONFIG=$(python3 apps/studio/scripts/studio_product.py aster tauri-config --target-dir "$CARGO_TARGET_DIR")
export TAURI_CONFIG
cargo fmt --all -- --check
cargo test --locked -p aster-studio --lib --no-default-features --features tenant-aster -- \
  schedule_task agent_plane::schedule:: agent_plane::schedule_mcp:: agent_plane::tasks:: bundled_skills::
cargo clippy --locked -p aster-studio --all-targets --no-deps --no-default-features --features tenant-aster
cargo check --locked --workspace --all-targets
(cd apps/studio && ./node_modules/.bin/vitest run --project renderer \
  src/renderer/pages/settings/__tests__/TasksSettings.test.tsx src/renderer/pages/schedule \
  src/renderer/utils/__tests__/time.test.ts src/renderer/hooks/agent/__tests__/useTasks.test.ts)
(cd apps/studio && ./node_modules/.bin/vitest run --project renderer \
  src/renderer/pages/agents/taskConversation/__tests__/TaskConversationMessage.test.tsx \
  src/renderer/pages/agents/__tests__/WorkbenchHome.test.tsx \
  -t 'requires a scheduler receipt|offers a draft to check|opens the saved task|returns to the composer when a scheduled')
(cd apps/studio && pnpm i18n:check)
just studio-contracts
just studio-land-check
```

The earlier native receipts record the host and renderer digest for each replay. The fresh-build helper ran the native build from the repository root and a production Rsbuild from Studio. The replay launched the staged Aster executable against that renderer in a disposable profile with a loopback provider.

```sh
(
  cd apps/studio
  for probe in 354-manual-cron 355-scheduler-preview 356-save-receipt 356-schedule-retry; do
    export STUDIO_RENDERER_DIST=".studio/dist/issue-$probe" CARGO_BUILD_JOBS=4
    node scripts/e2e-fresh-build.mjs --build
    node scripts/e2e-fresh-build.mjs --verify
    python3 scripts/studio_product.py aster stage-launcher --target-dir ../../target/studio/aster
  done
)
```

## Explicitly not claimed

The original GLM-5.3 conversation, a public Desktop build, and native scheduler behavior on Windows and Linux remain unverified. The notarized receipt describes an earlier combined candidate exercised with a deterministic provider.
