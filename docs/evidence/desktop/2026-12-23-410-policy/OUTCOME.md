# Explicit denial of third-party account imports (#410)

The new `--deny-account-imports` flag applies before ACP account discovery.
It clears the effective trusted import list and skips the missing-ACL
bootstrap imports. Combining it with `--import-accounts` in either order
fails at argument parsing. Existing library callers keep the merge policy.
The host can also request denial when inspecting provider settings.

Desktop stores the denial with its Aster launch arguments. The next ordinary
or queued send on a retired Aster connection must reload the same session
through the replacement agent. If the reload fails, queued work is paused
and the error is shown. Running work is allowed to finish. The
[settings replay](../2026-12-23-410-web/OUTCOME.md) covers the switch and
its effect on individual grants.

## Verification

macOS 27.2 arm64. The parent used pinned Rust 1.97.1 and the existing
working tree. Desktop used stable Rust 1.99.1 and a scoped archive.

- Before implementation the companion rejected the new flag as unknown.
  The new Desktop regression sent via the retired connection.
  `cargo test --locked -p aster-core --all-features --lib account_reconfiguration_reloads`
  passed 1/1 after the fix for ordinary and queued messages.
- `cargo test --locked -p aster-acp --lib -- --test-threads=1 queued_plain_prompt_announces_start_before_the_first_model_output prefix_fork_ host_deny_applies a_logged_in_account_is_not_imported the_host_opts_in_through a_workspace_layer_cannot_opt without_any_acl_only_the_launcher`
  passed 9/9 across account policy and fork handling.
- `cargo test --locked -p aster-acp --bin aster-acp` initially found a
  missing test import. With the loader qualified, all 21 tests passed.
- `cargo build --locked -p aster-acp --bin aster-acp` and
  `python3 docs/evidence/desktop/2026-12-23-410-policy/verify.py target/debug/aster-acp`
  passed. The [probe](verify.py) supplied a temporary Cursor account and
  an ACL opt-in. The allowed catalog included Cursor. Two independent
  denied launches exposed only the fixture provider despite the environment
  preference. Both conflicting argument orders failed. The fixture files
  and ACL remained unchanged.
- The [Desktop service replay](../2026-12-23-412-client/OUTCOME.md) also
  verified revocation between turns and after a full service restart.

## Parent checks for #410 and #412

- `cargo clippy --locked -p aster-acp --all-targets --no-deps` and
  `cargo check --locked --workspace --all-targets` passed with existing
  warnings. In config.rs the unchanged first-run ACL helper lacks a test
  attribute. Review its intended coverage separately. No lint pointed to
  the added lines. Cargo also flagged future compatibility for block
  0.1.6 and proc-macro-error2 2.0.1.
- `cargo fmt --all -- --check` failed on the two pre-existing files
  `crates/code/core/src/tools/builtin/web_search.rs` and
  `crates/code/core/src/tools/builtin/web_search/tests.rs`.
  `rustfmt --edition 2021 --config skip_children=true --check` passed for
  all six changed ACP Rust files and the native probe. Both repositories
  passed `git diff --cached --check`.

## Explicitly not claimed

This control concerns account discovery and reuse through ACP imports.
Explicitly configured providers, arbitrary process environments, filesystem
access, third-party histories, skills, external agents and credential audit
are outside this control. No native sandbox or account logout is performed.
No live credentials were used. Other operating systems were not tested for
this behavior. The complete isolation request remains open.
