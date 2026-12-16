# Minimal inline bounds (#379)

Tested on macOS arm64 with Rust 1.97.1 and the locked workspace. The live
layout uses the visible buffer intersection and reserves the only row of a
one-line viewport for the prompt or modal. The status script receives the
visible size. Offscreen hints, todo rows and short cancellation panels no
longer write below the buffer.

## Verification

- Before the fix, `cargo test --locked -p aster-pager-minimal --lib inline_`
  failed all 3 new tests at ratatui 0.29.0 buffer.rs line 253. A two-row
  status line starting at row 6 with padding 1 wrote (1, 7) into a 124×7
  buffer. The cancellation panel wrote (3, 7) and the progress row wrote
  (1, 1) into a one-row buffer.
- After the fix, `cargo test --locked -p aster-pager-minimal --lib` passed
  107 tests with 0 failures and 0 filtered out.
- `cargo fmt --all -- --check` and `git diff --check` passed.
- `CARGO_INCREMENTAL=0 cargo clippy --locked -p aster-pager-minimal -p aster-pager --all-targets --no-deps`
  passed with existing warnings. Removed one unnecessary mutable borrow
  in the new test. The rerun reported no warnings in the changed files.
- `CARGO_INCREMENTAL=0 cargo check --locked -p aster-core --features ci-all,deep-live` passed.
- `CARGO_INCREMENTAL=0 cargo check --locked --workspace --all-targets`
  failed in capture-helper because the default 27.2 SDK lacked a usable
  SwiftUIMacros plugin. Repeating with
  `SDKROOT="$(xcrun --sdk macosx26.5 --show-sdk-path)"` passed.

## Explicitly not claimed

The original crash has no symbolized stack. These tests reproduce the
reported coordinates at the widget boundary and exercise short layouts.
They do not establish which widget failed in the original session.
No native Windows or Linux run, live session replay, or inclusion in the
previously tagged CLI 0.5.12 build is claimed.
