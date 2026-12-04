# Run close diagnostics from Core through the terminal

An incomplete child scope could leave Core's Run permit held while reporting only aggregate close counters. The existing settlement fixture produced that state by refusing a resource acknowledgement. The updated supervisor carries an actual failure through nested scopes. Core emits the reason as a typed blocked-close event. ACP returns a non-retryable error and the terminal shows the reason on the first failed turn. A follow-up that cannot acquire the retained permit returns a typed busy refusal. [Issue #360](https://github.com/aster-ai-lab/aster/issues/360)

## Results

All ten focused Core, ACP and Pager tests passed. The ten versioned event protocol tests passed. Workspace formatting, the locked workspace all-targets compile and the whitespace check passed. Locked Core, ACP and Pager Clippy completed with existing warnings.

In the earlier native macOS ARM64 replay, a disposable background task exited by signal. The matched CLI and ACP reported `run_close_blocked` and named the failing process-settlement effect and the missing exit code. The Goal moved to reconciliation, the background row reached its failed state, and the fullscreen composer became idle. A follow-up returned `session_busy` with the actual admission reason. Normal background cancellation returned `end_turn` twice. [Native Run close](360-native-close.json) · [Follow-up and terminal receipt](360-busy-follow-up-refusal.json)

```sh
export CARGO_TARGET_DIR="$PWD/target/studio/aster" ASTER_TENANT_SLUG=aster STUDIO_COMPANIONS_STAGED=1 CARGO_BUILD_JOBS=4
TAURI_CONFIG=$(python3 apps/studio/scripts/studio_product.py aster tauri-config --target-dir "$CARGO_TARGET_DIR")
export TAURI_CONFIG
cargo fmt --all -- --check
cargo test --locked -p aster-core -p aster-acp -p aster-pager --lib -- run_close session_busy --test-threads=2
cargo test --locked -p aster-core --test event_protocol_v1
cargo clippy --locked -p aster-core -p aster-acp -p aster-pager --all-targets --no-deps
cargo check --locked --workspace --all-targets
git diff --check
```

## Explicitly not claimed

The original HTTP session's inner failure remains unconfirmed. The observed signal-exit case triggers the same outer close failure with a controlled inner cause. The receipts cover the local macOS ARM64 pair. Public release verification for this diagnostic change remains pending.
