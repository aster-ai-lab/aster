# Scheduled task draft scope, normal mode default, and bounded recurring runs (#442)

macOS arm64, K 0.9.3 offline, Python 3.13, Rust 1.99.1.
The isolated source exports exclude pending changes in the development checkout.
The desktop revision is `ed8515638145f8d5a63abcf680f3650260b2d1f7`.
The ToWork revision is `5359cbb35ac6b2760c9833f88f267cbc6c62dca9`.

## Reproduction and results

- Fixed `TaskDialog.tsx` in both Aster Desktop and ToWork so new scheduled tasks default to Normal (`default`) mode instead of pre-filling YOLO (`yolo`), show the YOLO warning only when YOLO is explicitly selected, and preserve legacy tasks without an override.
- In the isolated Aster Desktop export (`target/issue-task-web-442`), ran:
  - `node scripts/check-i18n.mjs`: passed (1503 keys across 8 languages).
  - `npm run build` (`tsc --noEmit && vite build`): passed.
  - `npm test` (`vitest run`): 45 test files, 258 tests passed.
  - `cargo test --locked -p aster-core --lib tasks::tests`: 9/9 passed.
  - `cargo clippy --locked -p aster-proto -p aster-core --all-targets --no-deps`: passed (only 2 pre-existing dead-code warnings outside the patch).
- In ToWork (`apps/work`), ran:
  - `node scripts/check-i18n.mjs`: passed (1469 keys across 8 languages).
  - `tsc --noEmit`, `vitest run` (44 test files, 255 tests passed), `vite build`: passed.
  - `cargo test --locked -p aster-proto` (200 passed) and `cargo test --locked -p aster-core --lib tasks::tests` (9/9 passed).
  - `python3 scripts/desktop_shared.py`: 95 shared sources, 0 updated, both product identities verified.
- In the isolated K export (`target/issue-tasks-442`), built `aster-desktop-host` and `final-bin/aster-acp` with K 0.9.3 offline and ran:
  - `k test tests/scheduled_task_test.k --offline --build --timeout 120 --json`: 2/2 passed.
  - `unittest` scheduled task suite in `test_desktop_issue_replay.py` (6 tests: `test_scheduled_once_dispatches_offline_and_does_not_replay`, `test_scheduled_overdue_runs_coalesce_and_legacy_tasks_stay_paused`, `test_scheduled_failed_launch_does_not_repeat_or_starve_other_tasks`, `test_scheduled_recurrence_and_invalid_rules`, `test_task_run_opens_named_threads_and_retains_history`, `test_scheduled_draft_can_be_paused_and_deleted_by_id`): 6/6 passed in 11.914s.
  - Browser regression (`docs/evidence/code/2026-12-31-scheduled-tasks/task_browser.py`) against rebuilt `aster-desktop-host`, `aster-acp`, and production Aster web bundle: passed. Verified draft review requires explicit confirmation, explains new-chat execution scope, defaults Mode to Normal with YOLO warning hidden, shows YOLO warning when switched to YOLO, hides warning when switched back to Normal, rejects `remainingRuns = 0`, saves `executionMode = "default"` and `remainingRuns = 5`, deletes by ID, and "Run now" opens the latest chat without resuming a paused schedule.
  - Real 1-minute interval replay (`docs/evidence/code/2026-12-31-scheduled-tasks/schedule_replay.py`) across 6 minute boundaries with host restarts between runs: passed (`1..5` launches decremented `remainingRuns` from `4` to `0`, `nextRun` became `None` after the 5th run, and minute 6 produced 0 additional launches).
  - Formal verification (`python3 scripts/kact/formal.py --output target/issue-tasks-442/formal-out-2`): passed — 306 SMT obligations verified and replayed, 257336 TLA+ states in 14 bounded models, `cert_verified: true`, K source SHA-256 `a389e988b3b0a2098a44edfa26c1a2cb0b3109e9497d74cd861e20003124ae15`.

## Explicitly not claimed

No native Tauri window or packaged release, real external LLM inference, OS sandbox, Windows or Linux runtime, or legacy Rust workspace CI was verified.
