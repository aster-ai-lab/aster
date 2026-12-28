# Blocking failure and original lease retirement

In macOS job 161417171136 on 29bed486e, the completion gate refused an
unverified edit and the slice settled as interrupted. The next preview
returned Reconcile instead of Advance. The blocking error observer could
return before the original guardian retired the lease. Local repetition
of the original CI group alone passed 563 tests before the change.

Use the worker's existing cleanup observation to wait for the same guardian
on a finished, uncancelled error. The observation cannot authorize release.
Cancellation and incomplete cleanup can still return with a retained owner.

## Verification

macOS 27.2.1 arm64, Rust 1.97.1, default features, RUST_MIN_STACK=8388608.

- The deterministic observer regression failed before the fix at the first
  pending assertion. Afterward, `cargo test --locked -j3 -p aster-core --lib
  blocking_failure_waits_for_retirement` passed 1 test covering both completed
  and incomplete cleanup and preserving the original error.
- `cargo test --locked -j3 -p aster-core --lib -- agent_api::goal_facade::tests
  fact_control:: goal_control:: hitl:: tool_confirmation:: --test-threads=4`
  passed 563 tests. The same test executable filtered by
  `mutating_slice_gate_failure_settles_interrupted` passed 40 of 40 extra runs.
- `cargo test --locked -j3 -p aster-core --lib -- agent_api::conversation_runtime::
  agent_api::run_admission:: --test-threads=2` passed 169 tests, 1 ignored.
- `cargo fmt --all -- --check` passed. `cargo clippy --locked -j3 -p aster-core
  --all-targets --no-deps` passed with existing warnings, none pointing to
  the four changed source files. No unrelated lint changes were made.

## Explicitly not claimed

No exhaustive scheduling proof or local Windows/Linux execution. These
checks exercise the Rust reference runtime and do not qualify desktop releases.
