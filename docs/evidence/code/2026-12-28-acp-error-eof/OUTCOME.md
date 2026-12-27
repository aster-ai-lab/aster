# Ordinary ACP errors and session release

GitHub job 161343877903 failed v912_strict_prior_debt_allows_readonly_tool_inspection.
The immediate read after a failed write encountered an active operation. A
local single replay passed, but the new deterministic unit test reproduced
the premature response. With error and EOF already buffered, the previous
driver returned before a yielding worker could signal release.

At EOF the driver now gives ordinary failures the same bounded public join
interval as cancellation (200 ms). A typed RunCloseBlocked still returns
immediately. A timeout preserves the original failure and leaves Core in
control of admission. No retries, forced lease releases or gate changes.

## Verification on macOS arm64 with Rust 1.97.1

- Before the fix, `cargo test --locked -j3 -p aster-acp --lib ordinary_turn_error_waits_for_session_release_after_eof`
  failed with an empty release channel.
- `cargo fmt --all -- --check` passed.
- A local default-stack parallel library run aborted with a stack overflow
  in load_replay_publishes_the_resumed_typed_plan. With the qualification
  workflow settings, `RUST_MIN_STACK=8388608 cargo test --locked -j3 -p aster-acp --lib -- --test-threads=1`
  passed 637 tests including ordinary errors and blocked close, 10 ignored.
- `RUST_MIN_STACK=8388608 cargo test --locked -j3 -p aster-acp --test v912_seam`
  passed 13 tests including the strict follow-up case, 1 ignored.
- `cargo clippy --locked -j3 -p aster-acp --all-targets --no-deps` passed
  with existing warnings, including the size of AttemptDrive and argument
  counts at turn.rs:616 and :714. Their refactoring remains separate.

## Explicitly not claimed

No default-stack full library pass, proof of worker retirement within 200 ms,
live-provider qualification or native Linux or Windows result from this run.
