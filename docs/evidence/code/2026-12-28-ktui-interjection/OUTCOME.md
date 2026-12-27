# Present the pending interjection before processing a fast acknowledgement

On macOS arm64 GitHub job 161285660905 failed the fullscreen interjection
case in `k/verification/terminal/chat_checks.py`. A completed ACP write could
be acknowledged on the next loop before any pending frame reached KTUI.
The loop now draws that frame before consuming more ACP input. It does
not sleep, alter the confirmation protocol or adjust the replay clock.

## Checks

Used isolated source snapshots based on d0a75e4ad and the locked K 0.9.3
compiler. No concurrent changes were included. The local pair command was
`GROK_COMMIT=<base> python3.12 -B scripts/kact/tui_pair.py <out>`.

- A temporary scheduling probe paused the client for 60 ms just after
  recording the interjection. The unmodified loop missed "Sending now"
  in one run. The corrected loop passed three of three runs with the
  same scheduling probe. The interrupted stream produced a broken pipe
  in the local fixture server. The follow-up transcript assertions passed.
- Without the scheduling probe, five of five additional fullscreen
  interjection runs passed. The pair shared build ID
  `aster-cli-pair-v1:a7929a1deca5925b376d406d08c8f457fb6edeeb:aarch64-apple-darwin`.
- `python3.12 -B k/verification/terminal/chat_checks.py --ktui-screen <out>/bin/aster`
  passed all 17 reported cases across fullscreen, inline and minimal modes.
  The replay script, input sequence, timeout and assertions were unchanged.

## Explicitly not claimed

No Windows or Linux runtime result, all-frame equivalence, timing proof,
performance parity, live provider run or release qualification.
