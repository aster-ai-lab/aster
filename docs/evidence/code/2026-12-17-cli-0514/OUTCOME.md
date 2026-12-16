# CLI 0.5.14 and Core/ACP 9.4.13

Host verification used macOS arm64, Rust 1.97.1 and the default features unless specified.

The previous Linux Rust job 49796295852 twice lost status 7 on transport EOF.
A child that closes stdout and waits for stdin EOF reproduced the missing status
on macOS before the fix. The bridge now retains the status from the grace-period
wait. Both the immediate and delayed exit tests passed.

The fullscreen preview removes the shaded rectangle, bounds long collapsed
headers, and keeps one success row or up to three diagnostic rows. A local
provider drove the real paired binaries through a PTY. The first fixture had
an empty PATH and failed to spawn bash. With the Unix system PATH supplied,
the screen showed the following two rows for three lines of output.

```text
◆ Run cat build.log  429ms
  ╰ checking workspace  ·  2 more lines
```

## Checks

```sh
export SDKROOT="$(xcrun --sdk macosx26.5 --show-sdk-path)" CARGO_INCREMENTAL=0
unset NO_COLOR
cargo test --locked -p aster-pager --lib -- nonzero_exit_after_transport_eof_preserves_status
cargo test --locked -p aster-pager -p aster-pager-render --lib -- native_paste_tests appended_entries_extend_only_the_last_turn transcript_io::tests transcript_pager_owns_and_cleans_up_the_private_file explicit_tool_kind_controls_edit_permission_display terminal_notice_ failed_frame_submission_keeps_the_pending_buffer status_line_draw_tests acp::aster_spawn::transport_tests scrollback::
cargo test --locked -p aster-pager-minimal --lib
cargo test --locked -p aster-acp --lib --bin aster-acp -- provider_settings repeated_turn_start
cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp
target/debug/aster --build-id
target/debug/aster-acp --build-id
cargo test --locked -p aster-acp --test shipped_tui_e2e -- terminal_lifecycle_fullscreen_command_preview terminal_lifecycle_minimal_resize --test-threads=1 --nocapture
cargo test --locked -p aster-acp --test session_lock_recovery_e2e --test tui_mouse_scroll_recovery_e2e -- --test-threads=1
cargo check --locked --workspace --all-targets
cargo check --locked -p aster-core --features ci-all,deep-live
cargo clippy --locked -p aster-pager --all-targets --no-deps
cargo clippy --locked -p aster-acp --all-targets --no-deps
cargo fmt --all -- --check
git diff --check
```

The first command reproduced the failure before the fix. The next suite
included that test and passed 1134 pager and 1 renderer tests.
Minimal passed 107, ACP passed 2, and PTY, session and mouse suites passed
3, 8 and 1 respectively. Both binaries had matching build IDs. Formatting,
checks and Clippy passed with existing warnings including process spawn sites
outside the changed lines. The earlier [TLC commands](../2026-12-16-core-tui-verification/OUTCOME.md)
also passed again with 139968, 56, 132 and 116 distinct states respectively.

## Explicitly not claimed

These local checks used a working checkout. Release qualification runs on the
pushed commit. The existing bounded models cover layout and settlement, not
visual quality or exit reporting. No native Linux or Windows run is claimed here.
