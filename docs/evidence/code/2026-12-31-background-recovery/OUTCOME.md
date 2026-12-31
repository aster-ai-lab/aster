# Background observation recovery (#431, #432)

macOS arm64, K 0.9.3, isolated target/issue-background-431 build.
A clean child exit with an incomplete observation used to report a generic
error and lacked the attempt count. Exhausting the three initial scans
does not end the run. For a settled successful process with a complete
baseline, the monitor retries observation once after exhaustion or timeout,
using the same pre-command baseline and a separate 12800 ms deadline.
It never relaunches the command. If the gap persists, the result is
unresolved, requires explicit reconciliation and cannot verify the effects.

- From k, `k lock --offline` and `k build apps/aster-acp/main.k --offline -o ../bin/aster-acp`
  passed. K warned about copying a frozen Chunk on return in observe_settled.
- With ASTER_K_PAIR pointing to that bin directory and PYTHONPATH=scripts/kact,
  `python3 -m unittest -v test_k_background_recovery` passed 2/2.
  An isolated POSIX fixture removes directory access only after the initial
  snapshot. The test restores it on the retry notification or deliberately
  keeps it inaccessible. Both cases recorded three early attempts, four
  overall, one clean exit receipt, one process release and one marker line.
  Recovery retained the marker effect and reached the verification bind and
  successful read-only command. The persistent gap returned unresolved in
  the ACP reply and run-closed event with no turn.complete.
- Alongside those two tests, local
  `python3 -m unittest -v test_k_background_recovery test_k_unattended_session_close.UnattendedSessionClose.test_real_stdio_unresolved_background_close_and_result test_k_unattended_session_close.UnattendedSessionClose.test_real_stdio_persistent_gap_reconcile_is_idempotent test_k_unattended_session_close.UnattendedSessionClose.test_real_stdio_persistent_gap_refuses_next_prompt`
  passed 5/5.
- Repeated the same two assertions with 4096 additional files and a
  64 MiB sparse file via local `python3 -m unittest -v large` under the
  snapshot. Passed 2/2 in 19.543s.
- From k, `k test tests/effects_test.k --offline --build --timeout 120 --json`
  passed 16/16. `k test tests/unattended_recovery_test.k --offline --build --timeout 120 --json`
  passed 2/2.
- From the isolated snapshot, `python3 scripts/kact/formal.py --output target/issues-formal-431`
  verified and replayed 306 SMT obligations and explored 257336 states across
  14 bounded TLA+ models. K source identity matched
  82cd07e4cffca475552ddcc9384dff2cab134ffe14ee271623f54d6de974f194.

## Explicitly not claimed

No external Terminal-Bench replay, OS coverage outside macOS, wall-clock
guarantee on a stalled filesystem or automatic approval of missing evidence.
The test reaches a read-only check and normal completion. It does not claim
the host certified the final artifact. Formal coverage is model-specific.
