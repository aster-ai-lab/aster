# Core long-task CI fixtures

The Linux Core long-task gate on the TUI and attachment PR reported 521 passing cases and six failures. The same six cases failed on the earlier main Linux run. All four affected test files were byte-identical in that main revision, the PR head and the new main revisions before this fix. [Earlier main workflow](https://github.com/aster-ai-lab/aster/actions/runs/47044028451) · [PR 365 Linux job](https://github.com/aster-ai-lab/aster/actions/runs/47319361191/job/144994534777)

The three provider quiet-gap cases exercise one 80 ms attempt under their original watchdog and require the specific deadline diagnostic. Production retries use their existing configuration. The durable Goal test checks that preview leaves an interrupted slice unchanged and that manual admission records reconciliation before the final step. It checks the event order, the original step sequence, unknown usage and idempotent reconcile. The stopped-owner barrier fixture declares its counted tool non-idempotent so the test requires the original receipt. The preview fixture checks distinct outcomes for known unverified workspace mutations and a still-open Run, with zero new model calls or writes.

## Results

The unchanged CI command passed all 529 selected tests in 48.74 seconds. Workspace formatting, whitespace and the locked workspace all-targets compile passed. Core Clippy completed with warnings outside the changed test files.

```sh
export CARGO_TARGET_DIR="$PWD/target/studio/aster" CARGO_BUILD_JOBS=4
cargo fmt --all -- --check
cargo test --locked -p aster-core --lib -- \
  agent_api::goal_facade::tests fact_control:: goal_control:: hitl:: tool_confirmation:: --test-threads=4
cargo clippy --locked -p aster-core --all-targets --no-deps
cargo check --locked --workspace --all-targets
git diff --check
```

## Explicitly not claimed

The local gate result uses macOS ARM64 with Rust 1.97.1. The remote gate against the new revision is a separate CI run.
