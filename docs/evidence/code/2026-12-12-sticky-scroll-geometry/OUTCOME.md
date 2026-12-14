# Keep sticky prompt geometry consistent during history navigation

Two regressions failed against the previous Pager code. A prompt between
two growing messages was recorded at row 20 when its entry started at
row 8. A growing message outside the selected turn expanded that turn's
scroll extent from 28 rows to 41. Both cases exercise the normal
`prepare_layout` path in the Pager.

Incremental layout now takes each sticky prompt's position from its own
cached entry. It computes the visible scroll extent from the current
range's endpoints and includes the final entry's trailing gap.
Navigation borrows the cached prompt descriptors when their coordinates
already match the view and uses binary searches to select the relevant
prompts. Sticky lookup starts at the nearest preceding coordinate.

## Measurement

A Rust 1.97.1 probe on macOS arm64 linked each version of the Pager
development library with
`rustc --edition 2024 -O -L dependency=target/debug/deps --extern aster_pager=<pager-rlib> probe.rs`.
It loaded 100, 5,000 or 30,000 turns, each with a prompt and a
one-line system block. With the viewport at 92 columns by 28 rows,
it positioned the top at one quarter of the history and warmed the
layout. Each run timed `prepare_layout` and `sticky_layout` over
211 samples at four nearby scroll offsets. Four initial samples were
discarded before recording the 211.

The preliminary baseline run measured 743.750 µs at 60,000 entries.
During the alternating run, verification was active on the same host.
The table reports the medians from both repetitions of each version.

| Entries | Previous 1 | Current 1 | Current 2 | Previous 2 |
| --- | --- | --- | --- | --- |
| 200 | 101.708 µs | 95.500 µs | 94.959 µs | 106.375 µs |
| 10,000 | 418.750 µs | 101.416 µs | 98.292 µs | 405.000 µs |
| 60,000 | 2,147.834 µs | 94.125 µs | 99.084 µs | 1,929.292 µs |

## Verification

| Check | Observed result |
| --- | --- |
| `cargo test --locked --jobs 1 -p aster-pager --lib sticky_prompt_between_growing_entries_uses_its_own_shift -- --test-threads=1` against the previous layout code | Failed at descriptor row 20 versus entry row 8. |
| `cargo test --locked --jobs 1 -p aster-pager --lib growth_outside_single_turn_keeps_its_scroll_extent -- --test-threads=1` against the previous layout code | Failed at actual extent 41 versus expected extent 28. |
| `RUST_MIN_STACK=8388608 cargo test --locked --jobs 1 -p aster-pager --lib -- scrollback::sticky:: scrollback::state::layout::tests --test-threads=2` | 93 passed, including both regressions. |
| Fresh Pager unit executable with `RUST_MIN_STACK=8388608` and `--test-threads=2 --quiet` | 10,508 passed, 0 failed and 4 ignored in 61.01 seconds. |
| `cargo fmt --all -- --check` and `git diff --check` | Passed. |
| `cargo clippy --locked --jobs 1 -p aster-pager --all-targets --no-deps` | Passed with existing warnings. The first attempt found direct indexing under the crate's indexing lint. The final code uses bounded reads, and Clippy reported no diagnostics in the changed files. |

Both platforms rebuilt the CLI and ACP from the current checkout
and staged the pair. The reported source digest was
`6eb8be441719134769011c537b3f67bb1d616b74`.
macOS 27.2 arm64 used
`cargo build --locked --jobs 1 -p aster -p aster-acp --bin aster --bin aster-acp`.
Linux arm64 used the Zig linker setup and embedding layout recorded
below. The runtime suite drove the staged binaries through `/dev/ptmx`
in the arm64 Linux Bubblewrap container.
[Linux build and artifact staging](../2026-12-12-search-mailbox/OUTCOME.md#runtime-verification)

```sh
cargo build --locked --target aarch64-unknown-linux-musl --jobs 1 \
  -p aster -p aster-acp --no-default-features \
  --features aster/jemalloc,aster/confine-noop,aster-acp/svg-png,aster-acp/account-import \
  --bin aster --bin aster-acp --test shipped_tui_e2e --test tui_913_hermetic
```

Linux ran `tui_913_hermetic --test-threads=2` and
`shipped_tui_e2e --test-threads=2`. It passed 15 portable and 59 shipped
cases. The macOS command
`RUST_MIN_STACK=8388608 cargo test --locked --jobs 1 -p aster-acp --test shipped_tui_e2e --test tui_913_hermetic -- --test-threads=2`
passed the same counts. The shipped suite initially ignored two cases
on each platform.

Both runs exercised paging through Fullscreen history across a resize,
search across pages, and Minimal mode retaining terminal message history.
`shipped_tui_e2e goal_setup::goal_setup_deadline_returns_control_and_preserves_the_goal --exact --ignored --test-threads=1`
also passed on Linux in 121.70 seconds and macOS in 122.05 seconds.

## Formal verification

After the end-to-end tests, the pinned dmoka/skills
`model-check-design.sh <model> --workers 1` runner passed two bounds for
each of the seven existing models. The source-anchor and freeze checks
passed on the existing models.
`escape-hatches.sh HEAD specs/tla verification` reported zero escape hatches.
[Pinned dmoka/skills revision](https://github.com/dmoka/skills/tree/d1006e14b02b3aa8ea2c4e7532eeeb6db1b41ede)

The new [sticky geometry model](../../../../specs/tla/TuiStickyGeometry.tla)
assumes a settled layout with three two-entry turns, positive spans,
and fixed gaps. The answer spans can grow or shrink, and the view can
switch between all turns and an individual turn. The source-anchor
baseline is `c678c052fd9ca13c8b00e5214a8fd3a7d951b541`.
The two invariants are model assumptions pending separate human review.
Both bounds passed with deadlock checking and empty queues. Bound 2
explored 32 distinct states and bound 3 explored 108. Both actions ran
at each bound.

| Model invariant | `able-to-fail.sh` witness |
| --- | --- |
| `PromptCoordinatesMatchTheirEntries` | Increase both answer spans before and after the middle prompt by one row. Applying both changes to the middle prompt assigns row 4 to an entry at row 3. The Rust test reproduces the same error with streamed messages. |
| `ExtentMatchesTheCurrentView` | Select the third turn, then increase an answer span in the first turn. Adding the change to the visible extent gives 3 rows while the selected turn still spans 2. The Rust SingleTurn regression exercises this behavior with the real layout. |

`bmc-run.sh <log> kani-driver --harness <harness> --exact --output-format terse <source>`
also verified the ACP frame-size proof with five of five covers and
the bounded Git worktree proof with three of three covers.

## Explicitly not claimed

- The timing measures warmed layout preparation and sticky lookup on
  synthetic history. Cold reflow and full terminal paint latency are
  outside the measurement.
- The new model checks settled row geometry at finite bounds. Fold,
  resize, measurement, and pin-reserve behavior are exercised separately
  by Rust and PTY tests.
- Runtime verification covered macOS and Linux arm64 with loopback
  fixtures. Windows ConPTY, the live-provider case, and the full
  Xcode-dependent workspace remain outside this evidence.
