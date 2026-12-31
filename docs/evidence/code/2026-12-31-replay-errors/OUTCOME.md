# Failed model attempts across ACP restart (#451)

macOS arm64, K 0.9.3, Python 3.13. Replayed three 403 responses and
one success with a loopback provider. The previous 9c41ce198 ACP returned
four adjacent user messages after restart, with no failure in between.

In the isolated archive containing the session-directory changes plus
the failure replay changes, from k ran `k lock --offline` and
`k build apps/aster-acp/main.k --offline -o ../bin/aster-acp`. From the
archive root ran `ASTER_K_PAIR="$PWD/bin" PYTHONPATH="$PWD/scripts/kact"
python3 -m unittest -v test_k_shell_paths test_k_session_commands`.
All 7 passed in 8.073s. The replay interleaved three 403 statuses with
the first three messages, omitted the provider detail, and sent only
the successful prior user turn and the new prompt on continuation.

The isolated archive included the CLI, ACP and package sources in
7bb19fc78 plus this change. It predates unrelated desktop dictation
changes in 57b2c8384. Ran
`python3 scripts/kact/formal.py --output target/issues-formal-451`.
Verified and replayed 306 SMT obligations and explored 257336 states
in 14 bounded TLA+ models. The source digest matched the proof report
`91a51fb556dd2d8a94aa422231ff1dc067e43289b83314dd76366d0313bdb42f`.
This bounded verification does not prove the user interface behavior.

## Explicitly not claimed

No change to pre-existing logs without recorded status. No desktop
retry control, live provider, native Windows/Linux or release validation.
