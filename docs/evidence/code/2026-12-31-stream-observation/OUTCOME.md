# Changed background outputs larger than 32 MiB (#431)

macOS arm64, K 0.9.3, Python 3.13.18, isolated target/issue-stream-431
with the startup-model K snapshot and this change. Earlier evidence in
background-recovery covered an unchanged 64 MiB file. Appending to a
33 MiB file reproduced a clean child exit with unresolved observation on
the preceding ACP. The new regression exercises a changed file and compares
the journal digest with an independent hashlib calculation.

Deferred changed files are hashed in chunks of at most 65536 bytes.
The 1 GiB aggregate change budget is charged even if reading fails. The
reader checks cancellation, length and file version. Eager snapshot limits
and unresolved handling for persistent gaps remain in place per spec 034.

- In k, ran `k lock --offline`, `k check apps/aster-acp/main.k --offline`,
  `k build apps/aster-acp/main.k --offline -o ../bin/aster-acp`.
  K reported the existing copy warning in background.k.
- `k test tests/<name>.k --offline --build --timeout 120 --json` passed
  effects_test 16/16, observation_limits_test 3/3 and
  unattended_recovery_test 2/2, with no skips.
- With ASTER_K_PAIR set to the export's bin and PYTHONPATH to scripts/kact,
  `python3 -m unittest -v test_k_background_recovery test_k_workspace_observation test_k_fresh_review test_k_shell_paths test_k_session_commands`
  passed 15/15 in 161.766 s. Real stdio ACP, isolated loopback model.
  The changed dataset reached successful verification, with exactly
  one marker line, one terminal receipt and a matching SHA-256. Both
  temporary and persistent access gaps and the 50051-entry case passed.
- The export lacked the supplemental unattended close module. Added the
  checkout scripts/kact to PYTHONPATH for this run only, then ran
  `python3 -m unittest -v test_k_unattended_session_close.UnattendedSessionClose.test_real_stdio_unresolved_background_close_and_result test_k_unattended_session_close.UnattendedSessionClose.test_real_stdio_persistent_gap_reconcile_is_idempotent test_k_unattended_session_close.UnattendedSessionClose.test_real_stdio_persistent_gap_refuses_next_prompt`.
  Passed 3/3 in 6.429 s against the same binary. This local fixture is
  outside the commit.
- From the isolated snapshot, `python3 scripts/kact/formal.py --output target/issues-formal-stream431`
  verified and replayed 306 SMT obligations and explored 257336 states across
  14 bounded TLA+ models. K source identity matched
  e0e75c61f45d980b0727e176638277dd23cf41624bd9c8105a3e030dee4bc882.

## Explicitly not claimed

No replay of the original 68-minute workload, native Linux or Windows run, or completion guarantee for inaccessible files or exceeded aggregate budgets. The bounded models do not prove arbitrary filesystem behavior.
