# ACP session commands and model loading

Verified on macOS arm64 with K 0.9.3 and Python 3.13 in an isolated
source archive with the shell fixes from eb37030f7 and the selected
changes for #438, #441, #452 and #453. The initial extraction placed
the selection function inside another function and failed to build.
After correcting its placement, from k ran `k lock --offline` and
`k build apps/aster-acp/main.k --offline -o ../bin/aster-acp`. Both
passed. From the archive root ran
`ASTER_K_PAIR="$PWD/bin" PYTHONPATH="$PWD/scripts/kact" python3 -m unittest -v test_k_shell_paths test_k_session_commands`.
All 5 passed in 5.756s using stdio ACP and a loopback provider.

A zero context limit allowed startup and selection. The next model
request reached alt after an invalid subsequent switch was rejected.
Help listed commands and clear described context reset and retained
history, with zero provider requests for command handling.

## Explicitly not claimed

No desktop dropdown, timeline marker, Windows or Linux runtime, public
provider or published release validation.
