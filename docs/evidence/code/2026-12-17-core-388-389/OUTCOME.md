# Tool output references and program preflight

Reviewed the 13 open reports numbered 376–378 and 381–390 on 2026-12-17.
The Core reports were [388](https://github.com/aster-ai-lab/aster/issues/388)
and [389](https://github.com/aster-ai-lab/aster/issues/389). The other 11
describe Desktop behavior. No open report independently targeted the TUI.

## Reproduction and result

On macOS arm64 with Rust 1.97.1 and SDK 26.5, the initial
`RUST_MIN_STACK=8388608 cargo test --locked -p aster-core --lib -- issue388 issue389`
failed all three new cases. A 60-character digest produced a retention
error. Preflight rejected the proxy call both directly and through the
program tool before the allowed-tools check.

The search regression keeps the case flag, query and session fixed. It
uses a retained web_fetch output and compares the full URI before and
after removing the final four digits, removing twelve middle digits,
replacing four digits with non-hex characters and supplying a well-formed
absent digest. The existing read test now uses a complete absent digest.

The optional ptc feature uses the workspace's existing Tree-sitter and
JavaScript grammar versions. Preflight checks call syntax on a blocking
worker. The real QuickJS integration test records exactly one web_fetch
receipt for an allowed proxy call with an invalid URL. The URL fails
tool validation locally. A disallowed call stops at the permission check.
The disabled QuickJS globals and the host tool gateway are unchanged.

## Verification

```sh
export SDKROOT="$(xcrun --sdk macosx26.5 --show-sdk-path)" CARGO_INCREMENTAL=0
unset NO_COLOR
RUST_MIN_STACK=8388608 cargo test --locked -p aster-core --lib -- tools::program_tool:: tools::artifact_view:: tools::builtin::web_fetch:: content_digest:: tools::builtin::search:: tools::builtin::grep:: --test-threads=1
cargo test --locked -p aster-core --test test_program_script_quickjs_integration
$(uv python find 3.12) -B tests/workspace_dependencies.py
cargo fmt --all -- --check
cargo check --locked --workspace --all-targets
cargo check --locked -p aster-core --features ci-all,deep-live
cargo clippy --locked -p aster-core --all-targets --no-deps --features ci-all,deep-live
git diff --check
```

The final focused suite passed 130 tests and ignored five. The QuickJS
integration suite passed six and ignored one. Eight dependency tests
passed. Both compilation checks, formatting, Clippy and whitespace checks
passed. Clippy emitted warnings outside the changed files. Local builds
included concurrent unrelated changes in the shared workspace.

```sh
name=ToolOutputAndProgramRouting
tlcdir="$(mktemp -d)"
java -XX:+UseParallelGC -Xmx1g -cp target/aster-formal-tools/tla2tools-1.7.4.jar tlc2.TLC -workers 1 -metadir "$tlcdir/$name" -config "specs/tla/$name.cfg" "specs/tla/$name.tla"
```

TLC checked six invariants over 6,872 distinct states, with 10,040
generated, no violations and zero remaining. The finite model covers
digest lengths 0 through 65, format and retention flags and dispatch
from preclassified JavaScript expressions.

## Follow-up on grouped calls

On the same macOS arm64 host, the expanded issue 389 test failed once
before the follow-up fix. Preflight accepted `(globalThis).fetch('/')`.
The check now unwraps parentheses on both the function and its receiver,
skipping comments inside the parentheses. Tests also cover a comment
before the grouped function and the suggestion for a grouped `ctx` receiver.

```sh
export SDKROOT="$(xcrun --sdk macosx26.5 --show-sdk-path)" CARGO_INCREMENTAL=0 RUST_MIN_STACK=8388608
unset NO_COLOR
cargo test --locked -p aster-core --lib issue389_preflight
cargo test --locked -p aster-core --lib -- tools::program_tool:: tools::artifact_view:: content_digest:: --test-threads=1
cargo test --locked -p aster-core --test test_program_script_quickjs_integration
cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp && target/debug/aster --build-id && target/debug/aster-acp --build-id && test "$(target/debug/aster --build-id)" = "$(target/debug/aster-acp --build-id)"
cargo test --locked -p aster-acp --lib resume_tests
cargo test --locked -p aster-acp --test tui_mouse_scroll_recovery_e2e --test shipped_tui_e2e -- terminal_lifecycle session_controls::resume mouse_scroll --test-threads=1
cargo check --locked --workspace --all-targets
cargo check --locked -p aster-core --features ci-all,deep-live
cargo clippy --locked -p aster-core --all-targets --no-deps --features ci-all,deep-live
cargo fmt --all -- --check
git diff --check
```

The first test command reproduced the failure. After the fix, all 66
focused Core tests passed. QuickJS passed six tests and skipped one soak.

The paired CLI and ACP build IDs matched. All 13 ACP resume tests,
14 shipped TUI tests and one mouse recovery test passed. Both Cargo
checks, formatting, whitespace checks and Clippy passed. Clippy warnings
were outside the issue files. Cargo flagged future Rust incompatibilities
in block 0.1.6 and proc-macro-error2 2.0.1.

## Explicitly not claimed

The model does not verify Tree-sitter, QuickJS or the Rust implementation.
The tests do not establish successful public network access. Four external
network cases and two soak cases stayed ignored. This local patch has no
native Linux or Windows run and no Desktop UI verification.
