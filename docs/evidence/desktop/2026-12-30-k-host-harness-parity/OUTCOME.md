# K Desktop Host harness options, auth, resume, and fork

Date: 2026-12-30
Product: Aster Desktop / ToWork
Host: macOS arm64, pure K Desktop Host

## Change scope

- Claude and Codex advertise `resume`, `listSessions`, and whole-thread `fork`.
- Opening a listed native Claude or Codex thread marks it resumable. Sending to that thread resumes the native session.
- `threads.fork` starts a forked Claude session with `--resume` / `--fork-session`, and a Codex `thread/fork`.
- `agents.options` for non-Aster harnesses returns `needsSession: true` instead of an empty success that looks complete.
- `agents.authenticate` for Claude and Codex returns `auth_required` with the native CLI sign-in instruction.

## Commands and counts

- `python3.12 scripts/kact/desktop_rpc_matrix.py`
  - 97 methods, 64 implemented, 6 status, 27 unsupported, 0 missing
- `python3.12 -m unittest scripts.kact.test_desktop_rpc_matrix`
  - 3 tests, OK
- `python3.12 scripts/kact/desktop_host.py smoke`
  - rebuilt `target/k-desktop-host/aster-desktop-host`
  - smoke exit 0
  - Claude/Codex capability ads included resume, listSessions, and fork.whole
  - `agents.authenticate` returned `auth_required`
  - `agents.options` for Claude returned `needsSession: true`

## Explicitly not claimed

- A live Claude or Codex process was not started in this wave. Resume and fork were not exercised against a real native CLI.
- Codex `thread/fork` wait uses the Host ready channel; a missing Codex binary was not used as a fork success.
- Per-turn fork (`atTurn`) remains unimplemented.
- ACP harness authenticate flows other than Claude and Codex still return `unsupported_method`.
- Native Tauri GUI interaction was not verified.
- Windows or Linux native GUI/runtime behavior was not verified.
- Headless Host smoke is not a native desktop GUI pass.
- No release upload, channel manifest publication, or CI matrix run was performed.
- Unrelated dirty work in `k/k.lock`, `k/packages/aster_core/effect_log.k`, and `k/tests/effects_test.k` was left untouched.
