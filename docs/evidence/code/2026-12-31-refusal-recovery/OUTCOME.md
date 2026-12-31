# Refusal cycle graceful recovery and YOLO permission consistency (#443)

macOS arm64, K 0.9.3 offline, Python 3.13.
The isolated source export (`target/issue-recovery-443`) excludes pending changes in the development checkout.

## Reproduction and results

- Updated `k/packages/aster_core/agent.k` so interactive sessions hitting repeated tool refusals (`refused == 2`) with remaining call budget stop calling tools and run a tool-free final turn (`summarize_refusal = true`) explaining in the user's language which action was blocked, why, what remains undone, and how to proceed manually or grant access — finishing cleanly without raw `-32603 Internal error`.
- Updated `k/apps/aster-desktop/acp_runtime.k` so when turn budget is already exhausted on a refusal or duplicate cycle, the desktop host surfaces a clear user-facing manual recovery message rather than `Internal error`.
- Built `target/issue-recovery-443/aster-desktop-host` and `target/issue-recovery-443/final-bin/aster-acp` with K 0.9.3 offline and ran:
  - K unit tests (`k test ... --offline --build --timeout 120 --json`): `scheduled_task_test.k` (2/2), `turn_safety_test.k` (7/7), `permissions_test.k` (12/12) — 21/21 passed.
  - DesktopReplay E2E tests (`test_desktop_issue_replay.py`): `test_repeated_read_explains_why_the_turn_stopped`, `test_repeated_outside_writes_finish_with_text`, `test_repeated_outside_writes_explain_manual_recovery`, `test_yolo_inline_review_is_one_time` — 4/4 passed in 3.473s.
  - Browser regression (`docs/evidence/code/2026-12-31-open-issues/approval_browser.py`) against rebuilt `aster-desktop-host`, `aster-acp`, and production Aster renderer: passed (`YOLO required fresh consent twice, executed once, and respected the second refusal`).
  - Formal verification (`python3 scripts/kact/formal.py --output target/issue-recovery-443/formal-out-2`): passed — 306 SMT obligations verified and replayed, 257336 TLA+ states in 14 bounded models, `cert_verified: true`, K source SHA-256 `a389e988b3b0a2098a44edfa26c1a2cb0b3109e9497d74cd861e20003124ae15`.

## Explicitly not claimed

No native Tauri window or packaged release, real external LLM inference, OS-level process sandbox, or Windows/Linux runtime was verified. Scheduled task deletion remains an explicit user action in the Desktop UI rather than an unsupervised AI tool.
