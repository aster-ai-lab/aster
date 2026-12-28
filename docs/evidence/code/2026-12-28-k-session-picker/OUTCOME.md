# K terminal session recovery and turn controls

On macOS arm64 with K 0.9.3 and Python 3.12, applied the patch to an isolated
archive of 32ea88dba. K source digest
`413fea45af6a7ae677efb76c7139465f746694efa5ce1ade4f0250eb2b978dbc`.
Compared all five staged files byte for byte with that archive. Reversing
the patch in a temporary copy recovered the original concurrent edits.

Paired search uses ACP prompt matches only for locally visible sessions
when title and ID lookup miss. Jump selection does not submit another turn.
Interactive Aster peers can supply session information while workspace
context remains paired. Minimal mode confirms interrupt exit. Switching
permission modes leaves pending approval unresolved. A correlated goal
planning timeout with a recovery flag returns the user to the prompt.

## Offline checks

- `python3 scripts/kact/tui_pair.py target/pair7` built both executables.
  Set ASTER_K_PAIR to its bin directory and PYTHONPATH to scripts/kact.
- `python3 -m unittest -v test_k_tui_sessions test_k_cli_startup test_k_share`
  passed 33 including renamed-session search, jump and delete regressions.
  `python3 -m unittest -v test_k_tui_display` passed 11 using the concurrent
  checkout's export expectations. Those separate test edits are excluded.
  A local HintTests.exercise probe passed 1 case toggling Ctrl+O twice
  before approval and observing no write until explicit confirmation.
- `python3 scripts/kact/tui_e2e.py --baseline "$ASTER_K_PAIR" --anchor "$TUI_ANCHOR" --acp-anchor "$ACP_ANCHOR" --suite shipped_tui_e2e --out "$RESULT/picker7"`
  used unmodified observers from 32ea88dba. Before the patch the terminal
  suite had 63 passes, 3 failures and 2 ignored. The separate deadline probe
  exited with ACP request failed. Afterward both resume cases passed.
  The separately scheduled deadline case passed in 121.04 s including
  disconnect, no premature goal, quit, resume and acceptance. The regular
  suite remained red with 65 passes, 2 ignored and 1 failure at the old
  requirement to hide /plan. The K menu intentionally offers it.

## Legacy comparison

The earlier 44-suite offline run on 32ea88dba recorded 694 passes and 58
ignored on the reference, 686 passes, 58 ignored and 8 failures on K,
excluding the separately scheduled deadline. Five failures were in
cli_update. Four use simulated pairs lacking required identity or version
evidence and one expects the old companion diagnostic for a rejected
archive. Kept these results and the original assertions. On that revision
`ASTER_K_PREVIOUS_PAIR="$PWD/target/v0a51/pair/bin" python3 -m unittest test_k_cli_update`
passed 6. A local install.sh round trip using the published 0.6.3 Mac
archive and the checked 0.6.4 package verified upgrade, rollback and
upgrade again in an isolated directory. Package checks remain mandatory.

## Explicitly not claimed

No all-green legacy comparison, execution of assertions past the menu
failure, live service coverage, Kylin VM, new platform qualification or
release publication is claimed by this check.
