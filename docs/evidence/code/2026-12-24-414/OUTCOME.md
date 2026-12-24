# Shell symlink denial diagnostics (#414)

The command guard still denies a link resolving outside the workspace.
The receipt can now name the link component and its resolved destination.
It suggests an authorized local executable and, for a Python environment,
creating a separate copy-based environment and restoring dependencies.
A missing or unresolvable destination keeps the generic denial. The
diagnostic rechecks local filesystem metadata after denial. It does not
grant access or change the decision if the link changes.

## Verification

macOS arm64, Rust 1.97.1, default Core features, from the repository root.

- Before the change, `cargo test --locked -p aster-core --lib symlink_venv`
  failed 1/1 because the denial omitted the link.
- `cargo test --locked -p aster-core --lib -- symlink codex_reloads_refreshed --test-threads=2`
  passed 51/51. The new test sets up a two-link chain ending in a path with
  spaces and Chinese characters. It checks the stable denial code, link,
  target, copy alternative, zero executions and absence of other command
  arguments and target contents.
- Using the library test executable printed by Cargo,
  `$bin tools::builtin::search workspace::retrieval::tests::hybrid_query agent_api::retrieval_tests permissions:: --test-threads=4`
  passed 201/201.
- `cargo fmt --all -- --check` passed.
- `cargo clippy --locked -p aster-core --all-targets --no-deps` completed
  with warnings elsewhere, including unreachable patterns in the Bash tool
  tests and an unused mut in web search. No diagnostic named a changed file.
- `$bin agent_api::goal_facade::tests fact_control:: goal_control:: hitl:: tool_confirmation:: --test-threads=4`
  passed 543/552 and 547/552 on two runs concurrent with compilation.
  The failures were in goal execution deadlines, recovery and refusal tests.
  All nine original failures passed individually with the same binary and
  one thread. Repeating the whole group with `--test-threads=1` passed
  552/552. No assertions, time limits or fixtures were changed between runs.
  The new denial test passed in both parallel runs and the serial run.
- `cargo check --locked --workspace --all-targets` failed in the Capture
  Swift helper with the default macOS 27.2 SDK (missing SwiftUIMacros).
  `SDKROOT="$(xcrun --sdk macosx26.5 --show-sdk-path)" cargo check --locked --workspace --all-targets`
  passed with warnings, including future compatibility notices for
  block 0.1.6 and proc-macro-error2 2.0.1.
- For #410, `cargo test --locked -p aster-acp --lib -- --test-threads=1 cursor_catalog_uses_the_logged_in_account_label imported_account_picker_label_names_the_source`
  passed 2/2.
- After compilation finished, the original four-thread command above passed
  552/552 in 69.02 seconds with the same binary.

## Explicitly not claimed

No interpreter exemption, host sandbox, automatic environment recreation,
resolution of the intermittent failures under load, native Windows or Linux
test, or new release. The regression uses a synthetic interpreter link.
