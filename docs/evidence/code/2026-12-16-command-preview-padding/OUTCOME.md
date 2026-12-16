# Fullscreen command preview padding

Collapsed command panels now use one shaded row above and below the preview
and retain the two-column horizontal inset. Running output, completed output
and errors keep the existing line limits. Minimal mode, empty previews and
narrow terminals keep their compact layout.

## Verification

macOS arm64, Rust 1.97.1. Used `CARGO_INCREMENTAL=0` and the macOS 26.5
SDK for workspace verification.

- Before the fix, `cargo test --locked -p aster-pager --lib -- collapsed_execute_shows_live_tail collapsed_failed_execute_surfaces`
  failed both updated assertions. The running example produced 4 rows
  instead of 6 and the error example produced 6 instead of 8.
- `cargo test --locked -p aster-pager --lib -- scrollback::blocks::tool::execute::`
  passed 19 tests with the ambient `NO_COLOR=1`.
- `cargo test --locked -p aster-pager --lib -- scrollback::` passed 1091
  and failed 2 with `NO_COLOR=1`, including a serial rerun. The Markdown
  and Mermaid padding tests count rows by background color. Both also
  failed in isolation with color disabled.
- `env -u NO_COLOR cargo test --locked -p aster-pager --lib -- scrollback:: --test-threads=1`
  passed 1093 tests, 0 failed. No Markdown or Mermaid changes.
- `cargo fmt --all -- --check`, `git diff --check`,
  `cargo clippy --locked -p aster-pager --all-targets --no-deps`,
  `cargo check --locked --workspace --all-targets` and
  `cargo check --locked -p aster-core --features ci-all,deep-live` passed.
  Clippy emitted existing warnings outside the changed command renderer.

## Explicitly not claimed

No live replay of the user's session, native Windows or Linux execution,
or inclusion of these changes in the previously tagged CLI 0.5.12.
