# K Desktop Host native history, openExternal, and Computer Use

Date: 2026-12-30
Product: Aster Desktop / ToWork
Host: macOS arm64, pure K Desktop Host

## Change scope

- Added read-only Claude and Codex native history listing and open. The host reads the agents' own stores and does not write, repair, or resume them in this wave.
- Implemented `workspace.openExternal` for folder, terminal, and editor targets, with workspace path containment.
- Forwarded Aster Computer Use reverse RPC `_aster/computer_use` to the Tauri controller over a loopback token bridge. Headless Host runs without the bridge do not advertise Computer Use.

## Commands and counts

- `python3.12 scripts/kact/desktop_rpc_matrix.py`
  - 97 methods, 62 implemented, 6 status, 29 unsupported, 0 missing
- `python3.12 -m unittest scripts.kact.test_desktop_rpc_matrix`
  - 3 tests, OK
- `python3.12 scripts/kact/desktop_host.py smoke`
  - rebuilt `target/k-desktop-host/aster-desktop-host`
  - smoke exit 0
  - isolated `CLAUDE_CONFIG_DIR` / `CODEX_HOME` fixtures listed and opened as `claude:123e4567-e89b-12d3-a456-426614174000` and `codex:123e4567-e89b-12d3-a456-426614174001`
  - missing `workspace.openExternal` path returned `bad_request`
- `python3 scripts/desktop_shared.py`
  - 95 shared sources, 0 updated
- `cargo clippy --locked -p aster-desktop --all-targets --no-deps` in `apps/desktop` and `apps/work`
  - both finished successfully
- `cargo test --locked -p aster-desktop --lib computer` in `apps/desktop`
  - 14 passed, 2 ignored
- `git diff --check` passed

## Explicitly not claimed

- Native Tauri GUI Computer Use, including the confirmation HUD, Screen Recording, and Accessibility prompts, was not verified.
- Successful Finder/Terminal/editor launches from `workspace.openExternal` were not exercised, to avoid opening host GUI apps during smoke.
- Native history for agents other than Claude and Codex was not implemented.
- Codex sqlite catalog listing was compiled into the host, but the smoke fixture used a rollout JSONL only.
- Claude/Codex resume, fork, authenticate, and live harness option probes remain for the next wave.
- Headless Host smoke is not a native desktop GUI pass.
- Windows or Linux native GUI/runtime behavior was not verified.
- `cargo fmt --all -- --check` in `apps/desktop` reported a pre-existing format diff in `crates/aster-core/build.rs`; that file was not part of this change.
- No release upload, channel manifest publication, or CI matrix run was performed.
- Unrelated dirty work in `k/k.lock`, `k/packages/aster_core/effect_log.k`, and `k/tests/effects_test.k` was left untouched.
