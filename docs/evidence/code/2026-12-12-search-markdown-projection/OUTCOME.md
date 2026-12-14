# Reuse rendered history text during search refresh

Scrollback search corpora now share the projected plain text of unchanged
Markdown agent and thinking blocks. A renderer keeps a weak reference to
text already owned by a corpus. Rendering new content, changing the view,
or cloning a renderer discards its cached reference. An older worker can
finish with its immutable snapshot. The text buffer is released when its
last snapshot owner is dropped.

The prior implementation reproduced the allocation on refresh. A regression
test held both corpus snapshots across a streaming update and observed
different text allocations for the unchanged earlier message. Its rendered
text was identical. The Rust tests also exercise deferred input, cloning,
raw mode, a table rendered at a new width, and release of the last strong
owner.

## Measurement

The Rust 1.97.1 harness on macOS arm64 uses the real Pager library.
It prepares 2,400 completed Markdown messages with emphasis, links,
inline code and Chinese text, plus one streaming message. The completed
messages contain 4,030,890 source bytes. After the first index build,
each sample appends a chunk to the streaming message and times only
`ScrollbackSearchIndex::sync`. The first two refresh samples are warmups
and the next 21 are measured.

| Baseline check | Observed result |
| --- | --- |
| First corpus build | 10.082 ms. |
| Refresh after appending to the streaming message | Median 9.234 ms, with samples from 8.986 to 9.480 ms. |

An alternating comparison relinked the same harness against the updated
Pager library. The two binaries ran in previous, updated, updated, previous
order on the same host.

| Run | First corpus build | Median streaming refresh |
| --- | --- | --- |
| Previous 1 | 8.293 ms | 8.208 ms |
| Updated 1 | 8.835 ms | 0.134 ms |
| Updated 2 | 8.367 ms | 0.127 ms |
| Previous 2 | 8.532 ms | 8.326 ms |

The updated refresh took about one sixtieth of the previous time in this
fixture. The initial build still projects all messages.

## Verification

The macOS pair was rebuilt with
`cargo build --locked --jobs 1 -p aster -p aster-acp --bin aster --bin aster-acp`.
Linux used the `aarch64-unknown-linux-musl` release feature set and the
Zig linker setup and embedding layout recorded in the
[mailbox verification](../2026-12-12-search-mailbox/OUTCOME.md#runtime-verification).
The Linux binaries ran against `/dev/ptmx` in the arm64 Bubblewrap container.
The staged CLI and ACP agreed on build ID on each platform, with source
digest `76f29676b78a3229fb19793730ad4bebbe53dc27`.

| Check | Observed result |
| --- | --- |
| `RUST_MIN_STACK=8388608 cargo test --locked --jobs 1 -p aster-pager --lib scrollback::search::query_tests::refreshing_streaming_markdown_reuses_unchanged_search_text -- --exact` with the previous implementation | Failed on the unchanged message's allocation identity, reproducing the redundant projection. |
| `RUST_MIN_STACK=8388608 cargo test --locked --jobs 1 -p aster-pager --lib scrollback::search:: -- --test-threads=2` | 33 passed, including streamed updates, cloned and resized rendering, and released search text. |
| The same fresh Pager unit executable with `RUST_MIN_STACK=8388608` and `--test-threads=2` | 10,504 passed, 0 failed, 4 ignored in 37.88 seconds. |
| `cargo fmt --all -- --check` and `git diff --check` | Passed. |
| `cargo clippy --locked --jobs 1 -p aster-pager --all-targets --no-deps` | Passed with existing warnings. The changed search, renderer, and regression-test files had no reported diagnostics. |
| macOS `cargo test --locked --jobs 1 -p aster-acp --test shipped_tui_e2e --test tui_913_hermetic -- --test-threads=2` against the staged pair | 59 shipped and 14 portable cases passed. The shipped suite ignored two cases. |
| Linux arm64 `tui_913_hermetic --test-threads=2` and `shipped_tui_e2e --test-threads=2` against the staged pair | 14 portable and 59 shipped cases passed. The shipped suite ignored two cases. |
| `shipped_tui_e2e goal_setup::goal_setup_deadline_returns_control_and_preserves_the_goal --exact --ignored --test-threads=1` with each staged pair | One passed on each platform. Elapsed 122.87 seconds on macOS and 121.50 seconds on Linux. |

## Formal verification

After the two PTY suites and the deadline test passed on each platform,
the pinned `model-check-design.sh` runner passed two bounds on each of the
seven retained models. The search mailbox model reached 62 and 190
distinct states and exercised all eight actions at each bound. Deadlock
checking was enabled and both state queues drained. The anchor, freeze,
and escape-hatch checks passed.

The existing mailbox model covers delivery of immutable snapshots and
rejection of stale results. The Rust tests exercise projection invalidation,
sharing, and release separately. The `bmc-run.sh` runner verified ACP frame
arithmetic with all five cover points and the bounded Git worktree
predicate with all three cover points.
[Pinned dmoka/skills revision](https://github.com/dmoka/skills/tree/d1006e14b02b3aa8ea2c4e7532eeeb6db1b41ede)

## Explicitly not claimed

- The benchmark covers corpus refresh work on the calling thread. Query
  completion latency and full terminal frame latency remain separate.
- The refresh still walks the history entries. Other block types keep their
  existing text projection path.
- Windows ConPTY and the full Xcode-dependent workspace remain outside the
  local runtime evidence.
