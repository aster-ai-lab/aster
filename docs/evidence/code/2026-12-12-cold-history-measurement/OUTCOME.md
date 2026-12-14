# Measuring older TUI messages

Paging into unmeasured history used to reapply group folding and rebuild
row offsets for the entire transcript. The regression reproduced a
reallocation of an expanded tool group's cached spans after measuring a
single older entry. The group and its members kept the same layout.

Lazy measurement now reuses the existing group layout when gaps and
group membership are current. Changed heights shift the rows after
them. A prompt can acquire an exact sticky-header height even when its
estimated full height was accurate. Layout changes that affect gaps or
group membership still use the structural rebuild. The regression
checks the expanded tool header, the exact sticky-header height, and
the first visible entry.
[Layout implementation](../../../../crates/terminal/crates/codegen/aster-pager/src/scrollback/state/layout.rs)
[Regression](../../../../crates/terminal/crates/codegen/aster-pager/src/scrollback/state/layout_tests.rs)

## Paging measurement

The probe called `ScrollbackState::page_up()` followed by
`prepare_layout(92, 28)` on macOS arm64, using the Pager debug library
before and after the change. Each synthetic turn had a short prompt
and a one-line system message. The probe started three quarters of the
way through the transcript and timed 100 page-ups, dropping the first
eight. Both versions ended at the same row and reported the same
viewport and total heights. The preliminary baseline had a median of
28.388 ms for 30,000 turns. The alternating run below overlapped other
local verification.

| Turns | Version | Median, first / second | P95, first / second |
| --- | --- | --- | --- |
| 5,000 | Previous | 7.521 / 5.809 ms | 8.865 / 7.800 ms |
| 5,000 | Current | 0.158 / 0.198 ms | 0.172 / 0.263 ms |
| 30,000 | Previous | 47.907 / 45.421 ms | 60.054 / 53.496 ms |
| 30,000 | Current | 0.197 / 0.164 ms | 0.239 / 0.307 ms |

## Verification

| Check | Observed result |
| --- | --- |
| `RUST_MIN_STACK=8388608 cargo test --locked --jobs 1 -p aster-pager --lib measuring_older_entries_reuses_expanded_tool_group_layout -- --test-threads=1` against the previous layout | Failed at the cached group reuse assertion. |
| `RUST_MIN_STACK=8388608 cargo test --locked --jobs 1 -p aster-pager --lib -- scrollback::state::layout::tests scrollback::sticky:: --test-threads=2` | 94 passed, including the regression. |
| Fresh Pager unit executable with `RUST_MIN_STACK=8388608` and `--test-threads=2 --quiet` | 10,509 passed, 0 failed and 4 ignored in 49.55 seconds. |
| `cargo fmt --all -- --check` and `git diff --check` | Passed. |
| `cargo clippy --locked --jobs 1 -p aster-pager --all-targets --no-deps` | Passed with existing warnings and no diagnostics in the changed files. |
| `uv run --no-project --python 3.13 python3` with `tests/workspace_dependencies.py`, `tests/studio_checkout.py`, and `tests/cli_pair_identity.py` | 8, 1, and 3 passed. The system Python lacked `tomllib`. |

## End-to-end verification

Rust 1.97.1 built both staged CLI and ACP pairs from this checkout.
Their paired source digest was `f32150eaa5b83dcca43b9cd451c203110a27df63`.
The macOS 27.2 arm64 build used
`cargo build --locked --jobs 1 -p aster -p aster-acp --bin aster --bin aster-acp`.
The Linux arm64 build used the Zig toolchain and staged embedding
assets. A Linux arm64 Bubblewrap container ran both suites against
the pair through `/dev/ptmx`.
[Linux build and artifact staging](../2026-12-12-search-mailbox/OUTCOME.md#runtime-verification)

```sh
cargo build --locked --target aarch64-unknown-linux-musl --jobs 1 \
  -p aster -p aster-acp --no-default-features \
  --features aster/jemalloc,aster/confine-noop,aster-acp/svg-png,aster-acp/account-import \
  --bin aster --bin aster-acp --test shipped_tui_e2e --test tui_913_hermetic
```

The macOS run exported the staged paths as `ASTER_TUI_BIN` and
`ASTER_ACP_BIN` and ran the following command. The Linux container ran
the two corresponding test executables with `--test-threads=2`.

```sh
RUST_MIN_STACK=8388608 cargo test --locked --jobs 1 -p aster-acp \
  --test shipped_tui_e2e --test tui_913_hermetic -- --test-threads=2
```

| Platform | Shipped suite | Portable suite |
| --- | --- | --- |
| macOS arm64 | 59 passed, 2 ignored in 132.21 s | 15 passed in 10.02 s |
| Linux arm64 | 59 passed, 2 ignored in 135.47 s | 15 passed in 10.55 s |

Both platforms passed the Fullscreen history scenario with Page Up,
resize, Page Down, and search between distant matches. Both passed the
Minimal terminal history and transcript export cases.

Running `shipped_tui_e2e goal_setup::goal_setup_deadline_returns_control_and_preserves_the_goal --exact --ignored --test-threads=1`
against each staged pair passed in 121.96 seconds on macOS and 121.51
seconds on Linux. Each platform passed 75 cases including that run.

## Formal verification

After both PTY runs, the pinned dmoka/skills runner passed all 16 runs
of `model-check-design.sh <spec> --workers 1` across eight TLA+ models
and two bounds each. The seven frozen models passed `anchors.sh` and
`freeze.sh check`. `escape-hatches.sh HEAD specs/tla verification`
reported zero escape hatches.
[Pinned dmoka/skills revision](https://github.com/dmoka/skills/tree/d1006e14b02b3aa8ea2c4e7532eeeb6db1b41ede)

The provisional sticky-geometry model passed at both bounds with 32
and 108 distinct states and empty state queues. The two
`able-to-fail.sh` runs reproduced the expected invariant violations
for assigning the wrong row to a sticky prompt and changing the extent
of the wrong turn.
[Model scope and counterexamples](../2026-12-12-sticky-scroll-geometry/OUTCOME.md#formal-verification)

`bmc-run.sh <log> kani-driver --harness <harness> --exact --output-format terse <source>`
verified `frame_size_matches_ndjson_limit` with five of five covers
and `git_worktree_flag_survives_unreadable_prefix` with three of
three covers.

## Explicitly not claimed

- The benchmark measures layout while paging through synthetic
  messages. Full terminal paint and interactive latency are outside its
  scope.
- The sticky-geometry model covers finite settled layouts with fixed
  gaps. Group cache reuse, prompt height refinement, and the stable
  viewport were checked by the Rust regression and PTY suites.
- Native Windows ConPTY and the live-provider case remain unverified.
  The full root workspace check depends on Xcode for the Capture build.
  This macOS host has the Xcode Command Line Tools.
