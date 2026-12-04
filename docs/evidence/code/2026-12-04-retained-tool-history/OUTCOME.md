# Retained tool-call identities after fact-log pruning

At the fact-log byte limit, the old writer could prune the original calls and results while the latest compaction anchor still retained tool-result lines. The next proactive compaction tried to reconstruct those calls and failed. In the published macOS ARM64 ACP 9.4.0 replay, the pressure case crossed the actual 16 MiB limit, retained a tool-error and a tool result at the second anchor, and reached the reported schema error. The control retained the original facts and returned `end_turn`. [Issue #363](https://github.com/aster-ai-lab/aster/issues/363) · [Published binary replays](363-compaction-pruning-native.json)

The prune operation saves the original call, original model response sequence and result-line digest on tombstones needed by the latest anchor. It commits the rewritten prefix and incoming facts together. Replay matches the corresponding result bytes in order and discards old bindings when they leave the retained tail. A legacy prune that has already removed required identities reports the missing count and anchor sequence. An explicit manual compaction can summarize the surviving conversation and allow the same session to continue.

## Results

The Effect suite passed 184 tests, with one existing test ignored. The focused Core suite passed 120 cases, including the real byte-limit regression. All nine fork cases and eight workspace dependency checks passed. Workspace formatting, the workspace all-targets compile and the whitespace check passed. Locked Effect and Core Clippy completed with existing warnings outside the edited Rust paths.

The earlier native ACP runs crossed the same byte limit with two compaction anchors. The current writer kept the two original call identities and preserved both result bytes. The next model request carried the exact ordered pairs and ended normally. The original writer discarded both identities. The current ACP reported their loss, accepted an explicit manual summary and continued the same session. Both an ACP restart and recovery in the same process were exercised. The fixture workspace bytes stayed identical. [Native fixed and legacy receipts](363-durable-tool-history-native.json)

## Commands

The source checks used the root workspace, the pinned Rust toolchain and the Aster Studio configuration on macOS ARM64.

```sh
export CARGO_TARGET_DIR="$PWD/target/studio/aster" ASTER_TENANT_SLUG=aster STUDIO_COMPANIONS_STAGED=1 CARGO_BUILD_JOBS=4
TAURI_CONFIG=$(python3 apps/studio/scripts/studio_product.py aster tauri-config --target-dir "$CARGO_TARGET_DIR")
export TAURI_CONFIG
cargo fmt --all -- --check
cargo test --locked -p aster-effect
cargo test --locked -p aster-core --lib -- batch_history_tests tool_history_tests compaction::tests \
  compaction_budget_tests compaction_carry agent_api::tests::compact --test-threads=1
cargo test --locked -p aster-core --lib -- agent_api::tests::fact_log::fork \
  agent_api::tests::fact_log::durable_source::fork --test-threads=1
cargo clippy --locked -p aster-effect -p aster-core --all-targets --no-deps
cargo check --locked --workspace --all-targets
python3.12 -B tests/workspace_dependencies.py
```

## Explicitly not claimed

The three original B13 logs were unavailable. Their exact failing suffixes and historical session outcomes still require replay. The native results cover the controlled fixtures on macOS ARM64. Other native platforms and a public release containing the fix remain unverified.
