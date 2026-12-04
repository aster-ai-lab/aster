# Studio 0.2.5 macOS main candidate

The macOS ARM64 DMG and updater ZIP were built from parent commit `cd7238f0e220a741ad807954cf27a05128108006` and Studio commit `93fda1c8b8cb99af72f8e0c0a1073c2e609ae94c` on macOS 27.2.1 (26B131). Apple accepted the application and installer for notarization. Both notarization tickets were stapled and validated. Gatekeeper accepted the application. A read-only DMG mount matched the ZIP for eight key signed files including the host, renderer entry, document manifest, PDFium, Office, ACP and OCR. The receipt records both archive digests and the file digests. [Candidate receipts](acceptance.json)

The ZIP contained all 19 required document files. Its PDFium read the ten expected characters from the fixture PDF, and its Office companion read the marker in the generated weekly report. A fresh application profile reached the workbench. A separate replay ran the published 0.2.2 updater source against the candidate manifest and replaced an isolated copy. Launching that copy also reached the workbench. Both runs sampled zero installation prompts and found zero downloaded AIX archives. Office and OCR registered from signed bundle contents.

The synthetic weekly report had readable text in the visual capture 708.49 ms after the open action. The first Accessibility snapshot containing the marker arrived at 1,543.77 ms. All eight scroll bursts yielded 1,440 window samples. The median changing samples per second before and after opening were 47.025 and 47.78 upward, and 47.155 and 46.005 downward.

The first-send replay sampled 42 frames through the user-message snapshot. It found zero whole-window white frames and zero sampled chat frames without content. The initial attempt stopped before submitting when the Send control was absent from one snapshot after capture started. The successful retry waited for the same enabled control and sent one request through the native Agent path.

The installed provider settings showed xAI and 魔搭社区. A loopback upstream returned HTTP 422. The dialog displayed the redacted reason and loaded the catalog on retry. In a separate source-built native fault-injection run, the provider ACL hash and form stayed intact when the local write failed. Retrying saved one provider and preserved both endpoints after a native reload.

The daily scheduler confirmation saved 20:39 JST as 11:39 UTC. The task appeared in Automation without a renderer reload. The one-shot case prepared an unsent recovery draft after the initial confirmation produced no save, then saved exactly one task after a new confirmed turn. Its scheduler executed the task once, stored the expected reply and left the task disabled. A loopback ACP wire recheck with the exact image from issue #364 preserved the original bytes and sent `image/webp`.

The one-minute cron and interval cases each completed before pausing, then completed again on resume. The paused detail stayed paused after reopening. Detail, list and MCP records all omitted the next run while paused. Opening finished history showed zero recovery notices across 138 sampled frames with the provider enabled. The disabled-provider control showed the expected recovery notice in 57 of 69 frames and retained the earlier reply. The reused interval session retained both scheduled replies in the same session and saved a manual follow-up there. The initial reuse replay stopped at the manual follow-up because its input helper was missing from the fixture directory. With the existing helper in place, the full replay passed. [Pause details](https://github.com/aster-ai-lab/aster/issues/357) · [Scheduled history](https://github.com/aster-ai-lab/aster/issues/358)

For #336, the exact arithmetic reply quoted in the issue displayed one equation with the boxed result. A constructed Viète reply displayed three inline formulas and one display equation. The rendered window and native Accessibility nodes agreed. Both fixture replies were saved by the normal Agent send path. [Reported delimiters](https://github.com/aster-ai-lab/aster/issues/336)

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

The upgrade replay compared the published 0.2.2 ZIP with the recorded stable-channel digest and verified the installed 0.2.5 bundle and the previous signed bundle. The user-facing update channel remains at 0.2.2 during the local candidate test.

## Explicitly not claimed

Public-channel publication and download replay, Windows signing and native shortcut acceptance, the original #347 document, the historical #336 conversation and B13 logs, and same-input live GLM performance remain pending. Scroll measurements count sampled content changes. Display states between samples and the compositor frame rate remain unmeasured.
