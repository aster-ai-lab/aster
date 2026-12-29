# Aster Desktop Bombadil and agent-desktop outcome

Date 2026-12-29

Product Aster Desktop

Host macOS arm64 with the pure-K Desktop Host

## Scope

This evidence records the current checkout after reconnecting the built-in
harness picker to the K Desktop Host. The native UI checks use `agent-desktop`
semantic accessibility actions. They leave the operating-system window
unfocused and do not inject mouse or clipboard input.

## Checks that passed

- `python3.12 scripts/kact/bombadil.py --doctor` resolved Bombadil v0.9.0.
- `just desktop-shared-check` reported 95 shared sources, 0 updates, and both
  product identities verified.
- Frozen pnpm installs passed in both desktop submodules after synchronizing
  the three dependencies already declared by each `package.json`.
- The Bombadil fixture matrix passed 4/4 fresh runs. Aster Desktop passed 2/2
  runs and ToWork passed 2/2 runs. Every run reached `ready`, `menu`, `first`,
  `second`, `workspace`, `file_preview`, `reload`, `restored`, and `resize`.
  Aster Desktop runs recorded 2,036 states and 1,005 actions, then 2,020
  states and 991 actions.
- `python3.12 scripts/kact/desktop_host.py smoke` passed after rebuilding the
  K host.
- The current Aster Desktop bundle and the current ToWork bundle contain the
  same K host SHA-256
  `744d67f769d4482957a495d6902a9815762001a8b59f52a40a856246bc9ca035`.
- The rebuilt Aster Desktop bundle launched through `agent-desktop launch
  ai.aster.client.dev --no-attach`. `list-windows` reported
  `is_focused:false` throughout the checks.
- The native agent picker displayed Aster, Claude Code, Codex, and Devin.
  Claude Code was selected in a fresh session, received `Reply exactly OK`,
  and completed with an accessibility-tree reply of `OK`. Codex was selected
  in a second fresh session and completed the same prompt with `OK`.
- The picker and composer actions used semantic `click`, `focus`, and
  `set-value` calls only. No headed mode, cursor movement, or clipboard action
  was used.
- A second `agent-desktop` trace audited the Aster Desktop navigation surfaces
  without taking window focus. Skills and connectors exposed their market and
  installed filters. Scheduled tasks opened the manual-create form and its
  cancel path. The project filter exposed all advertised session and source
  filters. The sidebar collapsed and expanded successfully.
- The same trace opened spirit management and the new-spirit form, then closed
  both without saving. It exercised all four quick actions and verified the
  resulting composer text. The composer add menu exposed file/image upload and
  slash commands. Slash commands displayed the built-in command list and MCP
  connector entry.
- Aster, Claude Code, and Codex discovery and prompt round trips were run from
  fresh native sessions. Each semantic run kept `list-windows` at
  `is_focused:false`. The current debug process used 106,352 KiB RSS for the
  Aster process at an idle sample. This is an observation, not a release
  performance gate.

## Build repair included in this verification

- The desktop package manifests already listed `@tanstack/react-virtual`,
  `@xterm/addon-search`, and `@xterm/addon-web-links`, while both tracked lock
  files were stale. Both lock files were regenerated and frozen installs now
  pass.
- The extracted DeskDive companion could be discovered as a child of the root
  Cargo workspace when the quality runner used its repository-local temporary
  directory. The root generator and ToWork generator now mark the extracted
  manifest as a standalone Cargo workspace. Both native bundles and both
  DeskDive release builds completed after this repair.

## Explicitly not claimed

- The earlier statement that Gemini CLI was absent is superseded by the native
  release follow-up below. Gemini CLI 0.74.1 is installed and its discovery,
  ACP startup, dispatch, and explicit missing-credential error path were
  verified. A real Gemini model response remains unavailable without a
  configured credential.
- The old Bombadil macOS AX driver was attempted with the release K pair. Its
  ToWork idle case stopped when the helper returned status 2 while injecting a
  repeated input sequence. This is recorded as an auxiliary input-environment
  limitation. It is not counted as an Aster Desktop agent-desktop failure.
- Headless Bombadil browser results are not native Tauri GUI results.
- Windows and Linux native GUI behavior, notarization, and a multi-platform
  release matrix were not verified in this run.
- The checks cover Aster, Claude Code, and Codex end to end on this machine.
  They do not establish a full runtime pass for every advertised harness ID or
  100 percent product-feature coverage.
- The semantic audit did not submit a scheduled task, save a spirit, upload a
  file, or execute a slash command. Those paths were opened and their forms or
  menus were inspected, then cancelled to avoid changing the test profile.
- The native audit is macOS-only in this run. It does not certify every
  acceptance item in `apps/desktop/docs/ACCEPTANCE.md`, including remote
  pairing, voice capture, real file attachments, account state, and every
  provider-specific permission or failure path.

## Follow-up after the K Host harness repair

The current checkout was rebuilt after the original audit. The following
results supersede the earlier Codex round-trip line for the current binary.

- `cargo fmt --all -- --check` passed.
- The focused `aster-core` MCP PATH regression test passed, and
  `cargo check --offline -p aster-core --lib` passed. `cargo build --locked
  -p aster-acp --bin aster-acp` passed.
- `pnpm --dir apps/desktop/apps/web build` passed. The native macOS build
  `ASTER_LOCAL_ACP="$PWD/../../target/debug/aster-acp" bash scripts/dev-macos.sh
  --build-only` passed after rebuilding the renderer, K Desktop Host, DeskDive,
  and the ad-hoc signed `Aster Dev.app`.
- `agent-desktop list-windows --app 'Aster Dev'` reported one visible window
  with `is_focused:false` after the final launch. The native WebView loaded the
  current renderer. The picker showed Aster, Claude Code, Codex, and Devin.
- Claude Code was launched through the current native UI with the prompt `OK`
  and returned `Hi! What would you like to work on?` in the WebView.
- The current K Codex bridge now retains the `turn/start` turn ID and includes
  it in `turn/interrupt`. If Codex does not return a turn ID within 30 seconds,
  the bridge reports a bounded startup error instead of leaving an unbounded
  running session.
- A direct stdio and socketpair protocol smoke against the installed Codex
  `0.180.0` app-server completed initialize, thread/start, and a one-word turn.
  The same current Host launch remained in the local Codex plugin-manifest
  open path on this machine, so the current native Codex UI round trip is
  recorded as blocked by that environment-specific behavior rather than
  counted as passed.

The final Aster Desktop process was left running for continued manual use.

### Harness discovery and startup follow-up

This follow-up rebuilt the K Desktop Host and the Aster Dev bundle from the
current checkout. The host was started with a deliberately reduced
`PATH=/usr/bin:/bin` to model a Finder-launched GUI. Harness discovery now
augments that PATH with the user npm, Bun, Cargo and local bin directories,
Homebrew directories on macOS, and the corresponding user and Node locations
on Windows. The host smoke reported `installed: true` for Claude Code at
`~/.local/bin/claude`, Codex at `/opt/homebrew/bin/codex`, and Gemini CLI at
`~/.local/bin/gemini`.

Gemini CLI 0.74.1 was installed from the public npm package
`@google/gemini-cli@0.74.1`. Its standalone `--acp` process completed ACP
`initialize` with protocol version 1 and returned its authentication methods.
The K Host native Aster window displayed Aster, Claude Code, Codex, Gemini CLI,
and Devin in the agent picker. Claude Code, Codex, and Gemini CLI were each
selected through semantic `agent-desktop` actions, and the composer placeholder
changed to the selected harness. No prompt was sent through Gemini, so no real
Gemini model response is claimed.

The updated K Host build passed `python3.12 scripts/kact/desktop_host.py build`
and the reduced-PATH `smoke` run. The native window was a real Tauri WebView,
was observed with `is_focused:false` during the semantic checks, and remains
available for manual use.

### Current limitations

- The native roundtrip recheck below supersedes the earlier Gemini statement.
  Gemini request dispatch and the missing-credential error path passed, while
  a real Gemini model response remains unavailable without a configured key.
- A native Tauri GUI result is not inferred from Bombadil or other headless
  Chromium results.
- The follow-up did not verify signing and notarization of a release archive,
  Windows or Linux native runtime behavior, or 100 percent product-feature
  coverage.

### Native Tauri harness roundtrip recheck

A second native pass used the rebuilt `Aster Dev.app` and the current K Desktop
Host on macOS. All interaction was performed with `agent-desktop` semantic
operations. The field was first given accessibility focus and then assigned a
value through the accessibility API. This did not activate the application
window. `agent-desktop list-windows --app 'Aster Dev'` continued to report the
main window with `is_focused:false` after selection, text entry, and send.

- Claude Code 2.1.358 was selected in the native agent picker. The prompt
  `Reply exactly OK` was sent from the native composer. The K Host thread
  reached `idle`, and `threads.items` returned the user item, an agent message
  with text `OK`, and `turn_end` with `stopReason:end_turn`.
- Codex 0.180.0 was selected in the native agent picker. The same prompt was
  sent from the native composer. The K Host thread reached `idle`, and
  `threads.items` returned the user item, an agent message with text `OK`, and
  `turn_end` with `stopReason:end_turn`.
- Gemini CLI 0.74.1 was selected in the native agent picker. The prompt was
  submitted and the thread reached an error end. The K Host event and stored
  item reported `Gemini API key is missing or not configured.` This proves
  native discovery, spawn, ACP initialization, request dispatch, and visible
  failure propagation. No Gemini model response is claimed because this
  machine has no configured Gemini credential.

The temporary Codex wrapper used for a separate protocol diagnostic was
removed from the running test process after the check. No credentials or agent
stores were modified.

### Native release Aster.app harness roundtrip

The current checkout's release bundle was rebuilt with the local KOffice root,
then launched as its native arm64 Tauri executable from the signed
`target/release/bundle/macos/Aster.app`. The launch used `--new-instance` so it
could run beside the already-running Aster Dev process without sharing the
single-instance socket. The release process created its bundled K Desktop Host
and ACP children, and `agent-desktop list-windows` reported a visible native
window for the release PID. All UI interaction below used semantic
`agent-desktop` actions without headed mode, raw mouse input, or clipboard
access.

- The native picker displayed Aster, Claude Code, Codex, Gemini CLI, and Devin.
- Claude Code was selected and `Reply exactly OK` was sent from the native
  composer. The WebView displayed `OK`. The host thread ended idle with an
  agent message `OK` and `turn_end` `end_turn`.
- Codex was selected in a fresh native session and the same prompt returned
  `OK`. The host thread ended idle with the same successful item sequence.
- Gemini CLI was selected in a fresh native session and the prompt was
  dispatched. The thread ended with the visible host error
  `Gemini API key is missing or not configured.` This validates discovery,
  startup, ACP dispatch, and failure propagation. No Gemini model response is
  claimed because this machine has no configured Gemini credential.

The release bundle's native K Host WebSocket also returned `app.hello` with
`core: "k"`, product `Aster`, built-in harness IDs including `claude`, `codex`,
and `gemini`, and `agents.list` records with installed paths for all three.
The release roundtrip confirms native Tauri WebView behavior for the current
Aster Desktop package. It does not certify LaunchServices startup without the
explicit side-by-side argument, other platforms, notarization, or complete
product-feature coverage.

### Native Desktop feature-surface and reduced-PATH follow-up

The current signed Aster release window remained visible and accessible while
the native WebView was driven only with semantic `agent-desktop` operations.
The following surfaces opened successfully and were returned to their prior
state without saving test data.

- Settings navigation opened General, Threads, Appearance, Notifications,
  Keyboard, Agents, Models, Voice, Remote access, Storage, and About.
- The language selector changed to English and then back to System. Storage's
  folder chooser opened twice and was cancelled. The project folder chooser,
  spirit editor, custom connector form, connector JSON import form, and manual
  scheduled-task form each opened and were cancelled.
- Skills and Connectors exposed their market, installed, search, and category
  controls. The connector form exposed both HTTP and stdio modes. The skills
  category switch and the project/session filter switch changed state and were
  restored.
- A fresh native session selected Claude Code and Codex and returned `OK` for
  `Reply exactly OK`. A fresh Gemini CLI session dispatched the prompt and
  surfaced `Gemini API key is missing or not configured.` as the terminal
  failure. No physical input path was used, and the semantic actions did not
  request window focus.

The K Host was also started directly with `PATH=/usr/bin:/bin`, the same
minimal environment that commonly affects Finder-launched apps. The resulting
`agents.list` response still reported installed entries for Claude Code at
`/Users/roylin/.local/bin/claude`, Codex at `/opt/homebrew/bin/codex`, Gemini
CLI at `/Users/roylin/.local/bin/gemini`, and Devin at its application bundle
path. The response came from the current release host and `core: "k"`.
This is a focused discovery and child-environment regression check. It does
not prove that every optional harness is installed or authenticated on this
machine.

### Verification after the native audit

- `pnpm --dir apps/desktop/apps/web typecheck` passed.
- `pnpm --dir apps/desktop/apps/web check:i18n` passed with 1,511 keys across
  the eight tracked locales.
- `pnpm --dir apps/desktop/apps/web build` passed with Vite 8.3.8.
- `pnpm --dir apps/desktop/apps/web test --run` passed 44 test files and 254
  tests.
- `python3.12 scripts/kact/desktop_host.py smoke` rebuilt the current K Host
  and completed successfully.

### K Host storage RPC and Quick Chat routing follow-up

The native release Storage page previously opened the macOS folder chooser, but
submitting a selected folder returned `Unknown RPC method`. The missing K Host
methods were added and the Aster Quick Chat runtime now uses the configured
folder for session creation, listing, resume and cleanup. The choice is kept in
the host-owned `desktop-storage.json` record under the main data directory.

- `storage.status` now reports the configured data, Quick Chat and voice paths.
- `storage.set` accepts only an absolute existing or newly created empty folder,
  rejects the main data directory, persists the canonical path, and broadcasts
  `storage.updated`.
- `storage.clearDiagnostics` removes the host-owned `logs` directory when it is
  present and returns the refreshed status.
- `python3.12 scripts/kact/desktop_host.py smoke` passed after these changes.
  The smoke created a custom Quick Chat folder, started an Aster session, found
  its `sessions/*/*/session.json` under that folder, deleted it, set and reset a
  separate voice folder, and removed both temporary folders.
- `just desktop-shared-check` passed with 95 shared sources and 0 updates.
- `cargo fmt --all -- --check` passed.
- The current release rebuild used
  `ASTER_KOFFICE_ROOT=/Volumes/GXF-Q-8T/kense/koffice bash scripts/build-desktop-macos.sh`.
  It built the arm64 K pair and Aster.app, verified 2 web plus 7 KOffice
  resources, and produced a 103.44 MiB bundle.
- `codesign --verify --deep --strict` passed for the rebuilt bundle.

The current release WebView was also driven with agent-desktop semantic
operations. Settings → Storage opened, both “更改…” controls were exposed, and
the macOS native folder chooser opened after clicking Quick Chats → “更改…”.
The later AXPress for the native “New Folder” action returned an uncertain
effect, so a complete native folder-selection and reset round trip is not
claimed from this pass. The deterministic K Host smoke above is the acceptance
evidence for applying and persisting the custom path.

The rebuild skipped notarization because this environment has no configured
Apple notarization credentials. This bundle is therefore locally signed and
verified on disk, with notarization still outstanding.

### Native Storage custom-path round trip follow-up

A second pass used the signed release Aster window and semantic `agent-desktop`
actions only. The Quick Chats folder chooser selected an empty folder on the
mounted workspace volume. The UI then exposed **改回默认文件夹**, and the K Host
`storage.status` response reported that folder as `quickChats.path` with
`custom: true`. The reset control was activated and a fresh `storage.status`
response returned the main Aster data directory with `custom: false`. The
probe folder was removed after the reset.

The same pass used the native Aster preset composer to start a real Quick Chat.
The K Host created a live `aster:` thread and streamed several tool calls, but
this local ACP run ended in an error state before a final assistant message.
This is recorded as a failed live-model attempt and is not claimed as a
successful Aster model round trip. The deterministic K Host storage smoke and
the previously recorded Claude and Codex native `OK` round trips remain the
passing evidence for storage routing and external harness startup.

### Native Aster read-tool compatibility follow-up

The failed native read attempt exposed a narrow compatibility issue in the
shared K read entry point. A model call that used `file_path` also supplied the
optional `files: []` field. The empty batch field was treated as a batch request
and rejected, after which the model recovered through Bash. The reader now
enters batch mode only for a non-empty `files` array. A regression test covers
the mixed shape and the existing batch validation remains unchanged.

- `k test k/tests/read_page_test.k --filter single_read --offline --build`
  passed.
- `k test k/tests/read_page_test.k --offline --build` passed 8/8.
- The release bundle was rebuilt with
  `ASTER_KOFFICE_ROOT=/Volumes/GXF-Q-8T/kense/koffice bash scripts/build-desktop-macos.sh`.
  The build produced the 103.44 MiB arm64 Aster.app and verified 2 web plus 7
  KOffice resources.
- In a newly launched native release window, the prompt
  `读取根目录 AGENTS.md 的第一行，然后只回复这一行` produced a completed
  `read` tool call with `file_path` plus `files: []`, followed by the assistant
  response `# Aster` and `turn_end` `end_turn`. The native host thread was idle
  afterward.

The earlier long project-exploration attempt still reached the provider's
32,000-token output ceiling without a terminal stream event. That external
model-output limit remains a recorded limitation. This follow-up verifies the
fixed tool-routing path and a bounded native Aster interaction.

### Native Aster KOffice WebView follow-up

A fresh release Aster window was driven with semantic `agent-desktop` actions.
The project chooser added and selected the ignored probe project
`target/native-office-probe`. A real Aster thread opened the task workspace,
selected `Report.docx`, and rendered the document in the right-hand native
workspace pane. The screenshot showed the three expected paragraphs, including
`KOffice Document Sample 1`, `中文段落与排版测试 #1`, and `Second paragraph for parity.`
This confirms native Tauri WebView preview rendering for a DOCX file.

The same release host was exercised through its authenticated K Desktop Host
session against that document. `koffice.open` returned a DOCX session with three
paragraphs, `koffice.execute` added a paragraph, `koffice.undo` restored the
original three paragraphs, `koffice.redo` restored the edit, `koffice.query`
reported one match, and `koffice.save` persisted the edited artifact. The probe
file was restored from the KOffice fixture after the round trip. The host and
Aster process stayed alive during this direct host check.

The native UI edit path remains unresolved. Clicking the visible `编辑` action
on the DOCX preview caused the Aster WebView to become a blank page. A second
fresh release run reproduced a blank native WebView after opening the task
workspace. The Aster process and K Desktop Host stayed alive, while the
`agent-desktop` accessibility snapshot contained only the root WebArea and no
application controls. This is recorded as a native WebView limitation and is
not claimed as a passed OfficeEditor edit, undo, redo, or save GUI test. The
headless Playwright OfficeEditor suite and the direct K Host round trip remain
separate evidence.

### Native harness reconnection follow-up

The current release Aster window and its authenticated K Desktop Host were
used for another harness pass.

- The native agent picker exposed Aster, Claude Code, Codex, Gemini CLI and
  Devin. Claude Code and Codex were selected from the native picker and each
  completed a `Reply exactly OK` thread. Their finished messages and `OK`
  content were visible in the native Aster conversation view.
- A Gemini CLI thread was started through the same host session. The host
  recorded the concrete error `Gemini API key is missing or not configured.`
  The native Aster view showed the corresponding failed turn as an interrupted
  conversation with an error-ending state. No Gemini success is claimed.
- The native picker and host discovery paths therefore work for the installed
  harnesses. Gemini authentication remains a machine configuration gap.
