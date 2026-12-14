# Restore tool results in TUI history

ACP replay sent a terminal tool status in the call message before
sending the result update. The pager finalized that card on receipt
and queued the later update without a matching pending call. The new
PTY regression produced and persisted a read result, restarted Aster
with `--resume`, and found no matches for the result text with the
previous pair.

Replay now opens a pending card for calls with recorded results. The
result update sets its final status and supplies its output. A call
settled without a result is emitted as failed, and an unfinished call
with no result is emitted as pending. The replay tests cover all
three paths, including the existing ordered result projection.
[ACP replay](../../../../crates/code/acp/src/agent/extensions.rs)
[Pager tool tracker](../../../../crates/terminal/crates/codegen/aster-pager/src/acp/tracker.rs)
[Restart and search regression](../../../../crates/code/acp/tests/shipped_tui_e2e/recovery.rs)

## Verification

| Check | Observed result |
| --- | --- |
| `RUST_MIN_STACK=8388608 cargo test --locked --jobs 1 -p aster-acp --test shipped_tui_e2e recovery::shipped_tui_finds_historical_tool_output_after_reopening -- --exact --test-threads=1` against the previous staged pair `2aaff2426f6df8f8ab47920964f0949876e66297` | Failed after a successful live turn, persisted read output, and reopened session. The search showed `no matches`. |
| `RUST_MIN_STACK=8388608 cargo test --locked --jobs 1 -p aster-acp --lib -- plan_replay agent::resume_tests --test-threads=2` | 21 passed. |
| Fresh ACP unit executable with `RUST_MIN_STACK=8388608` and `--test-threads=1 --quiet` | 594 passed, 0 failed, and 10 ignored in 108.94 seconds. |
| `cargo fmt --all -- --check` and `git diff --check` | Passed. |
| `cargo clippy --locked --jobs 1 -p aster-acp --all-targets --no-deps` | Passed with existing warnings, including the size difference between the replay notification variants. |

## End-to-end verification

The fresh CLI and ACP pairs reported source digest
`f5cd94a7da6f1d1871c8af7b3de6b6ee018286d9`. macOS 27.2 arm64 built
both binaries with
`cargo build --locked --jobs 1 -p aster -p aster-acp --bin aster --bin aster-acp`.
An arm64 Linux Bubblewrap container ran the Zig-linked musl pair
through `/dev/ptmx`.
[Linux build and artifact staging](../2026-12-12-search-mailbox/OUTCOME.md#runtime-verification)

```sh
cargo build --locked --target aarch64-unknown-linux-musl --jobs 1 \
  -p aster -p aster-acp --no-default-features \
  --features aster/jemalloc,aster/confine-noop,aster-acp/svg-png,aster-acp/account-import \
  --bin aster --bin aster-acp --test shipped_tui_e2e --test tui_913_hermetic
```

The macOS command used the staged `ASTER_TUI_BIN` and
`ASTER_ACP_BIN`. The Linux container ran both corresponding test
executables with `--test-threads=2`.

```sh
RUST_MIN_STACK=8388608 cargo test --locked --jobs 1 -p aster-acp \
  --test shipped_tui_e2e --test tui_913_hermetic -- --test-threads=2
```

The new restart case passed on both hosts. After a live read and a
process exit, `--resume` restored one search match for the
persisted read result in Fullscreen mode.

| Platform | Shipped suite | Portable suite |
| --- | --- | --- |
| macOS arm64 | 60 passed, 2 ignored in 134.88 s | 15 passed in 9.87 s |
| Linux arm64 | 60 passed, 2 ignored in 137.14 s | 15 passed in 10.09 s |

Running `shipped_tui_e2e goal_setup::goal_setup_deadline_returns_control_and_preserves_the_goal --exact --ignored --test-threads=1`
separately passed in 122.02 seconds on macOS and 121.43 seconds on
Linux. Each platform passed 76 cases including that run.
