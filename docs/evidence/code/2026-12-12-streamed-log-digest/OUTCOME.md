# Stream Core fact-log digests

The fact-log cut now sends compact JSON directly into a small buffered
SHA-256 writer, removing the temporary serialized payload string. It
writes the decimal sequence, kind, key, optional cause, compact JSON
payload, and `0xff` separator in the order existing checkpoints
expect. The golden vectors were captured from the previous Rust
implementation and cover empty input, mixed JSON values, UTF-8,
escaping, buffered writes, and the maximum sequence value.
[Digest implementation](../../../../crates/effect/src/fact.rs)
[Compatibility fixture](../../../../crates/effect/tests/store_rules.rs)

## Measurement

The Rust 1.97.1 probe used the previous and current `aster-effect`
libraries from `cargo build --locked --jobs 1 -p aster-effect`.
Both versions ran on macOS arm64. The compact fixture had 4,096
small records. The large fixture had one JSON text field with
6,800,000 source bytes, including UTF-8 and characters escaped in
JSON. The probe ran 55 and seven samples respectively after one
warmup. `/usr/bin/time -l` measured peak resident bytes for the
large-fixture process.

| Run | Large peak resident bytes | Compact median | Large median |
| --- | --- | --- | --- |
| Previous 1 | 72,122,368 | 17.622 ms | 370.681 ms |
| Current 1 | 15,761,408 | 15.516 ms | 375.473 ms |
| Current 2 | 15,761,408 | 15.554 ms | 380.245 ms |
| Previous 2 | 72,122,368 | 18.197 ms | 378.779 ms |

Peak resident memory fell by about 56.4 MB. Other verification jobs
ran concurrently, and the large-fixture timings overlap. The two
implementations returned matching digests for both timed fixtures
and the four golden prefixes.

## Verification

| Check | Observed result |
| --- | --- |
| `RUST_MIN_STACK=8388608 cargo test --locked --jobs 1 -p aster-effect -- --test-threads=2` | 116 unit and 76 integration cases passed, with one unit case ignored. The golden digest regression and all five byte-limit compaction cases passed. |
| `cargo fmt --all -- --check` and `git diff --check` | Passed. |
| `cargo clippy --locked --jobs 1 -p aster-effect --all-targets --no-deps` | Passed with no diagnostics. |

## End-to-end verification

The staged CLI and ACP pairs reported source digest
`2aaff2426f6df8f8ab47920964f0949876e66297`. macOS 27.2 arm64 built
the pair with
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

On macOS, `ASTER_TUI_BIN` and `ASTER_ACP_BIN` selected the staged pair
for the following command. Linux ran the corresponding test
executables with `--test-threads=2`.

```sh
RUST_MIN_STACK=8388608 cargo test --locked --jobs 1 -p aster-acp \
  --test shipped_tui_e2e --test tui_913_hermetic -- --test-threads=2
```

| Platform | Shipped suite | Portable suite |
| --- | --- | --- |
| macOS arm64 | 59 passed, 2 ignored in 133.23 s | 15 passed in 10.00 s |
| Linux arm64 | 59 passed, 2 ignored in 132.78 s | 15 passed in 10.59 s |

Both platforms passed durable session recovery, historical tool
replay, prefix forking, and Fullscreen history paging across resize.

Running `shipped_tui_e2e goal_setup::goal_setup_deadline_returns_control_and_preserves_the_goal --exact --ignored --test-threads=1`
separately passed in 122.02 seconds on macOS and 121.50 seconds on
Linux. Each platform passed 75 cases including that run.

## Formal verification

After both end-to-end runs, the pinned dmoka/skills
`model-check-design.sh <model> --workers 1` runner passed two bounds
on each of twelve models. The seven frozen models passed their
anchor and freeze checks. `escape-hatches.sh HEAD specs/tla verification`
reported zero escape hatches.
[Pinned dmoka/skills revision](https://github.com/dmoka/skills/tree/d1006e14b02b3aa8ea2c4e7532eeeb6db1b41ede)

The provisional log-cut model passed `anchors.sh`. It compares the
buffered stream for two records with the legacy sequence of symbolic
bytes. It checks bounded buffering, byte order across records, and
delivery of the final buffered bytes. Capacities of two and three
abstract bytes each reached 896 distinct states with all actions
enabled, deadlock checking, and empty state queues.
[Log-cut model](../../../../specs/tla/CoreLogCutStream.tla)

| `able-to-fail.sh` mutation | Observed invariant failure |
| --- | --- |
| Omit the record separator | `BufferedBytesFollowLegacyFraming` |
| Skip sending the last buffered bytes when finalizing | `CompletedDigestIncludesEveryByte` |

`bmc-run.sh <log> kani-driver --harness <harness> --exact --output-format terse <source>`
verified the existing ACP frame-size proof with five of five covers
and the Core Git worktree proof with three of three covers.

## Explicitly not claimed

- The memory measurement covers digest calculation on a synthetic
  log. Session resume and rendering are exercised by the PTY suites.
- The provisional model checks symbolic bytes sent to SHA-256 at
  finite bounds. The Rust regression checks actual persisted
  digest compatibility. The model awaits independent review.
- Native Windows ConPTY and the live-provider case remain unverified.
  The complete root workspace check requires full Xcode for Capture.
