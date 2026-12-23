# Credential source and account reload policy for #410

ACP now resolves requested imports once. A launch keeps the successful
sources, including launcher-only grants. A same-name ACL provider survives
a disabled or missing Cursor login with its configured identity. The
reserved Quark provider requires a successful import because its transport
always contacts the local browser. Changing the API key replaces its
account reload permission. Model-specific keys do not inherit permission
from a provider. The Codex transport reloads from local auth after a 401
only for a Codex-authorized credential.

The model metadata uses the effective model URL, including model overrides,
or the fixed Codex endpoint. It only exports the hostname. The
[Desktop adapter](../2026-12-23-410-routes/OUTCOME.md) and
[model picker](../2026-12-23-410-web/OUTCOME.md) display the last catalog
snapshot. The existing size-limited daily log records source and decision
under `aster_acp::account_access`. Import errors omit their payloads.
The account loaders no longer print email addresses.

## Verification

macOS 27.2 arm64, pinned Rust 1.97.1, default features for ACP and
Core, Node 26.13.1. Parent checks used the existing working tree. Desktop
used the independent archive described in the adapter evidence.

- Before the fix `cargo test --locked -p aster-core@9.5.1 --lib codex_reloads_refreshed`
  failed because an ungranted client consumed a fresh synthetic token.
  The regression then passed 1/1. Denial stops after one request. With
  authorization the retry succeeds and a fork uses the updated token.
- `cargo test --locked -p aster-acp --lib -- --test-threads=1 cursor_catalog_uses_the_logged_in_account_label imported_account_picker_label_names_the_source`
  passed 2/2. The same provider name yields a different description
  when its credentials come from explicit configuration.
- `cargo build --locked -p aster-acp --bin aster-acp` and
  `python3 docs/evidence/desktop/2026-12-23-410-access/verify.py target/debug/aster-acp`
  passed after the previous binary failed on missing credentialSource.
  Four launches covered imported Cursor, denial twice and disabled
  discovery. Two conflicting flag orders failed closed. The synthetic
  password, path, query and email were absent from the returned model
  metadata and account decision records. The earlier
  `python3 docs/evidence/desktop/2026-12-23-410-policy/verify.py target/debug/aster-acp`
  passed as well.
- `node docs/evidence/desktop/2026-12-23-412-client/client.mjs apps/desktop/target/debug/aster-client target/debug/aster-acp`
  passed with a local HTTP relay and synthetic Cursor login. The service
  exposed the configured loopback host and the imported Cursor host before
  sending. Cursor disappeared after denial and stayed absent on restart.
  The original thread and two independent forks remained readable.
- `cargo fmt --all -- --check` reported pre-existing differences in
  `crates/code/core/src/tools/builtin/web_search.rs` and
  `crates/code/core/src/tools/builtin/web_search/tests.rs`.
  `rustfmt --edition 2021 --config skip_children=true --check` passed for
  all ten edited Rust files.
- After removing the unused email copies,
  `cargo test --locked -p aster-core@9.5.1 --lib -- --test-threads=1 codex_reloads_refreshed llm::codex_login::account::tests::`
  passed 12/12. `cargo test --locked -p aster-acp --lib -- --test-threads=1 config::tests::`
  passed 38/38. The final binary build, metadata probe and Desktop
  service replay above all passed again.
- `cargo clippy --locked -p aster-acp -p aster-core@9.5.1 --all-targets --no-deps`
  passed. In touched files, the unused factory helper, permission helper,
  first-run ACL test helper and Codex test field reassignment predate the
  change. Review the missing test annotation separately. No warning
  pointed at new lines. The macOS linker warned about compact unwind size.
- `cargo check --locked --workspace --all-targets` passed with warnings,
  including future incompatibility for block 0.1.6 and proc-macro-error2
  2.0.1. Both repositories passed `git diff --cached --check`.

## Explicitly not claimed

The snapshot does not attest to a final network destination after
redirects. Protocol defaults without a reported endpoint may have no
host. Account events describe import decisions, not all file or network
access. They depend on local logging being enabled and retained. No live
accounts, Windows or Linux runtime were used for these parent checks.
No OS sandbox, isolation of subprocesses, revocation of running turns,
or independent grants for history, skills and external agents are claimed.
