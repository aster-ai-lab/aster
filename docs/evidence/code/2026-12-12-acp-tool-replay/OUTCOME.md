# Index tool results during ACP history replay

ACP now indexes the first result for each tool call ID and generates
notifications in the recorded call order. It moves the stored output
into the last notification that uses it. A repeated call ID gets the
same output on every occurrence. The replay preallocates the
notification buffer and shares the call ID between the call and its
result. A regression checks reordered results, repeat IDs, the
unsettled call status, and output buffer reuse.
[Replay implementation](../../../../crates/code/acp/src/agent/extensions.rs)
[Replay regression](../../../../crates/code/acp/src/agent/plan_replay_tests.rs)

## Measurement

A standalone Rust 1.97.1 probe compiled the exact before and after
replay functions with `rustc --edition 2021 -O` on macOS arm64.
It used the same workspace Core, ACP, and Serde JSON artifacts and the
same tool-rendering functions. Each fixture supplied results in reverse
call order. The probe checked call order, status, output bytes, and the
output pointer. The timing covers construction of the notifications.

| Calls | Output per call | Previous medians | Current medians |
| --- | --- | --- | --- |
| 4 | 64 bytes | 5.958 / 5.333 µs | 7.750 / 5.958 µs |
| 1,024 | 64 bytes | 2.107 / 2.087 ms | 0.868 / 0.877 ms |
| 4,096 | 64 bytes | 26.783 / 23.422 ms | 3.447 / 3.479 ms |
| 256 | 32 KiB | 1.644 / 1.468 ms | 1.395 / 1.274 ms |

The runs alternated previous, current, current, previous while other
verification jobs were active. Each run collected 98, 22, 10, and five
samples respectively after the first three calls to the replay
function. The four-call case took up to about two additional
microseconds in these runs. For 256 large outputs, peak resident bytes
were 25,608,192 and 25,640,960 before and 17,088,512 in both current
runs. Every uniquely matched output reused its buffer in the current
probe. A separate `cmp` verified byte-identical serialized ACP
notifications for all 256 calls and 256 results in that fixture.

## Verification

| Check | Observed result |
| --- | --- |
| `RUST_MIN_STACK=8388608 cargo test --locked --jobs 1 -p aster-acp --lib replay_keeps_tool_result_order_and_moves_the_last_use_of_each_output -- --test-threads=1` with the previous implementation | Failed at the allocation identity assertion. |
| `RUST_MIN_STACK=8388608 cargo test --locked --jobs 1 -p aster-acp --lib -- plan_replay agent::resume_tests --test-threads=2` | 21 passed, including the new regression. |
| Fresh ACP unit executable with `RUST_MIN_STACK=8388608` and `--test-threads=1 --quiet` | 594 passed, 0 failed, and 10 ignored in 144.63 seconds. |
| `cargo fmt --all -- --check` and `git diff --check` | Passed. |
| `cargo clippy --locked --jobs 1 -p aster-acp --all-targets --no-deps` | Passed with existing warnings, including the size difference between the replay notification variants. |

## End-to-end verification

The staged CLI and ACP binaries reported paired source digest
`edb966178c68f18df8f8bafe8d8293792cd58da4`. macOS 27.2 arm64 built
the pair with
`cargo build --locked --jobs 1 -p aster -p aster-acp --bin aster --bin aster-acp`.
An arm64 Linux Bubblewrap container ran against the Zig-linked
musl pair through `/dev/ptmx`.
[Linux build and artifact staging](../2026-12-12-search-mailbox/OUTCOME.md#runtime-verification)

```sh
cargo build --locked --target aarch64-unknown-linux-musl --jobs 1 \
  -p aster -p aster-acp --no-default-features \
  --features aster/jemalloc,aster/confine-noop,aster-acp/svg-png,aster-acp/account-import \
  --bin aster --bin aster-acp --test shipped_tui_e2e --test tui_913_hermetic
```

On macOS, `ASTER_TUI_BIN` and `ASTER_ACP_BIN` selected the staged pair
for the following command. The Linux container ran the two
corresponding test executables with `--test-threads=2`.

```sh
RUST_MIN_STACK=8388608 cargo test --locked --jobs 1 -p aster-acp \
  --test shipped_tui_e2e --test tui_913_hermetic -- --test-threads=2
```

| Platform | Shipped suite | Portable suite |
| --- | --- | --- |
| macOS arm64 | 59 passed, 2 ignored in 153.69 s | 15 passed in 9.18 s |
| Linux arm64 | 59 passed, 2 ignored in 143.22 s | 15 passed in 12.28 s |

Both platforms passed session recovery, historical tool replay, and
Fullscreen history paging and search across resize.

Running `shipped_tui_e2e goal_setup::goal_setup_deadline_returns_control_and_preserves_the_goal --exact --ignored --test-threads=1`
separately passed in 121.98 seconds on macOS and 121.49 seconds on
Linux. Each platform passed 75 cases including that run.

## Formal verification

After both end-to-end runs, the pinned dmoka/skills
`model-check-design.sh <model> --workers 1` runner passed two bounds
on each of ten models. The seven frozen models passed their anchor
and freeze checks. `escape-hatches.sh HEAD specs/tla verification`
reported zero escape hatches.
[Pinned dmoka/skills revision](https://github.com/dmoka/skills/tree/d1006e14b02b3aa8ea2c4e7532eeeb6db1b41ede)

`AcpToolReplay` passed `anchors.sh` and checked entries with up to
three calls and three results. A result index represents its
status and output. The model checks first-result selection, output
availability through the final matching call, and emission in call
order. Two and three distinct tool IDs yielded 1,245 and 9,760
distinct states with deadlock checking and empty state queues.
[ACP tool replay model](../../../../specs/tla/AcpToolReplay.tla)

| `able-to-fail.sh` mutation | Observed invariant failure |
| --- | --- |
| Overwrite the indexed result when its ID repeats | `IndexedResultsRetainFirstMatch` |
| Consume the output on the first matching call | `PendingCallsRetainTheirOutput` |

`bmc-run.sh <log> kani-driver --harness <harness> --exact --output-format terse <source>`
verified the existing ACP frame-size proof with five of five covers
and the Core Git worktree proof with three of three covers.

## Explicitly not claimed

- The measurements cover synthetic tool batches and ACP notification
  construction. They exclude session loading and terminal paint.
- The new model covers one bounded entry. The Rust regression checks
  actual output allocation identity, preview behavior is exercised by
  the replay and PTY suites, and the model awaits independent review.
- Windows ConPTY and the live-provider case remain unverified. This
  host has the Command Line Tools for Xcode. The full workspace check
  requires Xcode for the Capture build.
