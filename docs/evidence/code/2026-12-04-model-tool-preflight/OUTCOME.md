# Model tool capability at first task send

A workbench draft checks the selected model's explicitly declared tool capability before creating a task. When tools are disabled, the notice keeps the draft and opens the selected provider's settings. Saving the model refreshes both its detail and the model list. When the user switches to a supported model, the first task waits for the selected binding before opening a session. [Studio PR 22](https://github.com/aster-ai-lab/studio/pull/22) · [Issue #327](https://github.com/aster-ai-lab/aster/issues/327)

## Results

Ninety provider, model-hook and model-picker tests, ten focused composer and settings cases, and 183 Studio contracts passed. The selected-model binding regression failed on the original Studio revision and passed on the branch. It held the binding response and observed zero task creation calls before releasing it. The locale check validated 25,304 entries.

A fresh macOS ARM64 source build reproduced HTTP 422 with an explicitly disabled tool capability and zero upstream requests. After the preflight change, one draft survived the blocked send. Switching models and selecting `max` created one session. The primary loopback request selected that model, included 37 tools and `reasoning_effort=max`, and received HTTP 200. A separate replay opened the model settings from the notice, enabled tool calling on the same model and sent the retained draft. Earlier settings runs confirmed that selected effort levels persisted across reload. [Native request and build receipts](native-receipts.json)

The full Agent Page run passed 84 cases. The same seven cases failed on the original revision, which passed 83 cases. The web typecheck found 311 existing diagnostics in both trees. Changed-file diagnostics matched by error code and message. Unchanged-file diagnostics matched by location and code. Scoped ESLint reported six warnings and zero errors. Oxlint reported the same React default-import warning on both trees. The staged whitespace check passed.

## Commands

```sh
cd apps/studio
./node_modules/.bin/vitest run --project renderer src/renderer/data/__tests__/studioLocalProviderPlane.test.ts \
  src/renderer/hooks/__tests__/useModel.test.ts src/renderer/pages/agents/__tests__/WorkbenchModelPicker.popup.test.tsx \
  src/renderer/pages/agents/__tests__/draftRuntimeCatalog.e2e.test.tsx --maxWorkers=3
./node_modules/.bin/vitest run --project renderer src/renderer/components/composer/variants/__tests__/AgentComposer.test.tsx \
  src/renderer/pages/agents/__tests__/AgentPage.test.tsx \
  src/renderer/pages/settings/ProviderSettings/ModelList/__tests__/ModelDrawer.test.tsx \
  -t 'opens the home draft model catalog|keeps the new task draft and links to its provider|sends the home draft with a skill token|keeps the home and existing session drafts|creates tasks in their project|groups sessions under their project|creates an unassigned home task|retains the selected project|capabilit|reasoning effort' --maxWorkers=3
./node_modules/.bin/vitest run --project renderer src/renderer/pages/agents/__tests__/AgentPage.test.tsx \
  -t 'waits for the selected model binding'
./node_modules/.bin/vitest run --project renderer src/renderer/pages/agents/__tests__/AgentPage.test.tsx
pnpm i18n:check
pnpm run typecheck:web
cd ../..
just studio-contracts
just studio-land-check
```

The earlier native replays built Studio and its matching production renderer with the fresh-build helper. The replays launched the staged Aster executable with each recorded renderer and a disposable profile against the loopback provider.

```sh
(
  cd apps/studio
  for probe in 327-tool-capability 327-enable-tools 327-catalog-effort 327-native-efforts; do
    export STUDIO_RENDERER_DIST=".studio/dist/issue-$probe" CARGO_BUILD_JOBS=4
    node scripts/e2e-fresh-build.mjs --build
    node scripts/e2e-fresh-build.mjs --verify
    python3 scripts/studio_product.py aster stage-launcher --target-dir ../../target/studio/aster
  done
)
```

## Explicitly not claimed

The native results used deterministic loopback providers. The reporter's upstream provider, public Desktop build and native behavior on Windows and Linux remain unverified.
