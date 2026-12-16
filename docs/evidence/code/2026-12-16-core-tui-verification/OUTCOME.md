# Core and TUI issue verification, 2026-12-16

At 1888bb303 with local changes on macOS 27.2 arm64, Rust 1.97.1,
the eight open issues included four Core, ACP or TUI reports.
Desktop issues 376–378 and 381 were outside this check.

- #373 exercised the existing parent and child deadline handling, clean cancellation and uncertain effects.
- #374 ran a real background sleep with a 1000 ms budget. The ACP log had one exited event with timed_out disposition and process_settled true. A second prompt appended exactly once to a new file. Early mock responses assumed stable call IDs and a fixed message history. The final fixture checks the current turn and verifies the resulting file.
- #375 exercised clean EOF, hard kill, recovery with the obligation identity preserved, and reconciliation without replay.
- #379 exercised the [inline bounds fix](../2026-12-16-issue-379-inline-bounds/OUTCOME.md) using a real PTY with the provider response held, 124 columns and 7, 1, 7, 32 rows. The response and a fresh turn completed before clean exit.

## Commands and results

The first build overlapped Rust edits and produced differing IDs. After rebuilding, both binaries reported
`aster-cli-pair-v1:2bd911ea1e6368b2d7925600a7f56197364cc320:aarch64-apple-darwin` before and after the final tests.

```sh
export SDKROOT="$(xcrun --sdk macosx26.5 --show-sdk-path)" CARGO_INCREMENTAL=0
unset NO_COLOR
cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp
target/debug/aster --build-id
target/debug/aster-acp --build-id
cargo test --locked -p aster-acp --test session_lock_recovery_e2e --test tui_mouse_scroll_recovery_e2e -- --test-threads=1
cargo test --locked -p aster-acp --test shipped_tui_e2e -- terminal_lifecycle_minimal_resize --test-threads=1
cargo test --locked -p aster-core --test task_deadline_settlement_regression
cargo test --locked -p aster-core --lib -- tools::builtin::background:: fact_control::stdio_settlement_formal_verification tools::task::deadline_formal_verification
cargo test --locked -p aster-pager-minimal --lib
cargo test --locked -p aster-pager --lib -- unresolved_effect_recovery reconcile_session interrupted_turn_unresolved
cargo fmt --all -- --check
cargo check --locked --workspace --all-targets
cargo check --locked -p aster-core --features ci-all,deep-live
cargo clippy --locked -p aster-acp -p aster-pager-minimal -p aster-pager --all-targets --no-deps
git diff --check
```

All final commands passed. The ACP and terminal suites passed 8 + 1 + 2 tests.
The other suites passed 3 + 39 + 107 + 11 tests, including Rust state exploration and implementation checks.
Existing warnings include unused code in long_horizon/live.rs and future incompatibility notices for block and proc-macro-error2. No Clippy diagnostic targeted the changed lines.

## Bounded model checking

TLC 2.19 with tla2tools 1.7.4 on Java 21 completed with deadlock checking enabled.
The initial deadline and background runs flagged completed work and unresolved work awaiting review.
Explicit stuttering now permits only those terminal conditions in the respective models. No invariant was removed.

```sh
tlcdir=$(mktemp -d)
for name in TuiInlineBounds TaskDeadlineSettlement BackgroundTimeoutSettlement AcpStdioToolSettlement; do
  java -XX:+UseParallelGC -Xmx1g -cp target/aster-formal-tools/tla2tools-1.7.4.jar tlc2.TLC -workers 1 -metadir "$tlcdir/$name" -config "specs/tla/$name.cfg" "specs/tla/$name.tla"
done
```

| Model | Generated | Distinct | Remaining |
| --- | ---: | ---: | ---: |
| TuiInlineBounds | 279936 | 139968 | 0 |
| TaskDeadlineSettlement | 72 | 56 | 0 |
| BackgroundTimeoutSettlement | 217 | 132 | 0 |
| AcpStdioToolSettlement | 221 | 116 | 0 |

The layout check enumerates snapshots with heights through 8. A temporary negative control replacing the clipped paint count with the requested count violated InvStatusInBounds with measured 6, buffer 7 and requested 2.

## Explicitly not claimed

These are finite models and focused native tests with a local model provider.
They do not prove every Rust execution, isolate the original stripped crash stack,
run an hour-long timeout, cover Windows or Linux natively, or certify a release.
