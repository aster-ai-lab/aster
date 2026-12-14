# Read the Core fact log one record at a time

The normal fact-log read now retains one reusable JSONL record buffer
alongside the parsed facts. It previously held a separate copy of the
entire source file while parsing. The buffered reader can read one byte
beyond the opened file length to detect growth, and each record read
allows room for a CRLF delimiter. The read checks the observed length
and the open file's identity before returning facts.
[Implementation](../../../../crates/effect/src/log.rs)

The append regression covers a CRLF record spanning several buffers
with UTF-8 text and a final record without a newline. It verifies the
original prefix bytes, the inserted separator, sequence order, cause,
and reopening. The existing size limit, corrupt log, and compaction
tests also exercise the reader.
[Reader regression](../../../../crates/effect/src/log/security_tests.rs)

## Measurement

On macOS arm64, a Rust 1.97.1 probe used the previous and current
`aster-effect` libraries built by
`cargo build --locked --jobs 1 -p aster-effect`. Each process read or
appended to the same 12,715,560-byte JSONL fixture with 768 UTF-8
records. A separate one-read process measured peak resident bytes
with `/usr/bin/time -l`. Read and append each used 22 timing samples
after three warmup calls. The probe checked the record count, keys,
and UTF-8 payload.

| Run | One-read peak resident bytes | Read median | Append median |
| --- | --- | --- | --- |
| Previous 1 | 35,143,680 | 65.539 ms | 64.910 ms |
| Current 1 | 16,351,232 | 57.701 ms | 61.885 ms |
| Current 2 | 16,367,616 | 59.003 ms | 62.632 ms |
| Previous 2 | 35,160,064 | 59.558 ms | 61.932 ms |

The single-read peak fell by about 18.8 MB. Timing varied with
verification jobs active on the same host. Both before-and-after pairs
produced byte-identical logs after 25 appends, as confirmed by `cmp`.

## Verification

| Check | Observed result |
| --- | --- |
| `RUST_MIN_STACK=8388608 cargo test --locked --jobs 1 -p aster-effect -- --test-threads=2` | 116 unit and 75 integration cases passed, with one unit case ignored. All five byte-limit compaction cases passed. |
| `cargo fmt --all -- --check` and `git diff --check` | Passed. |
| `cargo clippy --locked --jobs 1 -p aster-effect --all-targets --no-deps` | Passed with no diagnostics. |

## End-to-end verification

The freshly staged CLI and ACP binaries reported paired source digest
`aafd4e07d7712371d58f51b0fb5c46b8e7288599`. On macOS 27.2 arm64 the
pair was built with
`cargo build --locked --jobs 1 -p aster -p aster-acp --bin aster --bin aster-acp`.
The Linux arm64 build used Zig and staged the embedding assets.
The separate arm64 Linux Bubblewrap container ran the staged
binaries through `/dev/ptmx`.
[Linux build and artifact staging](../2026-12-12-search-mailbox/OUTCOME.md#runtime-verification)

```sh
cargo build --locked --target aarch64-unknown-linux-musl --jobs 1 \
  -p aster -p aster-acp --no-default-features \
  --features aster/jemalloc,aster/confine-noop,aster-acp/svg-png,aster-acp/account-import \
  --bin aster --bin aster-acp --test shipped_tui_e2e --test tui_913_hermetic
```

The macOS command ran with the staged `ASTER_TUI_BIN` and
`ASTER_ACP_BIN`. Linux used the corresponding test executables
with `--test-threads=2`.

```sh
RUST_MIN_STACK=8388608 cargo test --locked --jobs 1 -p aster-acp \
  --test shipped_tui_e2e --test tui_913_hermetic -- --test-threads=2
```

| Platform | Shipped suite | Portable suite |
| --- | --- | --- |
| macOS arm64 | 59 passed, 2 ignored in 135.10 s | 15 passed in 12.73 s |
| Linux arm64 | 59 passed, 2 ignored in 132.81 s | 15 passed in 11.24 s |

Both platforms passed durable session recovery, historical tool replay,
and paging through Fullscreen history across a resize.

The separate invocation of
`shipped_tui_e2e goal_setup::goal_setup_deadline_returns_control_and_preserves_the_goal --exact --ignored --test-threads=1`
passed in 122.09 seconds on macOS and 121.48 seconds on Linux. Each
platform passed 75 cases including that run.

## Formal verification

After both end-to-end runs, the pinned dmoka/skills
`model-check-design.sh <model> --workers 1` runner passed two bounds
on each of eleven models. The seven frozen models passed their anchor
and freeze checks. `escape-hatches.sh HEAD specs/tla verification`
reported zero escape hatches.
[Pinned dmoka/skills revision](https://github.com/dmoka/skills/tree/d1006e14b02b3aa8ea2c4e7532eeeb6db1b41ede)

The provisional fact-log reader model passed `anchors.sh`. It
compares bounded record reads with the original whole-file split and
checks both byte budgets and the final delimiter state. Record bounds
of two and three abstract bytes visited 3,920 and 14,500 distinct
states with deadlock checking enabled and empty queues.
[Fact-log reader model](../../../../specs/tla/CoreFactLogRead.tla)

| `able-to-fail.sh` mutation | Observed invariant failure |
| --- | --- |
| Allow one delimiter byte instead of two | `ValidFramingIsNeverRefused` caught the refusal of a maximum-sized CRLF record. |
| Accept EOF regardless of the byte count | `AcceptedReadMatchesFullFile` caught an accepted short read. |

`bmc-run.sh <log> kani-driver --harness <harness> --exact --output-format terse <source>`
verified the existing ACP frame-size and Core Git worktree proofs with
five of five and three of three covers respectively.

## Explicitly not claimed

- The peak-memory comparison measures one read of a synthetic fact
  log. End-user session resume latency and terminal paint were tested
  for behavior through PTY.
- The provisional model covers finite byte framing and length
  accounting. UTF-8, JSON, and file-handle checks are exercised in the
  Rust suites. The model awaits independent review.
- Native Windows ConPTY and the live-provider case remain unverified.
  The complete root workspace check requires full Xcode for Capture.
