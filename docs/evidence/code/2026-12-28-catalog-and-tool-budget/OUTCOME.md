# Session continuation and reference tool budgets

## Findings

GitHub job 161311174646 failed at verification/acp_client/main.k:126.
Interactive continuation picked a populated older session instead of the
new empty session. The catalog compared whole seconds and then session ID.
The regression test sets the later ID's log 400 ms ahead within a second.
It failed against the old native macOS pair. The new catalog uses the existing
validated file stamp for subsecond ordering, preserving wire dates and the
component tie-break for equal timestamps. If the platform cannot provide a
validated stamp, the fractional field stays zero.

Jobs 161315740472 and 161311174188 failed the unchanged Rust reference
schema budget at 8,612 bytes. The same failure reproduced locally. Removed
redundant tool prose and shortened descriptions. The serialized parameter
schemas now use 7,952 bytes and the full session uses 16,565 bytes, below
the unchanged 8,150 and 16,600 byte limits. The tool set, input types,
defaults, execution and authorization paths are unchanged.

## Verification

macOS arm64, K 0.9.3, Python 3.12 and Rust 1.97.1. The K build used an
isolated export of the tracked inputs with only the catalog, platform helpers
and regenerated k.lock changes. Both executables reported the same identity,
`aster-cli-pair-v1:8a51c2e9508a51030be76c57834778128e494f84:aarch64-apple-darwin`.

- `k lock --offline` and `k lock --locked --offline` in k passed.
- `python3.12 scripts/kact/tui_pair.py "$out"` passed. With ASTER_K_PAIR
  set to the output bin directory, the following checks passed.
- `python3.12 -m unittest discover -s scripts/kact -p 'test_k_cli_*.py' -v`
  ran 159 tests (156 passed, 3 public registry tests skipped). The new
  catalog test covers both write orders and an exact tie.
- `python3.12 scripts/kact/session_contracts.py --arm K "$ASTER_K_PAIR/aster-acp" --full --out "$results"`
  passed all 315 checks.
- Built the client probe as in tui_test.py with
  `k build verification/acp_client/main.k --offline -o "$probe"`.
  `python3.12 k/verification/acp_client/smoke.py "$probe"` passed seven
  cases. Ten additional calls to its resume case passed.
- `python3.12 k/verification/terminal/chat_checks.py --ktui-screen "$ASTER_K_PAIR/aster"`
  passed 17 checks. The test_k_tui_hints.py and test_k_tui_recovery.py
  scripts passed 4 and 5 cases respectively.
- `cargo fmt --all -- --check` passed.
- `cargo test --locked -j3 -p aster-core --lib -- tools::task::tests:: tools::builtin::scope:: tools::builtin::update_plan:: fact_control::tests::token_optimization_measurements_report tools::builtin::download:: tools::builtin::edit:: tools::builtin::git:: tools::builtin::web_fetch:: tools::builtin::bash:: --nocapture`
  passed 362 tests with 7 ignored.
- `cargo test --locked -j3 -p aster-core --lib -- agent_api::goal_facade::tests fact_control:: goal_control:: hitl:: tool_confirmation:: --test-threads=4`
  passed all 563 tests.

- `cargo clippy --locked -j3 -p aster-core --all-targets --no-deps`
  completed with warnings outside the edited lines. These include existing
  unreachable test match arms at bash.rs:276 and :289 and an unused mut
  at web_search.rs:756. Cleanup of those test arms and the feature-specific
  binding is separate from the wire description changes.

## Explicitly not claimed

No native Windows or Linux result from this local run, live provider
evaluation, change in filesystem timestamp resolution, or release qualification.
