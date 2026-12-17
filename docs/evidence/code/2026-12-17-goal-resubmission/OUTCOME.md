# Resubmitting a bound objective

macOS arm64, Rust 1.97.1, default features. Before the fix the Chinese
objective regression returned goal.condition_unsupported on an exact retry.
After parsing the command, equal objective text follows the existing resume
path. A different objective preserves the binding and uses the existing
refusal code with actionable recovery options.

## Verification

```sh
export SDKROOT="$(xcrun --sdk macosx26.5 --show-sdk-path)" CARGO_INCREMENTAL=0
unset NO_COLOR
cargo test --locked -p aster-acp --lib -- chinese_goal_status_is_concise
RUST_MIN_STACK=8388608 cargo test --locked -p aster-acp --lib -- goal
cargo test --locked -p aster-acp --test goal_resilience_e2e -- --test-threads=1
cargo fmt --all -- --check
cargo clippy --locked -p aster-acp --all-targets --no-deps
cargo check --locked --workspace --all-targets
git diff --check
java -XX:+UseParallelGC -Xmx1g -cp target/aster-formal-tools/tla2tools-1.7.4.jar tlc2.TLC -workers 1 -metadir "$(mktemp -d)" -config specs/tla/GoalResubmission.cfg specs/tla/GoalResubmission.tla
```

The first command reproduced the original refusal before the change.
The goal suite overflowed the default stack in the plan replay test.
With the CI stack size 53 tests passed, including the original reproduction,
and two live-model tests were ignored. Four real ACP stdio tests using a
loopback provider passed. The retry preserved the original binding and
accepted plan revision. A changed objective left the whole definition intact.
Formatting, diff, workspace and Clippy checks passed with existing warnings.
TLC generated 846 states, visited 136 distinct states and left zero queued.
All five invariants held.

## Explicitly not claimed

The model abstracts one session, readiness and a small remaining budget.
It does not prove the Rust implementation or infer equivalence of rewritten
text. No live provider, Windows, Linux, original user session or release
verification was performed for this change.
