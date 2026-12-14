# Fullscreen history search and Core test synchronization

## Changes

Fullscreen history navigation and reflow build on the
[portable history outcome](../2026-12-11-portable-history-reflow/OUTCOME.md).
The search worker now has one pending slot for a query, its corpus, and its
generation. The bounded wake channel only notifies the worker. The worker
takes the pending request before scanning. The UI keeps its generation and
query checks before applying a result. Closing search releases the queued
corpus immediately, while a scan already in progress can finish on its thread.

The Fullscreen PTY regression now pages into old output, keeps the first
visible history line during resize, returns to the tail, edits a search
expression, and checks the two result pages through terminal input. It closes
the search, sends a follow-up, and checks successful process exit.

The Core process regression now observes EOF on a descriptor owned by a
descendant after its parent exits. The descendant signals readiness before
the parent can exit. The test sets its observation timeout before spawning and
leaves the production command deadline intact. The Wiki regression uses the
published result returned by its polling helper for its assertions. The API
can report `NotReady` between two independent reads during reconciliation,
even if the first read found the expected result.

## Observed behavior and performance

A diagnostic compiled the previous and current Rust worker paths with a
controlled scan adapter. With the active scan paused, 64 queued snapshots of
64 KiB each retained 64 owners and 4 MiB of synthetic payload before the
change. The current worker retained one pending owner and 64 KiB. After the
worker resumed, generation 65 was published. These counts track pending
payload ownership in the diagnostic. The Pager tests also exercise mailbox
closure, same-query and ABA rejection, and the coalesced worker result.

The separate Fullscreen resize benchmark used 3,200 history entries and
roughly 2.1 MB of text. It was built with
`cargo bench --locked --jobs 2 --profile dev -p aster-pager --bench resize --no-run`
and run with `--bench --noplot --discard-baseline --measurement-time 2`.
The measured intervals were 15.576–16.344 ms for a width change,
306.94–339.28 ms for a 20-step drag, and 127.72–139.88 µs for a same-width
event. The measurements used a development build on a macOS arm64 host
that was also running Core tests.

## Runtime verification

The pinned toolchain was Rust 1.97.1. The local host was macOS 27.2 arm64.
The macOS product pair was built from this checkout with
`cargo build --locked --jobs 2 -p aster -p aster-acp --bin aster --bin aster-acp`.
The first link exhausted disk space. After removing regenerable artifacts
from this run, the build succeeded. Both staged executables reported
`aster-cli-pair-v1:96eb485ba7d5aebf26b571a49ca2ef5e8381b49c:aarch64-apple-darwin`.
The tests select the staged executables through `ASTER_TUI_BIN` and
`ASTER_ACP_BIN`.

The Linux arm64 pair and both integration test executables were built with
`cargo build --locked --target aarch64-unknown-linux-musl --jobs 2 -p aster -p aster-acp --no-default-features --features aster/jemalloc,aster/confine-noop,aster-acp/svg-png,aster-acp/account-import --bin aster --bin aster-acp --test shipped_tui_e2e --test tui_913_hermetic`.
The setup used the pinned Rust toolchain, the existing Zig toolchain wrappers,
the three production embedding assets beside the pair, and the Linux arm64
Bubblewrap container with a real `/dev/ptmx` and loopback fixtures.
The [Linux build and runner setup](../2026-12-11-tool-budget-settlement/OUTCOME.md#linux-arm64-pty-verification)
records the target toolchain, bind mounts, and container options.
Both Linux executables reported
`aster-cli-pair-v1:a647cb7186068de06cc89e94a71ef0ac43c864b1:aarch64-unknown-linux-musl`.

| Check | Observed result |
| --- | --- |
| `cargo test --locked -p aster-pager --lib scrollback::search::tests` | 29 passed, 0 failed, 0 ignored. |
| macOS `cargo test --locked --jobs 2 -p aster-acp --test shipped_tui_e2e --test tui_913_hermetic -- --test-threads=2` with the staged pair | 59 shipped cases passed, 2 ignored. |
| macOS `cargo test --locked --jobs 2 -p aster-acp --test tui_913_hermetic -- --test-threads=2` with the staged pair and the final search assertion | 14 passed, 0 failed, 0 ignored in 22.03 seconds. |
| Linux `tui_913_hermetic --test-threads=2` with the staged pair and the final search assertion | 14 passed, 0 failed, 0 ignored in 12.76 seconds. |
| Linux `shipped_tui_e2e --test-threads=2` with the staged pair | 59 passed, 0 failed, 2 ignored in 148.24 seconds. |
| `shipped_tui_e2e goal_setup::goal_setup_deadline_returns_control_and_preserves_the_goal --exact --ignored --test-threads=1` with each staged pair | 1 passed on each platform. Elapsed 127.50 seconds on macOS and 121.94 seconds on Linux. |
| `cargo test --locked --jobs 2 -p aster-core --lib completed_command_cleans_up_surviving_descendants -- --test-threads=1` | 1 passed in 0.03 seconds. |
| `RUST_MIN_STACK=8388608 cargo test --locked --jobs 2 -p aster-core --lib -- --test-threads=2` before the Wiki fixture change | 6,209 passed, 1 failed, 35 ignored in 754.30 seconds. The sole failure was the Wiki test's second read. The descendant test passed. |
| Same Core test executable with `workspace::retrieval::tests::wiki_index::wiki_index_finds_a_nested_studio_note_without_waiting_on_the_caller --exact --test-threads=1 --nocapture` | 1 passed in 0.40 seconds before the Wiki fixture change. |
| `RUST_MIN_STACK=8388608 cargo test --locked --jobs 2 -p aster-core --lib wiki_index -- --test-threads=2` | 7 passed, 0 failed, 0 ignored in 2.61 seconds after the fixture change. |
| Rebuilt Core unit executable with `RUST_MIN_STACK=8388608` and `--test-threads=2` after the Wiki change | 6,207 passed, 3 failed, 35 ignored in 854.41 seconds. Both updated fixtures passed. The only failures were the three 12-round bounded-update tests below. |
| Core executable filtered to the three 12-round `execution::refusal::mutation` cases, `--test-threads=1 --nocapture` | Each exceeded its unchanged 5-second guard during concurrent Clippy and PTY verification. The same executable and filters passed all 3 cases in 6.44 seconds after Clippy and PTY finished, while the full Core run continued. All three then observed 12 actual tool calls. |
| `python3 tests/cli_release_workflow.py` and `uv run --no-project --python 3.13 python3 tests/code_release_workflow.py` | 23 and 7 passed respectively. |
| `uv run --no-project --python 3.13 python3 tests/workspace_dependencies.py` | 8 passed. |
| `cargo fmt --all -- --check` and `git diff --check` | Passed. |
| `cargo clippy --locked --jobs 2 -p aster-pager -p aster-core -p aster-acp --all-targets --no-deps` | Passed with warnings. In the affected files, Clippy reported the existing nested condition in the manifest scanner and the overwritten initial screen value in a separate PTY case. |

The earlier ACP library run passed 592 tests with 10 ignored and is
recorded in the portable history outcome. ACP production sources stayed
the same for this stage.

The [tool-budget outcome](../2026-12-11-tool-budget-settlement/OUTCOME.md)
also records the same five-second guard failing in the bounded-update
family during a concurrent full Core run. A new full run with the same
executable and two test threads started after the Clippy and PTY jobs
had exited. The three cases passed in that run. The rest of the suite
also passed. The [CLI qualification follow-up](../2026-12-12-cli-pty-qualification/OUTCOME.md)
records the full count. The local output is `/tmp/aster-search-core-full-quiet.log`.

## Formal verification

After both default PTY suites passed, the pinned dmoka/skills runners
passed two bounds for each of seven models. The models cover Core session
admission and tool-budget settlement, ACP session-load publication, and
TUI resume, companion backpressure, history reflow, and search.
The search model passed bounds 2 and 3 with 62 and 190 distinct states.
Both runs reached all eight actions and finished with empty state queues.
Deadlock checking was enabled. Anchor, freeze, and escape-hatch checks
passed. The model anchors identify the committed predecessor and the
model documents the working-tree transitions. There was no separate
human review of the frozen search invariants.
[Pinned dmoka/skills runners](https://github.com/dmoka/skills/tree/d1006e14b02b3aa8ea2c4e7532eeeb6db1b41ede)

| Search invariant | Counterexample reproduced in a scratch copy |
| --- | --- |
| `OnePendingRequest` | Appending a second request retains two pending corpora. The paused-worker Rust diagnostic exercises the corresponding queue growth. |
| `PendingRequestHasWake` | Leaving the wake token unset can strand a submitted request. The mailbox unit test checks the wake token and the pending request together. |
| `AppliedResultWasCurrent` | Accepting a publication after a newer request allows a stale generation through. The Rust tests cover same-query and ABA cases. |
| `ClosedMailboxIsEmpty` | Closing without clearing the pending request retains its corpus. The Rust closure test checks release and disconnect. |

Replay the search model with
`anchors.sh specs/tla/TuiSearchMailbox.tla --repo "$PWD"`,
`freeze.sh check specs/tla/TuiSearchMailbox.tla`, and
`model-check-design.sh specs/tla/TuiSearchMailbox.tla --workers 1`
from the pinned runner. The second configuration changes `Bound` to 3.
Each `able-to-fail.sh` mutation produced its named invariant violation.
Kani also verified the ACP frame arithmetic with all 5 covers and the
bounded Git worktree predicate with all 3 covers using `bmc-run.sh`.

## Explicitly not claimed

- The checkout has no native Windows result. The repository had no
  self-hosted Windows runner when checked. The last checked GitHub run
  predates the ConPTY step added in this checkout.
  [Windows qualification of the committed baseline](https://github.com/aster-ai-lab/aster/actions/runs/48736504113)
- The local root workspace check requires full Xcode for `SwiftUIMacros`.
  This host has the Xcode Command Line Tools.
- The performance figures cover the particular benchmark and synthetic
  ownership diagnostic. They establish neither a released-build speedup nor
  user-perceived latency percentiles.
- The live-provider goal case stayed ignored. The 120-second deadline
  case was run separately.
- The search model covers a finite sequence with a functioning worker.
  Terminal rendering, the native PTY, and the worker's actual scan are
  exercised by the Rust tests.
