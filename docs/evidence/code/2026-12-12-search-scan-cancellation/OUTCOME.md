# Cancel superseded history searches

History search now checks whether a request is still current before each
entry and after every 256 regex matches within an entry. Editing the
query replaces the pending request. Closing the search clears the pending
request and invalidates the active generation. A scan that observes either
change abandons its partial matches. The UI checks the generation and
query again when accepting a completed result.

The new unit cases submit a replacement while scanning one dense entry
and close the mailbox after the first of two entries has been scanned.
Both interrupted scans return the cancellation outcome. The replacement
case also checks the match and byte range of the latest query.

## Measurement

A standalone Rust probe linked directly against the Pager development
library on macOS arm64 with Rust 1.97.1. It built an index for two user
messages, one containing two million occurrences of `x` and the other
containing one occurrence of `rare delimiter`. Each sample warmed the
index with the literal query `rare delimiter`, started the regex query
`x`, waited 15 ms and confirmed the scan had yet to publish. It then
resubmitted `rare delimiter`, polling every 100 µs until that query was
accepted and checking that it returned exactly one match. The timing
starts after the second submission. Each process collected seven samples.

The probe was compiled with `rustc --edition 2024 -O -L dependency=target/debug/deps --extern aster_pager=<pager-rlib> probe.rs`
for each version. The linked libraries came from the two working-tree
versions of the Pager crate.

The first baseline run reproduced a median of 334.479 ms. The first
updated run measured 15.513 ms. The alternating rerun took place while
terminal verification was in progress on the same host.

| Run | Median | Range |
| --- | --- | --- |
| Previous 1 | 494.369 ms | 452.285–588.762 ms |
| Updated 1 | 16.021 ms | 15.570–19.213 ms |
| Updated 2 | 16.116 ms | 15.446–22.089 ms |
| Previous 2 | 501.251 ms | 443.786–572.742 ms |

## Verification

The CLI and ACP were rebuilt in the current checkout and staged together.
Both binaries reported a matching build ID on each platform, with source
digest `fd8a215077f990c285ec0c1679daa9c8d5c16926`.

macOS 27.2 arm64 used
`cargo build --locked --jobs 1 -p aster -p aster-acp --bin aster --bin aster-acp`.
Linux aarch64 used the release features, Zig linker setup and embedding
layout from the previous run. The binaries ran under the arm64 Linux
kernel against `/dev/ptmx` in the Bubblewrap verification container.
[Linux build and artifact staging](../2026-12-12-search-mailbox/OUTCOME.md#runtime-verification)

```sh
cargo build --locked --target aarch64-unknown-linux-musl --jobs 1 \
  -p aster -p aster-acp --no-default-features \
  --features aster/jemalloc,aster/confine-noop,aster-acp/svg-png,aster-acp/account-import \
  --bin aster --bin aster-acp --test shipped_tui_e2e --test tui_913_hermetic
```

| Check | Observed result |
| --- | --- |
| `RUST_MIN_STACK=8388608 cargo test --locked --jobs 1 -p aster-pager --lib scrollback::search:: -- --test-threads=2` | 35 passed. |
| The same fresh Pager unit executable with `RUST_MIN_STACK=8388608` and `--test-threads=2` | 10,506 passed, 0 failed and 4 ignored in 58.61 seconds. |
| `cargo fmt --all -- --check` and `git diff --check` | Passed. |
| `cargo clippy --locked --jobs 1 -p aster-pager --all-targets --no-deps` | Passed with existing warnings. The changed Rust files had no diagnostics. |
| macOS `cargo test --locked --jobs 1 -p aster-acp --test shipped_tui_e2e --test tui_913_hermetic -- --test-threads=2` with the staged pair | 59 shipped and 14 portable passed, 0 failed. The shipped suite initially ignored two cases. |
| Linux arm64 staged `tui_913_hermetic --test-threads=2` and `shipped_tui_e2e --test-threads=2` | 14 portable and 59 shipped passed, 0 failed. The shipped suite initially ignored two cases. |
| `shipped_tui_e2e goal_setup::goal_setup_deadline_returns_control_and_preserves_the_goal --exact --ignored --test-threads=1` with each staged pair | One passed on each platform. Elapsed 121.95 seconds on macOS and 121.49 seconds on Linux. |

Both platforms passed the PTY cases for Fullscreen history paging and
resize, search with an invalid intermediate query, navigation across
match pages, and Minimal resize preserving terminal message history.

## Formal verification

The pinned dmoka/skills runners were invoked after the PTY and deadline
tests passed on both platforms. `model-check-design.sh <model> --workers 1`
and its run with the next larger configuration returned 14 passes
across seven models. Each model passed `anchors.sh <model> --repo "$PWD"`
and `freeze.sh check <model>`. The anchor baseline was
`c678c052fd9ca13c8b00e5214a8fd3a7d951b541`.
`escape-hatches.sh HEAD specs/tla verification` found zero escape hatches.
[Pinned dmoka/skills revision](https://github.com/dmoka/skills/tree/d1006e14b02b3aa8ea2c4e7532eeeb6db1b41ede)

The mailbox model now includes cancellation and the final scan checkpoint.
Publication can still race with a replacement after that checkpoint.
The model therefore retains the UI's final check when applying a result.
The mailbox checks explored 77 distinct states at bound 2 and 249 at
bound 3. The queues drained, all ten actions were enabled at least once,
and deadlock checking remained enabled.

For each existing mailbox invariant, `able-to-fail.sh` changed the
corresponding transition in a separate copy and reported the indicated
violation.

| Changed transition in the copy | Violation |
| --- | --- |
| Append a request instead of replacing the slot at line 42. | `OnePendingRequest` |
| Omit the wake notification at line 49. | `PendingRequestHasWake` |
| Remove the generation guard at line 92. | `AppliedResultWasCurrent` |
| Retain pending work on close at line 100. | `ClosedMailboxIsEmpty` |

Removing the cancellation transition in another copy produced a
deadlock after submit, notify, receive, take and close, leaving the
claimed scan active. The Rust regression closes the mailbox after the
scan begins and observes cancellation at the next entry boundary.

`bmc-run.sh <log> kani-driver --harness <harness> --exact --output-format terse <source>`
verified `bmc_proofs::frame_size_matches_ndjson_limit` with five of five
cover points and `bmc_proofs::git_worktree_flag_survives_unreadable_prefix`
with three of three cover points.

## Explicitly not claimed

- The benchmark measures settlement of the replacement query on a
  synthetic dense history. Each call into the regex iterator still runs
  to completion before the next cancellation checkpoint.
- The native PTY runs used local fixtures and excluded the separately
  configured live-model test.
- The staged binaries were qualified on macOS and Linux arm64. Windows
  ConPTY and the full Xcode-dependent workspace remain outside this
  runtime evidence.
- The model checks span finite generation bounds. The Rust regression
  tests exercise the actual scan checkpoints.
