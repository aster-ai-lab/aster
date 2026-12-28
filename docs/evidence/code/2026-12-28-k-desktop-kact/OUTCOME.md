# K Desktop local KAct outcome

## Scope

This record covers the K desktop host path used by the local KAct desktop
runner. The React renderer remains the current desktop web build. The Tauri
shell and GitHub Actions are outside this run.

## Commands and results

- `PYTHONPATH=scripts/kact target/independent-products/k-core/venv/bin/python -m
  unittest scripts.kact.test_desktop_identity scripts.kact.test_desktop_backend
  scripts.kact.test_local scripts.kact.test_clients` passed 24 tests.
- `PYTHONPATH=scripts/kact target/independent-products/k-core/venv/bin/python -m
  unittest discover -s scripts/kact -v` passed 624 tests. The suite reported
  287 intentional skips for unavailable external live/native fixtures and also
  verified 66 SDK trials with 33 requests on each arm.
- `just k-desktop-host smoke` passed.
- `python3.12 scripts/build-desktop-host.py darwin-arm64` passed.
- `python3.12 scripts/kact/local.py build` passed. It rebuilt and source-checked
  the local K pair at
  `target/k-local/darwin-arm64/0d7ec3c0c3fe1a89bd25f2cd6ad97491da238198/bin`.
  The repository's `just build` wrapper could not select Python 3.11 because
  this machine's `python3` is older, so the equivalent pinned interpreter was
  used directly.
- `python3.12 scripts/kact/local.py desktop --build-only` passed. The Aster
  React renderer and Tauri shell built from `apps/desktop` with the local K ACP.
- `python3.12 scripts/kact/local.py work --build-only` passed. The ToWork
  React renderer and Tauri shell built from `apps/work` with the same local K
  ACP, while retaining its separate product directory and bundle identity.
- `scripts/kact/client_trials.py --live --client desktop --cases python-04 read_file-01`
  passed both arms for both cases. The trace verified the real page,
  authenticated WebSocket, `agents.options`, `threads.start`, selected ACP
  descendant, streamed model responses, read-tool use, exact visible answers,
  and reload consistency. The final trace is
  `/tmp/aster-desktop-trace-1798465270`.
- A second paired run using two distinct K ACP builds
  (`target/independent-products/k-core/painted/bin/aster-acp` and
  `target/independent-products/k-core/nano2/bin/aster-acp`) passed both arms for
  `python-02` and `read_file-02`. It verified exact answers, persistent thread
  reloads, and read-tool events in a fresh KAct process.
- A 20-case expansion began with the same K pair. The first five rows passed,
  then Playwright returned `TargetClosedError` before creating further pages.
  A fresh two-case retry passed all four rows. This run is retained as a local
  runner stability finding and is not counted as a full-suite pass.
- The KAct desktop runner now launches a fresh Chromium instance per trial so
  browser state cannot leak across long paired runs. After that change, five
  Python tasks (`python-01` through `python-05`) passed both arms, and five
  read-file tasks (`read_file-01` through `read_file-05`) passed both arms.
  All 20 rows completed with exact answers, reload consistency, and read-tool
  events where required.
- Follow-up two-task batches completed the remaining five Python tasks and five
  read-file tasks. Therefore `python-01` through `python-10` and
  `read_file-01` through `read_file-10` each passed both arms, for 40 successful
  paired rows in total.
- Additional isolated KAct batches passed `javascript-01` through
  `javascript-10` on both arms, adding 20 successful paired rows. The desktop
  fixed replay evidence now contains 60 successful paired rows in total.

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
- The earlier shared-browser 20-case expansion was incomplete because the
  local Playwright browser closed mid-run. The isolated-browser reruns cover
  20 tasks and are still not the full 200-task qualification suite. The stale
  `target/debug/aster-acp` baseline also timed out in a separate attempt and is
  excluded from K-pair evidence.
- This does not claim native Tauri coverage, Windows runtime coverage, or green
  GitHub Actions.
- At the time of this record, the latest GitHub Actions jobs remained queued
  without a runner assignment, and the repository runner API reported zero
  registered runners. This is retained as an infrastructure limitation rather
  than treated as a product pass or failure.
- This does not claim release eligibility or full pure-K product completion.
