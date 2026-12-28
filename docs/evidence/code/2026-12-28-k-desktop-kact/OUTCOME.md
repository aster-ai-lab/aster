# K Desktop local KAct outcome

## Scope

This record covers the K desktop host path used by the local KAct desktop
runner. The React renderer remains the current desktop web build. The Tauri
shell and GitHub Actions are outside this run.

## Commands and results

- `python3.12 -m unittest scripts.kact.test_desktop_backend scripts.kact.test_local`
  passed 15 tests.
- `just k-desktop-host smoke` passed.
- `python3.12 scripts/build-desktop-host.py darwin-arm64` passed.
- `scripts/kact/client_trials.py --live --client desktop --cases python-04`
  reached the real page, authenticated WebSocket, `agents.options`,
  `threads.start`, and verified the selected ACP descendant. The run ended
  with `missing_reply` after the 105 second live window. The trace recorded
  zero provider request rows and no RPC errors.

## Changes exercised

- `agents.options` returns the configured Kimi model and permission modes.
- `serve --port 0` publishes the local token URL expected by KAct.
- New sessions create an ACP session, load it, and preserve the K desktop
  session mapping.
- Thread-open responses use the protocol's flat item array.
- Completed thread items can be delivered as `thread.event` and
  `thread.completed` notifications.
- The ACP child receives the isolated Aster configuration environment.

## Explicitly not claimed

- This is not a passing live-model desktop comparison. The model response did
  not arrive within the fixed 105 second window.
- This does not claim native Tauri coverage, Windows runtime coverage, or green
  GitHub Actions.
- This does not claim release eligibility or full pure-K product completion.
