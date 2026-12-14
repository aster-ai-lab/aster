# Preserve the history export destination

The shipped Linux arm64 baseline reported success after replacing an
unrelated file whose name contained U+FFFD. The requested filename
contained a native byte without a UTF-8 representation and was absent
after the command. The fixture used an isolated home, one persisted
session, and one pre-existing file under a temporary output directory.

The CLI and interactive transcript export now share destination
resolution. Text paths retain tilde expansion. Other paths pass through
as native paths. The end-to-end regression checks the exact destination,
preservation of the unrelated file, raw assistant Markdown, and the
output bytes for both file mode and stdout. The Linux fixture includes
the native filename byte. The macOS run exercises a Unicode filename.
Both use a directory containing spaces and Chinese characters.

The Markdown encoder now borrows user text and raw assistant source
when appending them to the document. CLI export and interactive
clipboard export iterate the scrollback entries directly. The
interactive file writer retains its existing bounded output queue.

## Measurement

A Rust 1.97.1 probe on macOS arm64 linked the previous and current
development libraries with
`rustc --edition 2024 -O -L dependency=target/debug/deps --extern aster_pager=<pager-rlib> probe.rs`.
Each process called the actual Markdown encoder on one user message
containing 26,000,000 UTF-8 source bytes. Both versions produced
26,000,008 bytes, including the heading and the existing whitespace trim.
`/usr/bin/time -l` measured the whole probe's peak resident memory.

| Run | Peak resident bytes | Encoder elapsed |
| --- | --- | --- |
| Previous 1 | 84,967,424 | 4.268 ms |
| Current 1 | 58,998,784 | 1.846 ms |
| Current 2 | 58,998,784 | 1.922 ms |
| Previous 2 | 84,967,424 | 3.778 ms |

## Verification

| Check | Observed result |
| --- | --- |
| Previous staged Linux pair, `aster export fixture <native-path>` | Reported success. The requested file was absent and the unrelated file at the replacement-character path was overwritten. |
| `RUST_MIN_STACK=8388608 cargo test --locked --jobs 1 -p aster-pager --lib -- transcript scrollback::export --test-threads=2` | 43 passed. |
| Fresh Pager unit executable with `RUST_MIN_STACK=8388608` and `--test-threads=2 --quiet` | 10,506 passed, 0 failed and 4 ignored in 35.89 seconds. |
| `cargo fmt --all -- --check` and `git diff --check` | Passed. |
| `cargo clippy --locked --jobs 1 -p aster-pager -p aster-acp --all-targets --no-deps` | Passed with existing warnings. Clippy reported no diagnostics on the changed lines. |
| Linux aarch64 staged `shipped_tui_e2e <case> --exact --test-threads=1` | The four cases listed as failed before the container connection closed each passed in isolation with the same pair. |

The initial macOS attempt and its first relink ran out of disk space.
The retry passed after regenerable build artifacts were reclaimed.
The initial Linux run ended with a Docker connection error. Results
below use the fresh container run against the same staged binaries.
Its isolated checks covered the agent session wire, ask-user and edit
interaction, background recovery, and bash symlink recovery.

The pairs were rebuilt from the current checkout and staged together.
Each pair reported matching build IDs, with source digest
`2b94d2d93f04c02be3c933feb7b1b05e708dfb47`.

macOS 27.2 arm64 used
`cargo build --locked --jobs 1 -p aster -p aster-acp --bin aster --bin aster-acp`.
Linux aarch64 used the release features and staged embeddings below.
The test container drove the binaries through `/dev/ptmx`.
[Linux Zig and staging setup](../2026-12-12-search-mailbox/OUTCOME.md#runtime-verification)

```sh
cargo build --locked --target aarch64-unknown-linux-musl --jobs 1 \
  -p aster -p aster-acp --no-default-features \
  --features aster/jemalloc,aster/confine-noop,aster-acp/svg-png,aster-acp/account-import \
  --bin aster --bin aster-acp --test shipped_tui_e2e --test tui_913_hermetic
```

The Linux retry ran `tui_913_hermetic --test-threads=2` and
`shipped_tui_e2e --test-threads=2`. It passed 15 portable and 59 shipped
cases. The shipped suite initially ignored two cases.

The macOS run used
`RUST_MIN_STACK=8388608 cargo test --locked --jobs 1 -p aster-acp --test shipped_tui_e2e --test tui_913_hermetic -- --test-threads=2`.
It passed 59 shipped and 15 portable cases, with two initially ignored
in the shipped suite. The new CLI regression passed on both platforms.

The separate invocation of
`shipped_tui_e2e goal_setup::goal_setup_deadline_returns_control_and_preserves_the_goal --exact --ignored --test-threads=1`
passed on Linux in 121.73 seconds and on macOS in 122.51 seconds.

## Formal verification

After both end-to-end runs and the isolated deadline cases passed,
`model-check-design.sh <model> --workers 1` passed both bounds on each
of the seven retained models. All seven passed their anchor and freeze
checks. `escape-hatches.sh HEAD specs/tla verification` reported zero
escape hatches.

`bmc-run.sh <log> kani-driver --harness <harness> --exact --output-format terse <source>`
verified the ACP frame-size proof with 5 of 5 cover points and the
bounded Git worktree proof with 3 of 3 cover points. The filename and
Markdown contracts were checked by the native CLI regression.
[Pinned dmoka/skills revision](https://github.com/dmoka/skills/tree/d1006e14b02b3aa8ea2c4e7532eeeb6db1b41ede)

## Explicitly not claimed

- The encoder benchmark covers one synthetic message in a standalone
  process. Replay, rendering, and filesystem I/O have separate costs.
- The platform run covered macOS and Linux arm64 with local fixtures.
  Windows ConPTY, the live-provider test, and the full Xcode-dependent
  workspace remain outside this verification.
