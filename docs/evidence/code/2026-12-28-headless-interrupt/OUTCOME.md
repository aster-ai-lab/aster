# Headless interruption during a blocking ACP read

Job 161343877556 observed exit 1 and "ACP connection closed" after SIGINT.
A signal can arrive after the cancellation check at the top of the receive
loop. On a failed receive the headless client now checks cancellation again
before reporting transport failure. The existing deferred close still runs.
Genuine transport failures continue to return 1.

## Verification

On macOS arm64 with K 0.9.3 and Python 3.12, built the production pair with
`python3.12 scripts/kact/tui_pair.py "$out"` from isolated tracked inputs
based on 0a5118c0e and the headless change. Set ASTER_K_PAIR to its bin
directory. The pair identity digest was 804c67c3f5a03ff80b39974ca316abf009332fc8.

- Ran the original test_interrupt_waiting_for_model_reaps_paired_process
  in a unittest suite repeatedly. All 40 original runs passed before the fix.
  Delaying SIGINT by 15 ms reproduced the exact CI failure in 28 of 30 runs.
  The original test passed 60 times and the delayed variant passed 30 times
  after the fix. Each requires status 130, empty stdout and stderr, and no
  remaining process group. The delay only applies to the added test.
- `python3.12 -B -m unittest discover -s scripts/kact -p 'test_k_cli_*.py' -v`
  ran 160 tests with 157 passes and 3 public registry skips. The initial
  source-only export lacked the frozen command registry. The successful
  run used the repository test directory and original registry.

## Explicitly not claimed

No Windows console signal result, live provider evaluation or release.
