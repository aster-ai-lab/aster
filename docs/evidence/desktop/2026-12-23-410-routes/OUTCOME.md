# Desktop model credential source and service host for #410

The Aster adapter reads only the documented credential source values and
a hostname or bracketed IPv6 literal from ACP model metadata. It joins
the metadata to model choices using the complete native model ID. Modern
config options may arrive in another order or omit these fields. Neither
display names nor provider prefixes determine the source.

The `_aster/models/update` notification refreshes metadata for existing
choices on the same connection. The connection's current model may differ
from a particular thread's selection, so this update leaves that selection
alone. The next options request also uses the updated metadata. A replacement
catalog clears missing source and host fields. Older saved choices decode
without either field.

## Verification

Tests ran on macOS 27.2 arm64, stable Rust 1.99.1, in a Desktop archive
based on `e1a491c` with the Rust adapter and protocol changes.

- `cargo test --locked -p aster-agent-acp --lib model_routes` first failed
  one of two cases. An explicit Codex source was missing during preflight.
  Both passed after the fix. The cases cover overlapping model names,
  reordered choices, replaced credentials, unknown
  labels and malformed hosts including URLs with user information.
- `cargo test --locked -p aster-proto` passed 196 tests and generated
  `ConfigChoice.ts` and `CredentialSource.ts`. No binding was hand-edited.
- `cargo test --locked -p aster-agent-acp --lib --test fake_acp` passed
  25 unit tests and the fake-agent integration harness. The harness
  verified a change from Cursor to Quark, the new hostname, removal of
  a missing source, the live options event and the next preflight response.
- `cargo fmt --all -- --check` passed. The patch applied cleanly in
  `git apply --check` and `git apply --check --cached --whitespace=error`.
- `cargo test --locked -p aster-core -p aster-agent-acp -p aster-agent-claude -p aster-agent-codex --all-features --lib`
  initially failed the additional metadata refresh assertion because the
  test called the internal method with an unresolved temporary-directory
  symlink. The test now passes the normalized path used by the real caller.
  The rerun passed 271 tests with six ignored. This includes 218 Core,
  25 ACP, 16 Claude and 12 Codex tests, covering metadata-only changes
  in live, idle and saved thread choices.
- `cargo clippy --locked -p aster-agent-acp -p aster-core -p aster-agent-claude -p aster-agent-codex -p aster-proto --all-features --all-targets --no-deps`
  succeeded before that test-only path correction. The only warning was
  the existing `permissions_set_readonly_false` in
  `crates/aster-core/src/workspace/office_tests.rs:118`.
- `cargo build --locked -p aster-cli --all-features --bin aster-client`
  built the debug client for separate integration checks.

## Explicitly not claimed

The adapter surfaces the ACP catalog's reported source and service host.
This evidence does not independently attest outbound network destinations,
credential use, revocation, sandboxing, GUI rendering or access to external
accounts. No Windows, Linux or full-workspace CI results are claimed.
