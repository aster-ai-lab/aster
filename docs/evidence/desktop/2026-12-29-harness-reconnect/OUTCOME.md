# Harness reconnect outcome

Date: 2026-12-29
Product: Aster Desktop
Host: macOS arm64, pure K Desktop Host

## Change scope

- Added local harness discovery for the built-in agent set. Discovery uses the host `PATH`, explicit `ASTER_<ID>_BIN` or `<ID>_BIN` overrides, and documented macOS bundle fallbacks where applicable.
- Reconnected generic ACP harnesses to the K Desktop Host and added dedicated Claude Code stream-json and Codex app-server workers.
- Preserved the existing Aster ACP path and persistence fallback. Thread IDs and summaries now retain the selected harness ID.
- Added discovery assertions to the K Desktop Host smoke test.

## Verified

- `python3.12 scripts/build-desktop-host.py darwin-arm64` passed after the final K changes.
- `python3.12 scripts/kact/desktop_host.py smoke` passed. The smoke covered `app.hello`, `agents.list`, persistence, and the existing K transport surface.
- `git diff --check` passed.
- The final native macOS build passed with `PATH=/tmp/py312bin:$PATH ASTER_KOFFICE_ROOT=/Volumes/GXF-Q-8T/kense/koffice bash scripts/build-desktop-macos.sh`.
  - Tauri release compilation passed.
  - Web `tsc --noEmit && vite build` passed.
  - The bundle verified 2 web resources and 7 KOffice resources.
  - The app was ad-hoc signed with identity `-`.
- Direct K host runtime checks passed for Claude, Codex, and the generic ACP path. Each returned a `threads.start` response and a persisted `OK` reply. The generic ACP check used a temporary Gemini-compatible wrapper pointing at the bundled Aster ACP, with an isolated writable state directory. The wrapper was removed after the check.
- Native Tauri WebView UI checks on the final build passed.
  - The agent picker displayed Aster, Claude Code, Codex, and Devin on this machine.
  - Claude Code returned exactly `OK` in the native window.
  - Codex returned exactly `OK` in the native window.
  - The response stream was verified from the accessibility tree of the native Tauri window.
- A temporary `gemini` entry on the default `PATH` made the native picker display `Gemini CLI`, confirming discovery and selection wiring. Its start attempt was intentionally treated as shim-only evidence. The shim was not a Gemini CLI implementation and was removed.

## Explicitly not claimed

- The machine has no real `gemini` executable. A real Gemini CLI native prompt was not verified.
- The temporary Gemini shim's native start was not claimed as Gemini success. Its Aster ACP launch reported `Could not create a private session folder` under the native host's `/` home/state environment. The generic K-host path was separately verified with an isolated writable state directory.
- Headless K-host runtime results are not native Tauri GUI results.
- Windows or Linux native GUI/runtime behavior was not verified in this turn.
- Notarization was not performed because Apple notarization credentials were absent. This is an ad-hoc signed development bundle, not a notarized release artifact.
- No full runtime pass was claimed for every advertised harness ID. The remaining IDs have discovery records and generic ACP argument routing, while only Claude, Codex, and the generic ACP path were exercised end to end.
- Non-Aster interrupted-turn resume remains disabled and fails closed. Existing Aster resume behavior is preserved. The verified scope for the reconnected harnesses is discovery, new-session startup, follow-up send, completion, and native UI interaction.
- No release upload, channel manifest publication, or CI matrix run was performed here.
