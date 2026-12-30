# K Desktop Host voice, remote, window chrome, and catalog paths

Date: 2026-12-30
Product: Aster Desktop / ToWork
Host: macOS arm64, pure K Desktop Host

## Change scope

- Voice status, install, uninstall, transcribe, cleanup, and warmup are handled by the K Host. Local models use the sherpa-onnx offline binary after a checksummed download. Headless smoke does not download models.
- LAN remote access can be enabled, paired, and revoked. Tailscale serve and external HTTPS URLs return `bad_request`. Pairing is refused until LAN access is on.
- `app.notify`, `app.setBadge`, `app.presence`, `app.checkUpdate`, and `app.installUpdate` forward to the Tauri window layer when the loopback window bridge is present. Headless Host accepts notify/badge/presence as no-ops and keeps the previous honest update-unavailable check.
- Skills listing, spirit homes, scheduled-task persistence, and an empty connector list are implemented. `workspace.terminal` remains `unsupported_method`.

## Commands and counts

- `python3.12 scripts/kact/desktop_rpc_matrix.py`
  - 97 methods, 80 implemented, 6 status, 11 unsupported, 0 missing
- `python3.12 -m unittest scripts.kact.test_desktop_rpc_matrix`
  - 3 tests, OK
- `python3.12 scripts/kact/desktop_host.py smoke`
  - rebuilt `target/k-desktop-host/aster-desktop-host`
  - smoke exit 0
  - `voice.status` returned a supported flag
  - empty `voice.transcribe` failed visibly
  - `spirits` list and `skills` list succeeded
  - `remote.createPairing` returned `bad_request` while remote access was off
  - `app.notify` succeeded without a window bridge
  - `workspace.terminal` returned `unsupported_method`
- `python3 scripts/desktop_shared.py`
  - 95 shared sources, 0 updated
- `cargo clippy --locked -p aster-desktop --all-targets --no-deps` in `apps/desktop` and `apps/work`
  - both finished successfully
- `cargo test --locked -p aster-desktop --lib computer` in `apps/desktop`
  - 14 passed, 2 ignored
- `rustfmt --edition 2021 --check` on the edited Tauri files passed
- `git diff --check` passed

## Explicitly not claimed

- A real sherpa-onnx runtime or model was not downloaded or used to transcribe speech.
- Native OS notification, dock badge, signed updater install, and LAN pairing from a second device were not exercised in a Tauri window.
- Tailscale serve and external remote URLs remain unavailable.
- Scheduled tasks can be saved, but the host does not run them on a timer.
- Connector listing returns an empty catalog rather than probing workspace MCP.
- `workspace.terminal` stays unsupported; the product still hands terminals to external tools.
- Native Tauri GUI interaction was not verified.
- Windows or Linux native GUI/runtime behavior was not verified.
- Headless Host smoke is not a native desktop GUI pass.
- No release upload, channel manifest publication, or CI matrix run was performed.
- Unrelated dirty work in `k/k.lock`, `k/packages/aster_core/effect_log.k`, and `k/tests/effects_test.k` was left untouched.
