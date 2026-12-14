# Reuse committed facts during log append

Appending to a persisted Core session read the validated fact log and
deep-copied its history twice before writing the new facts. The log now
prepares only the incoming facts and returns the history it already owns
alongside the committed suffix. The in-memory store now copies the
committed history only when returning an owned result. The compaction
path uses the same previous facts and new suffix for its byte-limit
diagnostics and replacement.
[Implementation](../../../../crates/effect/src/log.rs)

The append contract covers empty input, an exact retry, refusal of a
mixed retry and new batch, ordered sequence numbers, and preserved
causes. The byte-limit test checks both the previous and incoming
record counts in the diagnostic and compares the file bytes after
refusal.
[Store rules](../../../../crates/effect/tests/store_rules.rs)
[Exact byte-limit test](../../../../crates/effect/src/log/security_tests.rs)

## Measurement

A standalone probe used the before and after `aster-effect` libraries
from `cargo build --locked --jobs 1 -p aster-effect` on macOS arm64
with Rust 1.97.1. Each execution appended 25 short follow-up records
through `FileLog::append` to a fresh copy of the same 12,715,560-byte
fixture with 768 UTF-8 records. The 22 timing samples exclude the first
three appends. The probe checked the assigned sequence and key after
each append. `/usr/bin/time -l` recorded peak resident bytes.

| Run | Peak resident bytes | Median | P95 |
| --- | --- | --- | --- |
| Previous 1 | 467,058,688 | 69.878 ms | 77.004 ms |
| Current 1 | 440,664,064 | 65.058 ms | 79.847 ms |
| Current 2 | 440,614,912 | 66.847 ms | 74.110 ms |
| Previous 2 | 467,058,688 | 77.939 ms | 86.026 ms |

The alternating run reduced peak resident memory by about 26.4 MB.
Other verification jobs ran concurrently. The observed latency ranges
overlap. A separate before-and-after run produced byte-identical
logs after all 25 appends, as checked by `cmp`.

## Verification

| Check | Observed result |
| --- | --- |
| `RUST_MIN_STACK=8388608 cargo test --locked --jobs 1 -p aster-effect -- --test-threads=2` | 116 unit and 75 integration cases passed, with one unit case ignored. The compaction integration suite passed all five cases. |
| `RUST_MIN_STACK=8388608 cargo test --locked --jobs 1 -p aster-core -p aster-acp --lib -- agent_api::transcript::tests agent::resume_tests plan_replay store::tests --test-threads=2` | 92 Core and 20 ACP cases passed. |
| `cargo clippy --locked --jobs 1 -p aster-effect --all-targets --no-deps` | Passed with no diagnostics. |
| `cargo fmt --all -- --check` and `git diff --check` | Passed. |

## End-to-end verification

The staged CLI and ACP binaries reported paired source digest
`648edc2cea6803f214b901243d35996538f924f8`.
The arm64 Linux build used the Zig linker and staged embedding assets.
An arm64 Linux Bubblewrap container ran the two test executables
through `/dev/ptmx` with `--test-threads=2`.
[Linux build and staging setup](../2026-12-12-search-mailbox/OUTCOME.md#runtime-verification)

```sh
cargo build --locked --target aarch64-unknown-linux-musl --jobs 1 \
  -p aster -p aster-acp --no-default-features \
  --features aster/jemalloc,aster/confine-noop,aster-acp/svg-png,aster-acp/account-import \
  --bin aster --bin aster-acp --test shipped_tui_e2e --test tui_913_hermetic
```

Linux passed 59 shipped and 15 portable cases. The shipped suite
initially ignored two cases. Running
`shipped_tui_e2e goal_setup::goal_setup_deadline_returns_control_and_preserves_the_goal --exact --ignored --test-threads=1`
separately passed in 121.59 seconds.

macOS 27.2 arm64 built the pair with
`cargo build --locked --jobs 1 -p aster -p aster-acp --bin aster --bin aster-acp`.
The test run used the staged `ASTER_TUI_BIN` and `ASTER_ACP_BIN`.

```sh
RUST_MIN_STACK=8388608 cargo test --locked --jobs 1 -p aster-acp \
  --test shipped_tui_e2e --test tui_913_hermetic -- --test-threads=2
```

macOS passed 59 shipped and 15 portable cases. The shipped suite
initially ignored two cases. The separate deadline case passed in
121.98 seconds. Each platform passed 75 cases, including session
recovery, loading a failed selection again, and paging through
Fullscreen history across a resize.

## Formal verification

After both platforms completed end-to-end verification, the pinned
dmoka/skills `model-check-design.sh <model> --workers 1` runner passed
both bounds on nine models, totaling 18 runs. The existing seven frozen
models passed `anchors.sh` and `freeze.sh check`.
`escape-hatches.sh HEAD specs/tla verification` reported zero.
[Pinned dmoka/skills revision](https://github.com/dmoka/skills/tree/d1006e14b02b3aa8ea2c4e7532eeeb6db1b41ede)

The provisional Core append model checks a serial log with batches of up
to two valid records. It covers ordered growth, idempotent retries,
rejected conflicts, and the fact-count limit. `anchors.sh` passed.
The bounds of two and three records exhausted 1,334 and 18,178
distinct states with deadlock checking and empty state queues.
[Core append model](../../../../specs/tla/CoreFactAppend.tla)

| `able-to-fail.sh` mutation | Observed counterexample |
| --- | --- |
| Accept any matching row as an exact retry | A batch mixing a previously committed row and a new row is incorrectly accepted as a retry. |
| Replace the log with a successful new batch | The successful append discards the previous log prefix. |

`bmc-run.sh <log> kani-driver --harness <harness> --exact --output-format terse <source>`
also verified the ACP frame-size proof with five of five cover points
and the Core Git worktree proof with three of three cover points.

## Explicitly not claimed

- The benchmark covers append on a synthetic persisted log. Full
  session latency and memory are outside that measurement.
- The append model covers serialized decisions with finite inputs.
  Byte-cap compaction and file reopening are verified by the real
  Rust integration tests. The provisional model awaits independent
  review.
- Windows ConPTY and the live-provider case remain unverified.
  This host lacks full Xcode for the root workspace Capture build.
