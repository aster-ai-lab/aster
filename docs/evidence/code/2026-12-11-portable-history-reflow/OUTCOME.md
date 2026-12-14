# Portable Fullscreen history and resize verification

## Changes

The Fullscreen history scenario moved from the Unix-only shipped test
executable into `tui_913_hermetic`. It requires a long assistant reply, uses
Page Up to bring an earlier line into view, and requires a new terminal frame
containing that line after changing the terminal width. Page Down returns to
the reply's tail. The same terminal then submits a follow-up and exits cleanly.
The native Minimal scrollback case remains in the Unix suite.

The CLI release contract rejected the earlier placement of the ConPTY test
inside the archive build. The existing `test-windows` job in
`qualify-code.yml` now builds the CLI and ACP binaries, snapshots and
compares their build IDs, and runs the two `native_pty_lifecycle` cases.
The CLI release contract still prohibits running Cargo tests in the tagged
build. The Core/ACP qualification contract now checks the Windows step.

On Linux, the expanded shipped suite exposed an argument-parsing error in
the crash-recovery fixture. A diagnostic rerun showed procps `kill` turn the
fixture's negative group operand `-1082` into the syscall `kill(-1, SIGTERM)`.
The container exited 143 before the suite could report its result. Another
attempt targeted group 9 instead of the recorded group 960. The fixture now
passes the option terminator before the already-verified negative group
operand. The crash, receipt and mutation assertions are unchanged.

The simulated ACP trace relay in the command tour read a Python script from
the build machine's checkout at runtime. The relocated Linux test therefore
lost its ACP server after the initial resume and navigation checks. It now
materializes the same script from compile-time bytes in the fixture home.
Both navigation and command-tour launches use the same relay writer.
The delete assertion sends `/session-info` directly from the visible
welcome composer. The Linux tour previously invoked the Vim scrollback
focus helper on that screen and opened a fresh session before the check.

The workspace scanner fixture used a filesystem watcher helper to create
10,000 excluded files. A recursive scan reads the freshly written files
directly, so this setup now creates each parent directory once and writes
the same files without syncing each one to durable storage. The scanner
still uses the two-second deadline, the ten-entry budget and both tree
exclusions.

The ACP title test previously inferred concurrency from two provider
sleeps and a 650 ms wall-clock assertion. The fake provider now holds both
responses until both requests arrive. In the failure case, it returns the
turn error after observing the title request, keeps the title response
withheld, and verifies that cancellation closes the title connection.

## Runtime verification

The macOS run uses the immutable pair built in the
[tool-budget outcome](../2026-12-11-tool-budget-settlement/OUTCOME.md).
No production Rust changed in this stage. The Linux build uses the same
locked `aarch64-unknown-linux-musl` build settings as that outcome and
executes the binaries through a Linux arm64 container with Bubblewrap.
The first complete attempt against the release-feature pair omitted the
three `embedding/` files that the CLI archive supplies beside ACP.
The two local-semantic cases failed with that layout. Staging those existing
assets beside the immutable pair restored all three retrieval cases
without rebuilding the product binaries or changing a fixture assertion.
The final Linux snapshot reported
`aster-cli-pair-v1:55bce400e8eb8f851cd161680bd1ac9766e2e739:aarch64-unknown-linux-musl`
from both binaries.

| Command or artifact | Observed result |
| --- | --- |
| `cargo test --locked --jobs 2 -p aster-acp --test tui_913_hermetic native_pty_lifecycle -- --test-threads=1` on macOS | 2 passed |
| `cargo test --locked --jobs 2 -p aster-acp --test shipped_tui_e2e --test tui_913_hermetic -- --test-threads=2` on macOS before the group-operand correction | 59 shipped and 14 portable passed, 2 ignored |
| Same suite after the group-operand correction | 59 shipped and 14 portable passed, 2 ignored |
| `shipped_tui_e2e shipped_tui_launch_resume_and_visible_commands --exact --test-threads=1` on macOS after sharing the relay | 1 passed in 87.56 seconds |
| Same exact macOS case after the welcome-composer correction | 1 passed in 89.52 seconds |
| Linux portable executable before the group-operand correction | 14 passed |
| Linux full shipped executable before the group-operand correction | Terminated by SIGTERM, confirmed by the fixture's traced `kill` syscall |
| Linux full shipped executable with the group fix and with the required embedding assets | 58 passed, 1 failed, 2 ignored before correcting the relay path |
| `shipped_tui_e2e --test-threads=1 retrieval::shipped_retrieval_stdio` against the staged Linux pair | 3 passed in 7.44 seconds |
| Final Linux `tui_913_hermetic --test-threads=2` and `shipped_tui_e2e --test-threads=2` against the staged pair | 14 portable and 59 shipped passed, 2 ignored. Elapsed 11.14 and 138.04 seconds respectively. |
| Full Core unit executable, `RUST_MIN_STACK=8388608`, `--test-threads=2` | 6,209 passed, 1 failed, 35 ignored in 1,058.14 seconds. The only failure was the existing 250 ms assertion in `completed_command_cleans_up_surviving_descendants`. |
| Rebuilt Core executable with `workspace_wiki_source_discovery_prunes_excluded_trees_before_its_budget completed_command_cleans_up_surviving_descendants --test-threads=1 --nocapture` | 2 passed in 22.73 seconds. The scanner admitted two files in 9 ms after fixture setup. The process test kept its original threshold. |
| `cargo test --locked -p aster-acp --lib -- --test-threads=1` before the title fixture change | 591 passed, 1 failed, 10 ignored. The only failure measured 658.35 ms against the artificial 650 ms overlap threshold. |
| `cargo test --locked -p aster-acp --lib agent::goal_tests::turn_1_session_title_overlaps_concurrently_and_cancels_on_failure -- --exact --test-threads=1` | 1 passed in 0.39 seconds using the provider arrival and connection-closure oracles |
| Final ACP `cargo test --locked --jobs 2 -p aster-acp --lib -- --test-threads=1` | 592 passed, 10 ignored in 119.53 seconds |
| `python3 tests/cli_release_workflow.py` | 23 passed after moving the Windows step |
| `uv run --no-project --python 3.13 python3 tests/code_release_workflow.py` and the same command with `tests/workspace_dependencies.py` | 7 and 8 passed |
| `aster-pager` unit executable with the narrower, wider, subrow and follow-mode resize filters | 4 passed |
| `cargo fmt --all -- --check`, `git diff --check` and `cargo clippy --locked --jobs 2 -p aster-acp -p aster-core --all-targets --no-deps` | Passed, with existing warnings reported by Clippy |

## Formal verification

The [TuiHistoryReflow model](../../../../specs/tla/TuiHistoryReflow.tla)
anchors to `c678c052fd9ca13c8b00e5214a8fd3a7d951b541`. It represents the
settled, scrolled-up Fullscreen path where the terminal width changes and
the transcript stays fixed. It models logical lines, wrapped rows, page
movement, and the clamped viewport offset. The model excludes lazy
measurement, gap rows, sticky headers, and follow mode.

The pinned [dmoka/skills](https://github.com/dmoka/skills)
`model-check-design` runner passed at bounds 3 and 4 with 2,292 and 45,695
distinct states. Both runs reached all three actions, checked for
deadlocks, and finished with empty queues. Anchors and the freeze passed.
The invariants were frozen without a separate human review. The
escape-hatch check reported zero.

After the Linux full run and the final macOS command-tour run, the two
bounds also passed for each of the six retained models. The 12 searches
included `CoreSessionAdmission`, `AcpLoadPublication`, `TuiResumeRetry`,
`TuiSidecarBackpressure`, `CoreToolBudgetClosing`, and `TuiHistoryReflow`.
Kani again verified the production ACP frame arithmetic with 5/5 covers
and the bounded Git worktree predicate with 3/3 covers.

| Invariant | Mutant trace and production counterpart |
| --- | --- |
| `ScrollOffsetStaysInRange` | Widening at offset 1 from four total rows to three leaves an out-of-range offset when the viewport is three rows high. The Rust restore clamps offset 1 to 0 at the rebuilt maximum. |
| `ReflowKeepsVisibleLine` | The anchor on the second wrapped row of logical line 2 moves to logical line 3 if the old subrow survives the widening. The Rust restore caps the offset at the last newly wrapped row. The existing `resize_clamps_subrow_within_rewrapping_anchor_line` test exercises that outcome. |

Both mutations affected scratch copies only and produced `VIOLATION` for
the named invariant. Replay with `model-check-design.sh specs/tla/TuiHistoryReflow.tla --workers 1`.
The larger config changes only `Bound` from 3 to 4.

## Explicitly not claimed

- Windows ConPTY is configured in the pre-merge Windows runner. This host
  produced no native Windows run.
- The formal model checks the named geometry and state transitions. The
  actual terminal event path, rendering and ACP traffic are exercised by
  the PTY tests.
- No live model provider or Capture workspace check is represented here.
