# Aster TUI paste, rendering, and permission prompts

The work extends the terminal lifecycle changes on baseline `c678c052fd9ca13c8b00e5214a8fd3a7d951b541`.
The host was macOS 27.2 arm64 with Rust `1.97.1 (8bab26f4f 2026-07-14)`.
The Studio submodule was initialized at `734ad62601cb884db0f9361259ecf0665ae5cd5a`.

## Behavior

- Both Unix terminal readers use the same streaming parser for bracketed paste. One frame can hold up to 4 MiB of raw payload, matching the external editor's text limit. Excess input releases the paste buffer and consumes bytes through the closing delimiter. The reader reports the refusal through the current screen mode's visible notice path. Existing draft text and subsequent terminal events are preserved.
- The renderer publishes resize, frame, overlay, and cursor output errors through the writer's failure event. The frame becomes the next diff baseline after the writer accepts the queued output. The terminal failure path handles teardown and unsent drafts.
- The edit permission display uses the ACP tool kind. A request without a tool kind can identify an edit with the stable session-edit option ID and its allow-always kind. The permission reply uses the existing selected option.

## Verification

The edit-display regression failed against the original implementation with `Allow Inspect file?` where the test expected the file path. The first PTY run passed 8 of 9 cases. The oversized paste test kept its draft but timed out waiting for the refusal text. Minimal mode now routes that notice through its system block renderer.

The PTY tests ran the freshly built `aster 0.5.8 (c678c052fd9c)` and `aster-acp 9.4.7` with isolated profiles and a local provider fixture.

- The default Mio input reader and the `use-dev-tty` variant each passed 32 parser tests. The new tests exercise the exact byte boundary, fragmented delimiters, control bytes inside a rejected paste, and subsequent normal input.
- All 1,224 renderer tests passed. The frame failure test disconnects the writer channel and verifies that the event loop receives a broken-pipe error while the pending frame stays in the current buffer.
- The initial focused Pager run passed 71 tests, including the typed edit-display regression.
- The exact focused Pager and Render command in CI passed 21 Pager tests and 1 Render test. The standalone oversized-paste PTY retest passed against the rebuilt pair.
- The final focused PTY run passed all 10 cases in 35.67 seconds. It verified a visible oversized-paste refusal with the draft intact, the next paste reaching the provider fixture, resize and repaint in both screen modes, restoration of an unsent draft after a resize cursor-position failure, and permission prompt handling.
- The complementary shipped integration run passed 45 cases in 164.93 seconds. Its two configured ignores were the 120-second goal setup case and the live provider case. This run used the already compiled test runner and excluded the terminal lifecycle and permission tests run by the final focused command.
- `cargo fmt --all -- --check` and `git diff --check` passed. The CI workflow parsed as valid YAML.
- `cargo clippy --locked -p crossterm -p aster-pager-render -p aster-pager -p aster-pager-minimal -p aster-acp --all-targets --no-deps` exited 0 with existing warnings. Comparing diagnostics with the working diff found zero reported locations on changed lines.
- `cargo check --locked -p aster -p aster-acp --all-targets` passed.
- `cargo check --locked --workspace --all-targets` exited 101 and reproduced the Capture helper build failure. Swift from `/Library/Developer/CommandLineTools` could not resolve the `SwiftUIMacros.StateMacro` plugin used by the onboarding views.

### Commands

```sh
cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp
cargo test --locked -p crossterm --lib -- event::source::unix::parser::tests event::sys::unix::parse::tests
cargo test --locked -p crossterm --lib --features use-dev-tty -- event::source::unix::parser::tests event::sys::unix::parse::tests
RUST_MIN_STACK=8388608 cargo test --locked -p aster-pager -p aster-pager-minimal --lib -- \
  app::acp_handler::tests::permissions native_paste_tests reader_thread_tests writer_failure \
  appended_entries_extend_only_the_last_turn transcript_pager_owns_and_cleans_up_the_private_file resize
RUST_MIN_STACK=8388608 cargo test --locked -p aster-pager-render --lib
cargo test --locked -p aster-pager -p aster-pager-render --lib -- \
  native_paste_tests appended_entries_extend_only_the_last_turn transcript_pager_owns_and_cleans_up_the_private_file \
  explicit_tool_kind_controls_edit_permission_display terminal_notice_ failed_frame_submission_keeps_the_pending_buffer
ASTER_TUI_BIN="$PWD/target/debug/aster" ASTER_ACP_BIN="$PWD/target/debug/aster-acp" \
  RUST_MIN_STACK=8388608 cargo test --locked -p aster-acp --test shipped_tui_e2e -- \
  --test-threads=1 terminal_lifecycle shipped_tui_ask_user_and_edit_tool_oracles \
  shipped_tui_permission_reject_and_cancel_skip_the_side_effect shipped_tui_questions_before_approving_a_batched_write
ASTER_TUI_BIN="$PWD/target/debug/aster" ASTER_ACP_BIN="$PWD/target/debug/aster-acp" \
  RUST_MIN_STACK=8388608 target/debug/deps/shipped_tui_e2e-697ccf1261fd46eb --test-threads=3 \
  --skip terminal_lifecycle --skip shipped_tui_ask_user_and_edit_tool_oracles \
  --skip shipped_tui_permission_reject_and_cancel_skip_the_side_effect --skip shipped_tui_questions_before_approving_a_batched_write
```

## Explicitly not claimed

- Native Linux or Windows runtime coverage, terminal multiplexer or SSH behavior, or accessibility validation.
- A live provider run, release packaging, published binaries, or measured latency and memory improvements.
- A byte budget for the ACP message queue, transcript streaming, or Unicode width fixes elsewhere in the UI.
