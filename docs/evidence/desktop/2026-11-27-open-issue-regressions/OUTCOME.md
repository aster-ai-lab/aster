# Desktop issue regression evidence — 2026-11-27

## Scope and build

Covers the desktop issues #324–#328 and #335 from `aster-ai-lab/aster`. The issue numbers were rechecked against GitHub; in particular #335 is drag/drop and #328 is `office_file` schema compatibility.

Build from this checkout:

```sh
cd apps/studio
node scripts/e2e-fresh-build.mjs --build
node scripts/e2e-fresh-build.mjs --verify
```

The script ran `just build-studio aster` and an `rsbuild build`. Verified native SHA-256 `f2184f23344e5181cf14e2e300d0c258bcc4389c893cae7b06610a4a7db669cb`; renderer entry SHA-256 `949162ce1b2ac49eadb4d3032b86513996d86c2f91f9531feee842bb44ed27ce`. See `e2e-build-stamp.json`.

The isolated GUI used `ASTER_STUDIO_INSTANCE=e2e`, a temporary HOME/state directory, the staged launcher and a preview of that exact dist. The earlier direct launch failed because the preview was not running; after the fixture plugin submodule was initialized and the preview started, the actual application window loaded. Those invalid attempts are not counted as scenario passes.

## Actual GUI and upstream results

- **#324:** the fresh profile reached the work composer without the previous three-permission first-run dialog. Only the separate runtime-components-ready dialog appeared and was dismissed. The application did not request screen recording, microphone or accessibility during component setup.
- **#325:** the actual model-service list exposed buttons named `xAI` and `魔搭社区`; English translations are `xAI` and `ModelScope`.
- **#326:** entering `notaurl` kept the custom-provider dialog open and showed `请输入有效的 HTTP 或 HTTPS 地址`. Valid OpenAI and Anthropic loopback endpoints then saved successfully. Both `endpointConfigs` survived an application restart. The provider was enabled after the fixture implemented the correct Anthropic response shape. A renderer test also checks that submit failures retain the underlying error detail in the toast.
- **#327:** syncing the loopback `/models` response persisted `contextWindow = 200000`, text/image modalities, `function-call`, and `low/high/max`. The reopened model editor showed Tools and Max selected. The generated ACP ACL contained `reasoning_control = { mode = "effort", levels = ["low", "high", "max"] }`.
- **#327/#328:** a real task sent through that model produced `stream=true`, `reasoningEffort=max`, `toolsCount=37`, `hasOfficeFile=true`, and `arrayTypePaths=[]` at the loopback upstream. The renderer displayed `E2E-UPSTREAM-OK`; see `upstream-findings.jsonl` and `successful-task-ax.json`. The evidence fixture records no request body, prompt, API key or authorization header.
- **#335:** physical synthetic Finder drags delivered temporary PNG, HTML and Markdown files to non-input Aster coordinates. `agent-desktop` reported the pointer delivery as unverified, so each result was established by subsequent observation, not by the drag exit status. After all three drops, the Aster window title, task composer and Settings entry remained; the HTML navigation marker and Markdown body did not appear.

Commands used for the upstream fixture:

```sh
node apps/studio/tests/e2e/provider-metadata-upstream.mjs 18433 <isolated-temp>/upstream-findings.jsonl
# agent-desktop semantic snapshot/find/click/type actions; --headed only for physical drag and keyboard input
```

All owned GUI, preview and upstream processes were stopped after evidence capture.

## Automated checks

- `just build` — passed.
- `cargo test --locked -p aster-studio --lib agent_plane::launcher::tests` — **24 passed**.
- `cargo test --locked -p aster-studio --lib providers::local_tenant_tests` — **11 passed, 1 ignored**.
- Focused Studio Vitest command covering the changed renderer/schema files — **123 passed, 1 failed**. The remaining failure is `keeps the Aster build on managed admission even if runtime branding says aster`: a request reaches `/api/providers/openai`; the changed multi-endpoint/reasoning paths do not implement that admission check. This is not reported as green.
- `npm exec --offline --yes --package=pnpm@12.6.0 -- just studio-contracts` — **183 passed**. The first attempt did not start tests because `pnpm` was absent from PATH.
- `cd apps/studio && npm exec --offline --yes pnpm@12.6.0 -- i18n:check` — **25268 translations passed**.
- `cargo clippy --locked -p aster-studio --all-targets --no-deps` — exit 0 with existing warnings.
- Root and `apps/studio` `git diff --check` — passed.
- Studio `typecheck:web` was run and failed on numerous existing unrelated modules. The newly introduced `ReasoningEffortOption` mismatch was fixed to the native `ReasoningEffort` type and its tests rerun; the full typecheck is not claimed.
- A full `cargo test --locked -p aster-studio --lib` exceeded the 3600-second command deadline and was terminated. Its partial log includes unrelated long-running visual/model tests; no full-suite pass is claimed.

## Explicitly not claimed

- No Windows host or PowerShell runtime was available. `scripts/verify-studio-windows.ps1` was not executed against a Windows installer; the Windows tenant/package fix is only covered by the checks recorded in `docs/evidence/desktop/2026-11-27-windows-tenant-installer/`.
- No real third-party provider or gateway was contacted. The 37-tool request and schema check are loopback fixtures, not proof against every provider's validator.
- Feature-triggered macOS permission prompts were not exercised with real microphone, screen recording or computer-use actions. The verified #324 behavior is that first launch no longer presents the consolidated permission gate.
- The end-to-end run switched the **provider-level** default to OpenAI before starting the final task. Model-level `endpointTypes` selection did not change the already-created ACP provider family in an earlier attempt; cross-protocol model-level dispatch is not claimed by this evidence.
- #331's independent-process-group behavior is documented, not expanded into a new process-cleanup capability.
- No commit, push, Studio submodule landing or parent gitlink bump was performed.
