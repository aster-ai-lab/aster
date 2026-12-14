# Reuse the compiled scrollback search query

The Fullscreen history search compiles each query for immediate highlighting
and passes a clone of that matcher to the worker. Empty queries and invalid
regular expressions clear the visible results and publish an empty result for
their generation. Only a searchable query refreshes the corpus. The next
searchable query uses the latest transcript, including entries added during
an invalid or empty query.

The focused Pager test reproduced the unnecessary indexing on the previous
implementation. The generation became `Some(1)` on a fresh search whose
query was invalid. The test also covers clearing the query after history
changes and subsequently finding a newly appended message. The real PTY
history scenario now waits for the invalid-pattern status, completes the
expression, and jumps between two matches.

The worker still publishes the same query text and generation used to produce
the result. The [search mailbox proof](../2026-12-12-search-mailbox/OUTCOME.md#formal-verification)
models the request generation, wakeup, stale-result guard and close
transitions. Both searchable and unsearchable queries advance the generation.
The unit test establishes when the actual corpus refreshes.

## Measurement

A small Rust 1.97.1 harness on macOS arm64 uses the production
`TextMatcher` implementation and the workspace's debug build of regex
1.12.4. It times compiling both matchers and compiling one matcher before
cloning it. It compares match behavior, reported query and error status,
then reports the median of seven alternating samples of 500 iterations.
The times below describe matcher preparation for an update that
reaches the worker.

| Query | Two compilations | One compilation and one clone |
| --- | --- | --- |
| Literal `fox` | 245.59 µs | 125.01 µs |
| Digit and Unicode alternatives | 1,196.00 µs | 594.15 µs |
| Invalid `[invalid` | 636.47 µs | 318.15 µs |

## Verification

Both pairs were built from this checkout with Rust 1.97.1. The macOS
build used `cargo build --locked --jobs 1 -p aster -p aster-acp --bin aster --bin aster-acp`.
The Linux build used the `aarch64-unknown-linux-musl` target, the release
feature set, and the Zig wrappers and embedding layout recorded in the
[earlier Linux run](../2026-12-12-search-mailbox/OUTCOME.md#runtime-verification).
Linux used a real `/dev/ptmx` in the arm64 Bubblewrap container. The staged
CLI and ACP agreed on build ID on each platform. The shared digest was
`9616c3fe092c5e4b625b4fbfd9715c8a0d5732d2`.

| Check | Observed result |
| --- | --- |
| `RUST_MIN_STACK=8388608 cargo test --locked --jobs 1 -p aster-pager --lib scrollback::search::tests::unsearchable_queries_do_not_rebuild_corpus -- --exact` against the previous implementation | The new test reproduced the unnecessary rebuild. |
| `RUST_MIN_STACK=8388608 cargo test --locked --jobs 1 -p aster-pager --lib -- --test-threads=2` | 10,501 passed, 0 failed, 4 ignored in 48.19 seconds after compilation. |
| `RUST_MIN_STACK=8388608 cargo test --locked --jobs 1 -p aster-pager --lib scrollback::search:: -- --test-threads=2` after moving the regression into its sibling test file | 30 passed, 0 failed, 0 ignored in 0.79 seconds. The CI filter now covers both search test modules. |
| `cargo fmt --all -- --check` and `git diff --check` | Passed. |
| `cargo clippy --locked --jobs 1 -p aster-pager -p aster-acp --all-targets --no-deps` | Passed with existing warnings. The warning in the portable fixture is an overwritten initial screen value in a separate case. |
| macOS `cargo test --locked --jobs 1 -p aster-acp --test shipped_tui_e2e --test tui_913_hermetic -- --test-threads=2` against the staged pair | 59 shipped and 14 portable tests passed. The shipped suite ignored two tests. The portable history test passed its invalid-pattern recovery and navigation assertions. |
| Linux `tui_913_hermetic --test-threads=2` and `shipped_tui_e2e --test-threads=2` against the staged pair | 14 portable and 59 shipped cases passed, with 2 shipped cases ignored. The portable history test passed its invalid-pattern recovery and navigation assertions. |
| `shipped_tui_e2e goal_setup::goal_setup_deadline_returns_control_and_preserves_the_goal --exact --ignored --test-threads=1` with each pair | One passed on each platform. Elapsed 122.80 seconds on macOS and 121.55 seconds on Linux. |
| `uv run --no-project --python 3.13 python3 tests/code_release_workflow.py` and YAML parsing of `.github/workflows/ci.yml` | All 7 workflow tests passed. The terminal step uses the same `scrollback::search::` filter as the focused local run. |

## Formal verification

After both platforms passed the PTY suites and the goal-setup deadline
case, `model-check-design.sh` passed two bounds for each of the seven
retained models. The two search mailbox runs covered all eight actions
and reached 62 and 190 distinct states. They completed with empty
queues and deadlock checking enabled. All anchor and freeze checks
passed. The escape-hatch checks reported zero.

The `bmc-run.sh` runner verified ACP frame arithmetic with all five cover
points and the bounded Git worktree predicate with all three cover points.
The Git harness reported 25 unreachable checks. The
[search mailbox outcome](../2026-12-12-search-mailbox/OUTCOME.md#formal-verification)
retains the scope and counterexamples.
[Pinned dmoka/skills revision](https://github.com/dmoka/skills/tree/d1006e14b02b3aa8ea2c4e7532eeeb6db1b41ede)

## Explicitly not claimed

- The microbenchmark covers matcher preparation. Interactive latency,
  terminal frame time, and scan throughput remain outside its scope.
- A valid query can still rebuild the corpus after transcript content changes.
- Windows ConPTY requires a native run. Full workspace validation is
  still limited by this host's Xcode Command Line Tools installation.
