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

- No real Gemini CLI executable is installed on this machine. Gemini discovery
  and a real Gemini prompt were not verified in the native UI.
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
