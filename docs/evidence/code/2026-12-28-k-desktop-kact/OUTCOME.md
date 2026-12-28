# K Desktop local KAct outcome

## Scope

This record covers the K desktop host path used by the local KAct desktop
runner. The React renderer remains the current desktop web build. The Tauri
shell and GitHub Actions are outside this run.

## Commands and results

- `PYTHONPATH=scripts/kact python3.12 -m unittest scripts.kact.test_desktop_identity
  scripts.kact.test_desktop_backend scripts.kact.test_local` passed 17 tests.
- `just k-desktop-host smoke` passed.
- `python3.12 scripts/build-desktop-host.py darwin-arm64` passed.
- `scripts/kact/client_trials.py --live --client desktop --cases python-04 read_file-01`
  passed both arms for both cases. The trace verified the real page,
  authenticated WebSocket, `agents.options`, `threads.start`, selected ACP
  descendant, streamed model responses, read-tool use, exact visible answers,
  and reload consistency. The final trace is
  `/tmp/aster-desktop-trace-1798465270`.

## Changes exercised

- `agents.options` returns the configured Kimi model and permission modes.
- `serve --port 0` publishes the local token URL expected by KAct.
- New sessions create an ACP session, load it, and preserve the K desktop
  session mapping.
- Thread-open responses use the protocol's flat item array.
- Completed thread items can be delivered as `thread.event` and
  `thread.completed` notifications. Read-tool completion is represented in the
  event stream for the renderer's tool-use contract.
- The ACP child receives the isolated Aster configuration environment.

## Explicitly not claimed

- This is a focused two-case live-model desktop comparison, not the full 150+
  case qualification suite.
- This does not claim native Tauri coverage, Windows runtime coverage, or green
  GitHub Actions.
- This does not claim release eligibility or full pure-K product completion.
