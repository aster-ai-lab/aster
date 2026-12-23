# Office collaboration in Aster Desktop and ToWork

Verified on 2026-12-23 from the desktop and work checkouts. Builds used macOS arm64, Darwin 27.2.0, Rust 1.97.1, Bun 1.4.4, pnpm 12.18.0, Node 26.13.1, Python 3.12 and Playwright. Windows ran on x64 build 22631 with WebView2 155.0.4283.62 in an isolated profile.

## Build and automated checks

The ACP companion was built from the root with `cargo build --locked -p aster-acp --bin aster-acp`. Both web builds ran TypeScript checks before Vite. Each application passed 234 tests in 41 files and verified 1,496 keys in eight locales. The shared package passed all 143 tests in 30 files with 835 assertions. Shared-source validation covered 69 files and both product identities. Its four Python tests passed.

```sh
(cd packages/office && bun run build && bun run test)
for app in desktop work; do
  (cd apps/$app && pnpm --dir apps/web build &&
   cargo build --locked -p aster-cli --all-features --bin aster-client &&
   pnpm --dir apps/web check:i18n && pnpm --dir apps/web test)
done
just desktop-shared-check
python3 -B tests/desktop_shared.py
git diff --check
git -C apps/desktop diff --check
git -C apps/work diff --check
```

Initial testing reproduced a truncated proposal when a Markdown replacement contained a fenced code block. The package and conversation parsers now retain it. The regression passed in both clients and the four-document readback included fenced Markdown. Initial browser probes also queried the floating toolbar and workspace header inside the editor pane. The driver now locates those controls at page scope.

## Runtime checks

The [production driver](../2026-12-23-e2e-office/office_e2e.py) starts a fresh local client with `serve --port 0` or port 19403 for WebView2. It uses an isolated project, real ACP, native Office tools, one-time approvals and a deterministic loopback model. The Windows browser connects via forwarded CDP port 19386 and reverse port 19403 to the macOS host. Run Windows scenarios serially.

```sh
export PLAYWRIGHT_BROWSERS_PATH="$PWD/target/k-dev/pw-browsers"
driver=docs/evidence/desktop/2026-12-23-e2e-office/office_e2e.py
for view in 0 1; do
  export OFFICE_WINDOWS_PREVIEW=$view OFFICE_WEBVIEW2=$view
  for app in desktop work; do
    export OFFICE_TEST_APP=$app
    for mode in selection document batch card; do
      chat=1; doc=0; batch=0
      case "$mode" in document) doc=1;; batch) batch=1;; card) chat=0;; esac
      OFFICE_CHAT_LINKS=$chat OFFICE_DOCUMENT=$doc OFFICE_BATCH=$batch \
        target/k-dev/web-driver/bin/python -B "$driver" || exit 1
    done
  done
done
```

Each run creates and reads XLSX, PPTX and DOCX files, checks delivery order and automatic XLSX editing, then exercises card or chat-link opening. Selection and document modes check the main composer handoff, explicit send, scope and suggestions. Batch mode checks DOCX plus PPTX with XLSX excluded, verifies both files stay unchanged until save and reads slide XML back. All modes switch tabs with unsaved manual input and verify saved Word XML. Both rebuilt Office harnesses also passed `node scripts/office/run.cjs workspace` including injected save failures.

See [delivery and download](../2026-12-23-office-delivery/OUTCOME.md), [16 selection and layout cases](../2026-12-23-selection-toolbar/OUTCOME.md), and [four-document review](../2026-12-23-office-batch/OUTCOME.md) for additional checks.

## Bounded formal verification

TLC 2.19 on JRE 21 checked the following finite models. Each search exhausted its queue with no error. Counts are summed per model. The workspace reducer test independently visits 17,877 states. DesktopOfficeContext models two documents, delivery eligibility, explicit preview and send, selection, cancellation, stale drafts and applying all selected changes together.

```sh
tools="$PWD/target/aster-formal-tools"
cd specs/tla
for m in DesktopOffice DesktopOfficeBatchDiscard DesktopOfficeBinaryRecovery DesktopOfficeContext DesktopOfficeDiscard DesktopOfficePictures DesktopOfficeRecovery DesktopOfficeReload DesktopOfficeRevise DesktopOfficeSelection DesktopOfficeTextSave DesktopWorkspace; do
  "$tools/temurin/Contents/Home/bin/java" -Xmx880m -XX:ActiveProcessorCount=3 \
    -cp "$tools/tla2tools-1.7.4.jar" tlc2.TLC -workers 2 -metadir "$(mktemp -d)" \
    -config "$m.cfg" "$m.tla" || exit 1
done
```

| Model | Generated | Distinct |
| --- | ---: | ---: |
| DesktopOffice | 9,011,153 | 1,453,196 |
| DesktopOfficeBatchDiscard | 122 | 56 |
| DesktopOfficeBinaryRecovery | 2,437 | 306 |
| DesktopOfficeContext | 20,216 | 2,384 |
| DesktopOfficeDiscard | 717 | 302 |
| DesktopOfficePictures | 750 | 144 |
| DesktopOfficeRecovery | 1,879 | 225 |
| DesktopOfficeReload | 1,703 | 592 |
| DesktopOfficeRevise | 3,201 | 916 |
| DesktopOfficeSelection | 12,920 | 4,160 |
| DesktopOfficeTextSave | 508 | 144 |
| DesktopWorkspace | 1,333,022 | 17,877 |
| Total | 10,388,628 | 1,480,302 |
## Windows runtime and final counts

All 16 production flows passed, four per app in each of Chromium and Windows WebView2. Separately, both rebuilt Windows x64 clients served the current Vite Office harness using an isolated home and `ASTER_WEB_DIR`. The [cross-link and launch procedure](../2026-12-23-windows-cowriting/OUTCOME.md) used `cargo xwin rustc --locked --release --target x86_64-pc-windows-msvc -p aster-cli --all-features --bin aster-client -- -C link-arg=/NODEFAULTLIB:ucrt.lib` with static CRT flags. Missing linker debug symbols produced warnings. The isolated WinForms WebView2 host loaded the fixture with `workspace=windows`. Eight right-click, send, review, accept, save and reopen flows passed across DOCX, XLSX, PPTX and Markdown. Copied-back files passed [byte and XML verification](../2026-12-23-windows-cowriting/verify.py).

Both clients also passed four-document review and conflict checks on native Windows. The driver uses an isolated staging directory containing each app's matching fixtures and a private local URL file, plus a forwarded CDP endpoint. It fetches the Windows files after acceptance and after each save. The second proposal conflicted with a manual Word change. Word retained that text and all three other drafts remained clean. The temporary clients, test browser, remote profile, files and SSH tunnel were removed after testing.

```sh
# OFFICE_WINDOWS_DIR, OFFICE_SSH and OFFICE_BIND identify the isolated Windows fixture and SSH route.
for app in work desktop; do
  target/k-dev/web-driver/bin/python -B docs/evidence/desktop/2026-12-23-office-batch/batch.py "$app" "$stage"
  python3 docs/evidence/desktop/2026-12-23-windows-cowriting/verify.py "$stage/$app" "$stage/$app-workspace"
done
```

## Explicitly not claimed

No external provider, installed application, installer update, Linux runtime, Windows ARM64 or native macOS WebKit run was verified here. The production chat run used real ACP on macOS. Native Windows file operations used the Office fixture with synthetic agent responses. The checks cover editable text within proposal limits. They exclude unsupported layout, mixed formatting, protected cells and formula rewriting in whole-document mode. Saving is per file. The TLA+ results cover finite models and do not establish correctness of arbitrary runtime executions.
