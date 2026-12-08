# Prefix fork with denied tool history

Issue: [aster-ai-lab/aster#370](https://github.com/aster-ai-lab/aster/issues/370).

The transcript projector treated a denied, never-executed tool call as unfinished because denial persists `confirmation.answered(approved=false)` without `tool.result`. Prefix fork therefore rejected the entire session even after later turns completed.

The fix scopes denial handling to the current `model.turn(kind=tool)` batch. Only calls with both `needs_confirmation=true` and a matching denial are exempt from the result requirement. Original calls remain visible in transcript entries. The latest-base implementation reuses the existing `checkpoint_messages_from_facts` replay path, which emits `ToolUse` blocks only for calls with recorded results and skips empty assistant messages for denied-only batches. No result is synthesized. Missing results without a valid denial, unexpected result IDs, pending confirmations, and unsettled effects remain rejected.

Tests use synthetic facts and messages; the original session log and credentials were not copied into the repository.

## Verification

Host: macOS 15.0 arm64, Rust 1.97.1 (`8bab26f4f`). The original pre-fix reproduction used checkout `d75f496647247525458431c188726ba860ee49aa` plus the new regression. The final PR base is `7e340b9564b3d52236c4368c0088b0cfa154bff4` (Core 9.4.2), with `apps/studio` aligned to `93fda1c8b8cb99af72f8e0c0a1073c2e609ae94c`.

Rebasing preserved the upstream `checkpoint_messages_from_facts` replay implementation and discarded the obsolete local manual-replay hunk. The final product-code change is confined to `project_entries`; tests and this evidence are the only other changes.

The initial new-test compilation failed with E0716 because an assertion borrowed `child.history()`'s temporary. Binding the history fixed the test fixture. The subsequent pre-fix behavioral run was:

```bash
cargo test --locked -p aster-core prefix_fork_allows_denied_tool_history_without_replay -- --nocapture
```

Result: the test failed with the reported `prefix fork refuses unfinished tool history`; 0 passed, 1 failed, 6029 filtered out. After the implementation change, the following checks ran from the repository root:

| Base | Command | Result |
| --- | --- | --- |
| `d75f49664` | `cargo test --locked -p aster-core denied -- --nocapture` | Non-empty lib suite: 29 passed, 1 ignored; other filtered targets selected 0 tests |
| `d75f49664` | `cargo test --locked -p aster-core prefix_fork_still_refuses_genuinely_unfinished_tool_history -- --nocapture` | 1 passed |
| `7e340b956` | `cargo test --locked -p aster-core --lib agent_api::transcript::tests -- --nocapture` | 15 passed, including upstream structured/compacted fork coverage and the new denied-history cases |
| `7e340b956` | `cargo test --locked -p aster-core --lib fact_control::checkpoints::tests -- --nocapture` | 5 passed |
| `7e340b956` | `cargo test --locked -p aster-core --lib agent_api::tests::fact_log::confirmation_snapshot -- --nocapture` | 5 passed |
| `7e340b956` | `cargo test --locked -p aster-core --lib agent_api::migration::tests -- --nocapture` | 7 passed |
| `7e340b956` | `cargo test --locked -p aster-acp plan_replay_tests -- --nocapture` | 5 passed |
| `7e340b956` | `cargo fmt --all -- --check` | Passed |
| `7e340b956` | `cargo clippy --locked -p aster-core --all-targets --no-deps` | Exit 0; no diagnostics in the changed files; existing warnings in unrelated files remain |
| Final patch | `git diff --check` | Passed |

The end-to-end regression calls `Agent::fork_session_prefix_async`. It selects the latest completed boundary, verifies one real `ls` `ToolUse`/`ToolResult` pair and its original output in the child, verifies no denied Bash call or result enters child history, and checks empty runs, empty pending confirmations, zero provider calls, and identical source facts. Projection cases cover denied-first, denied-only, and a denial fact attached to a call that did not require confirmation. The separate fail-closed test verifies a genuinely unfinished call cannot fork and does not create a target session.

## Explicitly not claimed

- No TUI PTY, GUI, desktop, or visual E2E was run. These are Core/API and ACP replay tests.
- The live original 0.5.2 session was not modified or used for post-fix fork validation, and no shipped binary was rebuilt or installed.
- No live model request was made; the fixtures assert zero provider calls.
- The full 6213-test Core lib suite and full workspace test suite were not run. On the final PR base, the focused non-empty suites account for 32 Core tests plus 5 ACP replay tests. Earlier broader results on `d75f49664` are reported separately and are not added to that total.
- No non-macOS runtime validation was performed.
- The patch does not add general out-of-order tool-result support or change the separate compacted-transcript conversion branch.
- No release, merge, or Issue status change is included in this patch.
