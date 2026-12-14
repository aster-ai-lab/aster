# Reduce session recovery allocations

Core streams compact JSON into the existing domain-separated SHA-256
calculation with a buffer capped at 128 bytes. This removes the serialized document
buffer from transcript entry and snapshot hashing. The compatibility test
compares the streamed digest with the digest of the existing compact encoding,
including escaped text and nested checkpoint metadata.

ACP consumes each projected transcript entry during replay. It transfers the
owned user, assistant, tool narration and tool reasoning strings into their
ACP notifications. The message regression checks allocation identity for both
user and assistant text. The replay assertions continue to check the wire
metadata, tool status, plan projection and display-only legacy entries.

## Measurement

A standalone Rust 1.97.1 probe compiled the previous and current Core
digest modules with `rustc --edition 2024 -O` and the same workspace Serde,
serde_json and SHA-256 dependencies. The source payload was a tuple with a
string containing repeated Chinese characters, line breaks, a backslash and
a quote. It exercised 24 MiB of source text for a snapshot-sized value and
32 KiB for an entry-sized value.

The processes ran on macOS arm64 in previous, current, current, previous
order while the workspace verification builds were active. Each process
timed five snapshot-sized digests and 101 entry-sized digests. Every
repetition returned the same digest as the warmup. `/usr/bin/time -l`
reported the peak resident memory of the snapshot-sized process.

| Run | Peak resident bytes | Snapshot median | Entry median |
| --- | --- | --- | --- |
| Previous 1 | 208,945,152 | 887.636 ms | 1.271 ms |
| Current 1 | 27,197,440 | 968.001 ms | 1.281 ms |
| Current 2 | 27,197,440 | 1,039.827 ms | 1.288 ms |
| Previous 2 | 208,945,152 | 1,130.184 ms | 1.549 ms |

The two versions returned matching digests for both values. Peak resident
memory fell by 87 percent in the large fixture. The timing ranges overlap
across versions under this load.

## Verification

| Check | Observed result |
| --- | --- |
| `RUST_MIN_STACK=8388608 cargo test --locked --jobs 1 -p aster-core -p aster-acp --lib -- content_digest agent_api::transcript::tests plan_replay agent::resume_tests store::tests --test-threads=2` | 103 Core and 20 ACP passed. The digest compatibility and text allocation tests both passed. |
| Fresh Core unit executable from `crates/code/core` with `RUST_MIN_STACK=8388608` and `--quiet --test-threads=2` | 6,211 passed, 0 failed and 35 ignored in 831.15 seconds. |
| Fresh ACP unit executable from `crates/code/acp` with `RUST_MIN_STACK=8388608` and `--quiet --test-threads=1` | 593 passed, 0 failed and 10 ignored in 171.10 seconds. |
| `cargo fmt --all -- --check` and `git diff --check` | Passed. |
| `cargo clippy --locked --jobs 1 -p aster-core -p aster-acp --all-targets --no-deps` | Passed with existing warnings. In the touched files Clippy reported the existing size difference between the two `ReplayNotification` variants. |

Linux arm64 rebuilt the CLI and ACP with the release feature set, Zig
linker setup and embedding layout below. The pair reported source digest
`b08fc387d9e69b8915d80973319a9272258e67dc`. The binaries ran against
`/dev/ptmx` in the arm64 Bubblewrap container with hermetic fixtures.
[Linux build and staging setup](../2026-12-12-search-mailbox/OUTCOME.md#runtime-verification)

```sh
cargo build --locked --target aarch64-unknown-linux-musl --jobs 1 \
  -p aster -p aster-acp --no-default-features \
  --features aster/jemalloc,aster/confine-noop,aster-acp/svg-png,aster-acp/account-import \
  --bin aster --bin aster-acp --test shipped_tui_e2e --test tui_913_hermetic
```

Linux ran `tui_913_hermetic --test-threads=2` and
`shipped_tui_e2e --test-threads=2` against the staged pair. All 14
portable cases and 59 shipped cases passed. The shipped suite initially
ignored two cases.
The separate invocation of
`shipped_tui_e2e goal_setup::goal_setup_deadline_returns_control_and_preserves_the_goal --exact --ignored --test-threads=1`
passed on the Linux pair in 121.53 seconds.

macOS 27.2 arm64 rebuilt and staged the same source digest with
`cargo build --locked --jobs 1 -p aster -p aster-acp --bin aster --bin aster-acp`.
The staged pair reported matching build IDs.
`RUST_MIN_STACK=8388608 cargo test --locked --jobs 1 -p aster-acp --test shipped_tui_e2e --test tui_913_hermetic -- --test-threads=2`
passed 59 shipped and 14 portable cases. The shipped suite initially
ignored two cases. The same isolated deadline invocation passed on
this pair in 122.55 seconds.

Both platforms exercised session reload, replay of messages and tools,
and history paging and search across terminal resize.

## Formal verification

After both PTY suites and the isolated deadline cases passed, the pinned
`model-check-design.sh <model> --workers 1` runner passed two bounds on
each of the seven retained models. Each model passed its anchor and
freeze check. `escape-hatches.sh HEAD specs/tla verification` reported
zero escape hatches. The [existing model evidence](../2026-12-12-search-scan-cancellation/OUTCOME.md#formal-verification)
records the properties and counterexamples.

`bmc-run.sh <log> kani-driver --harness <harness> --exact --output-format terse <source>`
verified `bmc_proofs::frame_size_matches_ndjson_limit` with 5 of 5 cover
points and `bmc_proofs::git_worktree_flag_survives_unreadable_prefix`
with 3 of 3 cover points. The Rust compatibility regression separately
compared the digest against the prior byte encoding.
[Pinned dmoka/skills revision](https://github.com/dmoka/skills/tree/d1006e14b02b3aa8ea2c4e7532eeeb6db1b41ede)

## Explicitly not claimed

- The memory measurement is for the hashing process on the synthetic
  payloads. The native PTY suites verify recovery behavior. Full recovery
  peak memory and latency were outside the measurement.
- The runtime qualification covered macOS and Linux arm64 with local
  fixtures. Windows ConPTY, the live-provider test, and the full
  Xcode-dependent workspace remain outside the runtime evidence.
