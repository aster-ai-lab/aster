# One-time shell review (#435, #443, #456)

macOS arm64, K 0.9.3. The four targeted local replays below failed against
98c6a7615. Inline Python was rejected before consent and unattended review
did not identify the rule. Rebuilt with the observation changes and only
the selected permission changes in an isolated export.

- From k ran `k lock --offline`, `k check apps/aster-acp/main.k --offline`,
  `k build apps/aster-desktop/main.k --offline -o ../aster-desktop-host` and
  `k build apps/aster-acp/main.k --offline -o ../bin/aster-acp`.
  The existing background.k copy warning remains.
- `k test tests/<name>.k --offline --build --timeout 120 --json` passed
  shell_risk_test (7), permissions_test (12), core_test (10).
- `PYTHONPATH=scripts/kact ASTER_K_PAIR="$PWD/bin" python3 -m unittest -v test_k_workspace_observation test_k_background_recovery test_k_fresh_review test_k_session_commands test_k_shell_paths`
  passed 14 tests in 50.097 s, including an invalid allow-always response,
  two other responses and three ordinary commands in one session.
- Local checkout fixtures against the isolated pair and host via
  ASTER_K_PAIR and ASTER_K_DESKTOP_HOST passed 4/4 in 3.571 s with
  `python3 -m unittest -v test_desktop_issue_replay.DesktopReplay.test_yolo_inline_review_is_one_time test_k_acp_method_matrix.AcpMethodMatrix.test_yolo_python_literals_and_shell_function test_k_unattended_session_close.UnattendedRecoveryWire.test_inline_interpreter_requires_a_person test_k_unattended_session_close.UnattendedRecoveryWire.test_separate_shell_reviews_allow_unattended_recovery`.
  `desktop_host.smoke` passed once.
- Production renderer from desktop 766b9e6 (`pnpm build` in apps/web),
  local Playback model and verified K host and ACP, launched with
  `uv run --no-project --python 3.13 --with playwright==1.66.1 python target/issue-consent-435/approval.py`.
  Headless Chrome ran three ordinary bash writes without user input.
  Two identical Python commands presented separate approval cards.
  One approval and one rejection yielded exactly one appended byte.
- From the isolated snapshot, `python3 scripts/kact/formal.py --output target/issues-formal-435`
  verified and replayed 306 SMT obligations and explored 257336 states across
  14 bounded TLA+ models. K source identity matched
  d7aacd3c363537fbd5927fed5f9ffb7cde469f51bf407abd3c889f280fc73b1b.

## Explicitly not claimed

No packaged native WebView, other OS, live provider, OS sandbox,
scheduled task management or proof of arbitrary shell command safety.
