# Optional sidebar groups by session harness (#434)

macOS arm64, desktop 8f362d64f71f7654ec81645c55cbb57b933b43ab.
Used an isolated export of the renderer and the existing installed dependencies.
The default unified view retains its scope, source and agent filters.
Grouped mode uses the session agent ID independently of the model provider.
Visibility and per-harness and per-project expansion use existing sidebar preferences.

- From apps/web, `node scripts/check-i18n.mjs` checked 1470 keys across eight locales,
  `node_modules/.bin/vitest run` passed 256/256 tests in 45 files including two
  grouping cases, and `node_modules/.bin/tsc --noEmit && node_modules/.bin/vite build` passed.
- `just desktop-shared-check` verified 95 shared sources and both product identities.
- Ran `uv run --no-project --python 3.13 --with playwright==1.66.1 python target/issue-groups-434/check.py`
  and the same command for visibility.py with PYTHONPATH=scripts/kact,
  ASTER_K_DESKTOP_HOST=target/issue-recovery-426/aster-desktop-host and
  ASTER_K_PAIR=target/issue-recovery-426/bin (absolute paths). Verified the running
  host path with ps. Used the K host and ACP built for the read-only history
  check, local model and Chrome against the new production renderer.
  Two runs verified default-off grouping, collapse, reload and switching back.
  The second run at 1050x720 also hid Aster, opened a new page in the same
  browser context and restored visibility. The first visibility selector matched
  both the agent and source controls, so the rerun selected the agent control.
  Both runs also verified four distinct user messages and four requests after
  recalling the third identical prompt with ArrowUp and sending once.

## Explicitly not claimed

No native WebView, Windows, Linux, full OS restart, live third-party agents or
new formal model for UI state. Mixed-harness ownership was tested in Vitest.
