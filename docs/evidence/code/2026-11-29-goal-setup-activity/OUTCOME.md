# Goal setup activity in the terminal status row

Date: 2026-11-29

## Behavior

- Goal setup compaction and planning no longer emit transient progress as assistant conversation text.
- `aster/goal/setup_activity` carries an optional typed stage. `compacting` and `planning` render in the existing animated turn-status row with elapsed time and Stop; `null` clears the activity when setup finishes, fails, times out, or is cancelled.
- The activity routes by session ID and is cleared on turn completion as a final safeguard.
- No conversation facts or snapshots are rewritten.

## Verification

All Cargo commands used `CARGO_TARGET_DIR=/Volumes/GXF-Q-8T/towork/target` and `CARGO_INCREMENTAL=0`.

| Command | Result |
| --- | --- |
| `cargo test --locked -p aster-acp --lib agent::goal_tests:: -- --test-threads=1` | 21 passed, 2 ignored (require a live configured model) |
| `cargo test --locked -p aster-pager --lib views::turn_status::tests::` | 46 passed |
| `cargo test --locked -p aster-pager --lib app::acp_handler::tests::session_routing:: -- --test-threads=1` | 16 passed |
| `cargo clippy --locked -p aster-acp -p aster-pager --all-targets --no-deps` | Completed; existing warnings retained |
| `cargo fmt -p aster-acp -p aster-pager -- --check` | Passed |
| `git diff --check` | Passed |

The new rendering test verifies both stage labels and different spinner frames. The routing test verifies session-scoped activity, no scrollback content, explicit clearing, and turn-end clearing. Existing hermetic goal tests exercise successful planning, provider failure, timeout, cancellation, and continued use after recovery.

`cargo fmt --all -- --check` also inspected the initialized `apps/studio` submodule and reported formatting in its pre-existing `reasoning_transport_tests.rs`; that unrelated file was not changed.

## Explicitly not claimed

- No OS-driven TUI session, screenshot comparison, or visual acceptance was run.
- No live-provider request was made. Timeout and cancellation tests used local controlled providers.
- No full workspace test suite, release build, cross-platform validation, or performance benchmark was run.
- Existing warnings and unrelated working-tree changes were not repaired.
