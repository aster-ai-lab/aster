# Defer content hashing for unchanged files in small workspaces (#431)

macOS arm64, K 0.9.3 offline, Python 3.13.
The isolated source export (`target/issue-obs-431`) excludes pending changes in the development checkout.

## Reproduction and results

- Updated `effects::capture` in `k/packages/aster_core/effect_workspace.k` to call `finish_capture(snapshot, !require_content)` so versioned files defer content hashing until `effects::delta` regardless of workspace size.
- Previously, small workspaces (`<= 64` entries and `<= 1 MiB`) hashed every file eagerly, causing any pre-existing unchanged unreadable (`chmod 000`) file to mark `snapshot.partial = true` and fail background observation even when untouched. With deferred hashing, unchanged files match by `(kind, mode, size, version)` and are skipped cleanly, while modified/created files are still streamed and verified by SHA-256 (and unreadable modified files still fail closed).
- Isolated K build (`target/issue-obs-431`):
  - `k test tests/effects_test.k --offline --build --timeout 180 --json`: 17/17 passed, including new `test_unchanged_unreadable_file_does_not_mark_small_workspace_incomplete`.
  - Built `final-bin/aster-acp` with K 0.9.3 offline.
  - End-to-end stdio ACP test (`docs/evidence/code/2026-12-31-observation-unreadable/unreadable_bg_e2e.py`): passed — a background command modifying `work.txt` in a small workspace containing an unchanged `chmod 000` file (`locked.dat`) completed with `stopReason: "end_turn"`, `completeness: "complete"`, and zero `Background workspace observation is incomplete` errors.
  - Formal verification (`python3 scripts/kact/formal.py --output target/issue-obs-431/formal-out`): passed — 306 SMT obligations verified and replayed, 257336 TLA+ states in 14 bounded models, `cert_verified: true`.

## Explicitly not claimed

An exhausted aggregate 1 GiB changed-bytes budget, an actively modified unreadable file (which intentionally remains fail-closed), or the original 68-minute external workload was not replayed.
