# Studio 0.2.5 macOS main candidate

The macOS ARM64 DMG and updater ZIP were built from parent commit `cd7238f0e220a741ad807954cf27a05128108006` and Studio commit `93fda1c8b8cb99af72f8e0c0a1073c2e609ae94c` on macOS 27.2.1 (26B131). Apple accepted the application and installer for notarization. Both notarization tickets were stapled and validated. Gatekeeper accepted the application. A read-only DMG mount matched the ZIP for eight key signed files including the host, renderer entry, document manifest, PDFium, Office, ACP and OCR. The receipt records both archive digests and the file digests. [Candidate receipts](acceptance.json)

The ZIP contained all 19 required document files. Its PDFium read the ten expected characters from the fixture PDF, and its Office companion read the marker in the generated weekly report. A fresh application profile reached the workbench. A separate replay ran the published 0.2.2 updater source against the candidate manifest and replaced an isolated copy. Launching that copy also reached the workbench. Both runs sampled zero installation prompts and found zero downloaded AIX archives. Office and OCR registered from signed bundle contents.

The same notarized DMG was mounted read-only and its application copied into an isolated system-volume directory. Gatekeeper accepted that copy. LaunchServices opened it with a fresh application profile. The first snapshot showing the workbench composer arrived 4.73 seconds after the open request. Five startup snapshots showed zero component-install prompts and zero consolidated macOS permission prompts. The test found zero downloaded AIX archives. Office and OCR registered from the signed bundle. The copied Office and PDFium binaries read the DOCX marker and the ten expected PDF characters.

The synthetic weekly report had readable text in the visual capture 708.49 ms after the open action. The first Accessibility snapshot containing the marker arrived at 1,543.77 ms. All eight scroll bursts yielded 1,440 window samples. The median changing samples per second before and after opening were 47.025 and 47.78 upward, and 47.155 and 46.005 downward.

For #347, a paired native replay opened the same generated report in the public 0.2.3 app and the signed DMG copy on a 60 Hz display. The first frame with readable report text arrived 2,506.00 ms after the physical double-click in 0.2.3 and 557.81 ms in the 0.2.5 candidate. The first Accessibility marker arrived at 10,621.25 ms and 1,476.65 ms, respectively. ScreenCaptureKit reported 2,003 complete window frames for the public run and 1,452 for the candidate run. In the candidate, the median rate of chat-region changes dropped from 38.61 to 33.12 per second upward and from 38.07 to 34.36 downward after opening the preview. The longest gap between visible chat changes rose from 49.93 ms to 50.66 ms. [Word preview report](https://github.com/aster-ai-lab/aster/issues/347) · [Window-server display timestamps](https://developer.apple.com/documentation/screencapturekit/scstreamframeinfo/displaytime)

Two additional signed-candidate runs exercised the scroll path. The first used the same workspace pane for the file list, plain text, and Word. The maximum gaps between changes in the chat region were 50.31, 50.10, and 49.39 ms, respectively, across 12 guarded bursts. The median rates for plain text and Word were 33.23 and 34.14 changes per second upward, and 35.59 and 33.06 downward. The directional results leave the source of the remaining variation unconfirmed.

The second run loaded the same DOCX inline in chat and in the workspace pane. Three window images showed the report marker and body in both panes. The workspace preview was first readable at 396.26 ms. Across eight guarded bursts, the largest chat-region update gap was 50.26 ms with the inline preview alone and 50.47 ms with both previews. The median rates declined from 38.02 to 36.73 changes per second upward and from 33.98 to 30.95 downward after opening the workspace pane. This run measured scrolling without deep Accessibility snapshots. An earlier run reached the visible Word pane but timed out while requesting the full Accessibility tree.

For #324, two Accessibility snapshots of the signed application in a fresh profile showed the workbench composer without the consolidated macOS permission dialog. Native on-demand checks are recorded with the source-built microphone, screen capture and Accessibility tests. [On-demand permission receipts](../2026-12-04-feature-permissions/OUTCOME.md)

The public macOS ARM64 0.2.3 DMG matched the GitHub Release digest. In a fresh profile seeded with the previously verified signed registry snapshot at timestamp version 39, the installed application showed the component preparation and completion dialogs and the consolidated permission dialog. The visible Model Services list showed `外部对话` for xAI and `模型社区` for ModelScope. Both labels appeared in the same window capture. [Public macOS release](https://github.com/aster-ai-lab/aster/releases/tag/v0.2.3) · [Permissions report](https://github.com/aster-ai-lab/aster/issues/324) · [Provider naming report](https://github.com/aster-ai-lab/aster/issues/325)

The first-send replay sampled 42 frames through the user-message snapshot. It found zero whole-window white frames and zero sampled chat frames without content. The initial attempt stopped before submitting when the Send control was absent from one snapshot after capture started. The successful retry waited for the same enabled control and sent one request through the native Agent path.

The installed provider settings showed xAI and 魔搭社区. A loopback upstream returned HTTP 422. The dialog displayed the redacted reason and loaded the catalog on retry.

For #326, a separate replay opened the signed DMG copy with LaunchServices. It blocked the temporary provider ACL write in an isolated profile. The form kept the provider name and both endpoints, and displayed `无法访问模型服务配置。请检查配置目录的读写权限，然后重试。` The native response was HTTP 400 with `provider_store_unavailable`. The existing ACL hash stayed the same and the fixture saw zero upstream requests. Once the obstruction was removed, the same form saved one provider. The loopback received one model-list request and one successful model health check. The selected model and both endpoints persisted through a native store reload, and the pre-existing control provider was still present. [Provider save report](https://github.com/aster-ai-lab/aster/issues/326) · [Source-built write failure](../2026-12-04-provider-store-save/OUTCOME.md)

The daily scheduler confirmation saved 20:39 JST as 11:39 UTC. The task appeared in Automation without a renderer reload. The one-shot case prepared an unsent recovery draft after the initial confirmation produced no save, then saved exactly one task after a new confirmed turn. Its scheduler executed the task once, stored the expected reply and left the task disabled. A loopback ACP wire recheck with the exact image from issue #364 preserved the original bytes and sent `image/webp`.

For #356, two fresh-profile replays submitted confirmation of the same 20:39 JST daily task. In each run the loopback model ended the turn before issuing a creation call. Both native task lists remained empty. The public 0.2.3 app showed the form as submitted with no recovery action in six Accessibility samples. The installed 0.2.5 candidate displayed the missing-result explanation and `核对并继续` in all seven samples. [Confirmation report](https://github.com/aster-ai-lab/aster/issues/356)

The one-minute cron and interval cases each completed before pausing, then completed again on resume. The paused detail stayed paused after reopening. Detail, list and MCP records all omitted the next run while paused. Opening finished history showed zero recovery notices across 138 sampled frames with the provider enabled. The disabled-provider control showed the expected recovery notice in 57 of 69 frames and retained the earlier reply. The reused interval session retained both scheduled replies in the same session and saved a manual follow-up there. The initial reuse replay stopped at the manual follow-up because its input helper was missing from the fixture directory. With the existing helper in place, the full replay passed. [Pause details](https://github.com/aster-ai-lab/aster/issues/357) · [Scheduled history](https://github.com/aster-ai-lab/aster/issues/358)

For #336, the exact arithmetic reply quoted in the issue displayed one equation with the boxed result. A constructed Viète reply displayed three inline formulas and one display equation. The rendered window and native Accessibility nodes agreed. Both fixture replies were saved by the normal Agent send path. [Reported delimiters](https://github.com/aster-ai-lab/aster/issues/336)

For #335, native Finder drags dropped PNG, HTML and Markdown files on both the sidebar and the blank workbench. All six left the workbench and composer available and staged zero attachments. Dropping a Markdown file into the focused composer attached one item. A fresh, untouched composer also attached the file on the first drag. Both staged copies matched the fixture byte for byte. The replay checked the topmost window at the drop point before delivering each gesture. An earlier attempt produced no attachment before that ownership check was added. Its cause remains unconfirmed. [Finder drop report](https://github.com/aster-ai-lab/aster/issues/335)

For #327, the actual Settings onboarding fetched and saved the loopback chat model with tool calling, reasoning, a 200,000-token context, and text and image input. The model drawer exposed the `low`, `high`, and `max` options. Toggling `high` off and on persisted each change before the application was relaunched. The first native turn delivered `max`. Reopening the same isolated, persisted session preserved the first reply and its message ID. The model picker changed the effort to `low` and the follow-up stayed in the same session. Both streamed requests carried 38 tools and displayed their corresponding replies. The earlier follow-up attempt stopped at the picker after the test pointer missed the control. [Model sync report](https://github.com/aster-ai-lab/aster/issues/327)

## Build and replay

From the root workspace with Studio initialized, `just build-studio aster` built the native development host and companions before the headed tests. The release renderer and archive were rebuilt together on Node 24.12.0 and Rust 1.97.1. The package scripts generated the installer from the sealed application and verified the native companions inside it.

```sh
just build-studio aster
# Run from apps/studio with the local Developer ID identity and notarization profile.
ASTER_TENANT_SLUG=aster ASTER_DEFER_RUNTIME_COMPONENTS=0 \
  STUDIO_RENDERER_DIST=.studio/dist/issue-025-main-candidate pnpm package:host
ASTER_DMG_OUT="$CANDIDATE_DIR" pnpm package:dmg "$PACKAGED_APP"
# Reopen the final artifact from the repository root.
python3.12 -B apps/studio/scripts/studio_delivery.py verify-archive "$UPDATER_ZIP" 0.2.5 aster
codesign --verify --deep --strict "$EXTRACTED_APP"
xcrun stapler validate "$EXTRACTED_APP"
spctl --assess --type execute --verbose=2 "$EXTRACTED_APP"
xcrun stapler validate "$DMG"
```

The native replays launched the extracted `Contents/MacOS/Studio` with its embedded renderer, using separate disposable profiles and deterministic loopback providers. For this run, `candidate` was `target/issue-scratch/studio-025-main-candidate.xGKLUB55` and `checkout` was the existing isolated checkout. The package and comparison scripts ran from the repository root.

```sh
bash "$candidate/verify-main-assets.sh" "$checkout" "$candidate"
bash "$candidate/verify-main-upgrade.sh" "$PWD" "$checkout" "$candidate" "$upgrade_run"
bash "$candidate/verify-main-gui.sh" "$PWD" "$checkout" "$candidate" "$ui_run"
bash "$candidate/verify-main-history.sh" "$PWD" "$checkout" "$candidate" "$history_run"
bash "$candidate/verify-main-math.sh" "$PWD" "$checkout" "$candidate" "$math_run"
bash "$candidate/retry-main-history-reuse.sh" "$PWD" "$checkout" "$candidate" "$reuse_run"
```

Finder acceptance rebuilt the native application with `CARGO_BUILD_JOBS=4 just build-studio aster`. The embedded renderer entry matched `.studio/dist/issue-025-main-candidate/windows/main/index.html` byte for byte. Both replays used the sealed application and fixture files. The run directories were `finder-main.gkaM5I7Q` and `finder-cold.0A7dLjpB` under `candidate`.

```sh
python3.12 -B "$finder_run/replay.py" "$finder_run" "$candidate/from-zip/Aster.app" \
  "$candidate/completed-main-candidate-acceptance.json" "$drop_fixture_files"
python3.12 -B "$untouched_run/replay.py" "$untouched_run" "$candidate/from-zip/Aster.app" \
  "$candidate/completed-main-candidate-acceptance.json" "$drop_fixture_files"
```

The packaged Settings replay used the native model editor and model picker with a loopback provider. Its verified run directory was `model-main.W9YeRSV9` under `candidate`.

```sh
python3.12 -B "$model_run/replay.py" "$model_run" "$candidate/from-zip/Aster.app" \
  "$candidate/completed-main-candidate-acceptance.json" "$candidate/docx-driver/guarded-input"
```

The continuation reused the first test's disposable profile and loopback endpoint. It ran from `model-followup.X1zeykgk` under `candidate` after the native rebuild and embedded renderer comparison.

```sh
python3.12 -B "$model_followup_run/resume.py" "$model_followup_run" "$candidate/from-zip/Aster.app" \
  "$candidate/completed-main-candidate-acceptance.json" "$candidate/docx-driver/guarded-input" "$model_run"
```

The DMG copy used the repository packager's system-volume mount convention. The first LaunchServices attempt could not create its redirected stdout file on the external volume. The system-volume run kept the copy, profile and logs in its own test directory.

```sh
hdiutil attach -readonly -nobrowse -noautoopen -mountpoint "$system_mount" "$candidate/Aster-0.2.5-macos-arm64.dmg"
ditto "$system_mount/Aster.app" "$dmg_run/Installed Applications/Aster.app"
hdiutil detach "$system_mount"
python3.12 -B apps/studio/scripts/studio_delivery.py verify-bundle "$dmg_run/Installed Applications/Aster.app" 0.2.5 aster
xcrun stapler validate "$dmg_run/Installed Applications/Aster.app"
spctl --assess --type execute --verbose=2 "$dmg_run/Installed Applications/Aster.app"
python3.12 -B "$dmg_run/launch-proof.py" "$candidate" "$dmg_run"
```

The 0.2.3 comparison selected the official DMG, executable and renderer by SHA-256. Its native replay opened Settings through the workbench and scrolled Model Services until both rows were visible. The run directory was `published-provider-brands.JxQYB4Hj` under `candidate`.

```sh
CARGO_BUILD_JOBS=4 just build-studio aster
python3.12 -B "$baseline_run/replay.py" "$baseline_run" "$published_app" "$published_dmg" "$registry_fixture"
```

The confirmation comparison used the exact public package and signed DMG copy. The fixtures ran under `/private/tmp/aster-published-356.sP5jrc1W`.

```sh
CARGO_BUILD_JOBS=4 just build-studio aster
python3.12 -B "$confirmation_run/confirm.py" "$confirmation_run/test" "$published_app" daily \
  "$published_dmg" "$baseline_run"
python3.12 -B "$confirmation_run/current-confirm.py" "$confirmation_run/current-test" \
  "$dmg_run/Installed Applications/Aster.app" daily "$DMG" \
  "$candidate/completed-main-candidate-acceptance.json"
```

The Word replay rebuilt the native host and verified the exact renderer and package hashes for each application. Capture ran at the display's native refresh rate and used ScreenCaptureKit display timestamps. Each run sent eight guarded 24-event scroll bursts. Each rate uses the burst duration plus 80 ms and counts reported frames whose conversation crop changed. The replay directory was `word-presented-frames.NJr4I3sq` under `candidate`.

```sh
zsh "$word_run/run-pair.sh" "$word_run"
python3.12 -B "$word_run/analyze-presented.py" "$word_run/official"
python3.12 -B "$word_run/analyze-presented.py" "$word_run/signed"
```

The plain-text control used `word-plain-text-control.vrtRHIyj`. The dual-preview run used `word-both-previews.oJL9twAT`. Both ran the same sealed DMG copy after a fresh native build on the same checkout.

```sh
CARGO_BUILD_JOBS=4 just build-studio aster
python3.12 -B "$control_run/replay.py" "$control_run/test" \
  "$dmg_run/Installed Applications/Aster.app" signed "$DMG" \
  "$candidate/completed-main-candidate-acceptance.json"
python3.12 -B "$control_run/analyze-presented.py" "$control_run/test"
xcrun swift "$dual_run/check-visible.swift" "$dual_run/test/opened.png" \
  "$dual_run/test/after-up-1.png" "$dual_run/test/after-up-2.png"
```

The provider store replay used `/private/tmp/aster-installed-provider.kzOekjx6` with private directories, a disposable profile and a loopback model catalog and health endpoint. It verified the exact DMG copy, Developer ID signature and stapled ticket before launch.

```sh
umask 077
just build-studio aster
TMPDIR="$provider_run" python3.12 -B "$provider_run/replay.py" "$provider_run" \
  "$dmg_run/Installed Applications/Aster.app" "$candidate/completed-main-candidate-acceptance.json"
```

The upgrade replay compared the published 0.2.2 ZIP with the recorded stable-channel digest and verified the installed 0.2.5 bundle and the previous signed bundle. The user-facing update channel remains at 0.2.2 during the local candidate test.

## Explicitly not claimed

Public-channel publication and download replay, Windows signing and native shortcut acceptance, the original #347 document, the historical #336 conversation and B13 logs, and same-input live GLM performance remain pending. The public 0.2.3 baseline used a previously verified signed registry snapshot. The provider store replay used a loopback service and an injected local write failure. The confirmation comparison used the same controlled loopback response and stopped at the recovery action. The Word comparison measures visible motion in the conversation region on one 60 Hz display. Physical scanout and display states between captured frames remain unmeasured.
