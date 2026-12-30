# Tauri desktop shells no longer link Rust aster-core

Date: 2026-12-30
Product: Aster Desktop / ToWork
Host: macOS arm64, pure K Desktop Host

## Change scope

- Removed the default `aster-core` dependency from both Tauri shells.
- Computer Use stays on the Tauri loopback bridge. The shell no longer registers a Rust `ComputerHost`.
- Desktop recovery reads and writes the local recovery file. The updater and recovery paths no longer upgrade a Rust `Core`.
- Local window chrome injects `embeddedCore: true` so Computer Use, recovery, and plugin surfaces remain available on the K Host path.

## Commands and counts

- `cargo clippy --locked -p aster-desktop --all-targets --no-deps` in `apps/desktop` and `apps/work`
  - both finished successfully
- `cargo test --locked -p aster-desktop --lib` in `apps/desktop` and `apps/work`
  - 24 passed, 2 ignored in each product
- `cargo metadata --locked --format-version 1 --no-deps` for `aster-desktop`
  - neither product lists `aster-core`
- `python3 scripts/desktop_shared.py`
  - 95 shared sources, 0 updated
- `python3.12 scripts/kact/desktop_rpc_matrix.py`
  - 97 methods, 80 implemented, 6 status, 11 unsupported, 0 missing
- `python3.12 -m unittest scripts.kact.test_desktop_rpc_matrix`
  - 3 tests, OK
- `cargo fmt -p aster-desktop -- --check` in both products passed
- `git diff --check` in both products passed

## Explicitly not claimed

- Native Tauri GUI interaction was not verified in this wave.
- A signed desktop release package was not rebuilt.
- Close-to-tray still depends on the previous K Host path, which did not read Rust core settings.
- Tray active-task counts still stay at zero until the K Host publishes them.
- Notification click does not navigate to a thread.
- `cargo fmt --all -- --check` in `apps/desktop` still reports a pre-existing wrap in `crates/aster-core/build.rs`.
- Windows or Linux native GUI/runtime behavior was not verified.
- Headless Host smoke is not a native desktop GUI pass.
- Unrelated dirty work in `k/k.lock`, `k/packages/aster_core/effect_log.k`, and `k/tests/effects_test.k` was left untouched.
