# Compact TUI and mouse controls for CLI 0.5.18

Local verification on macOS arm64 with Rust 1.97.1, default CLI and ACP features, the initialized Studio submodule, CARGO_INCREMENTAL=0 and RUST_MIN_STACK=8388608. The checkout included unrelated Core and ACP edits. GitHub qualification uses the committed tree.

## Observations

- The running layout now uses zero outer vertical padding, a one-column horizontal margin and no blank row between the running status and the composer. The first tighter layout missed a scrollbar drag near column 87 in an 88-column terminal. Restoring the two-column drag target passed the PTY regression.
- The transcript folds a single read into a tool summary. At 88 columns and 12 rows the bottom offset changed from 18 to 19 and back when a short live thought followed the read. Total height changed from 30 to 31 and back. The regression checks that both values stay fixed across start and finish. Expanded thoughts keep their height.
- A rendered Shift+j/k hint had no hit targets. The test failed at the first key before the change. Each key now gets its own target. Confirmation uses the displayed binding. Footer events require the surface that painted them to still own the keyboard. The permission caption opens settings without changing the permission.
- Tests exercise rendered caption positions, task controls, a grouped read, command preview, queue actions and resize. Real PTY tests use local mock responses.

## Commands and results

Passed the following checks.

```sh
cargo metadata --offline --format-version 1 >/dev/null
cargo fmt --all -- --check
cargo test --locked -p aster-pager -p aster-pager-render --lib -- composer_layout_tests views::agent:: mouse scrollbar appearance:: shortcut key_owner card_ turn_status agent::tests hover scrollback:: views::tasks_pane:: views::queue_pane:: views::prompt_widget:: --test-threads=4
cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp && target/debug/aster --build-id && target/debug/aster-acp --build-id && test "$(target/debug/aster --build-id)" = "$(target/debug/aster-acp --build-id)"
cargo clippy --locked -p aster-pager -p aster-pager-render --all-targets --no-deps
cargo check --locked --workspace --all-targets
cargo check --locked -p aster-core --features ci-all,deep-live
git diff --check
```

The filtered suite passed 1,992 pager and 165 render tests. The Core feature check ran before the final footer edit. Both debug binaries reported the same build ID `aster-cli-pair-v1:41a3c0c3a43ee2faf555a212cda75e23a8fec977:aarch64-apple-darwin`. Clippy reported existing warnings in unchanged code including the workflow URL conditional, prompt index handling and info row calculation. No diagnostics identified in the changed lines.

The previously built test drivers ran against the fresh pair. The queue probe was a temporary driver based on shipped_tui_e2e. It sent terminal mouse events to the painted send, edit, cancel and close controls in four stalled turns. All four actions passed in one test. The shipped lifecycle and session selection passed 15 tests including stop, the mouse recovery driver passed one and the launch/resume/delete tour passed one.

```sh
export ASTER_TUI_BIN="$PWD/target/debug/aster" ASTER_ACP_BIN="$PWD/target/debug/aster-acp" RUST_MIN_STACK=8388608; ( cd crates/code/acp && ../../../target/debug/deps/shipped_tui_e2e-397235bf03fefdac terminal_lifecycle session_controls::resume mouse_stop_ctrl_c_and_send_now --test-threads=1 && ../../../target/debug/deps/tui_mouse_scroll_recovery_e2e-109d2a942b379e65 --test-threads=1 && ../../../target/debug/deps/queue_click_probe-41680d814df4b894 queue_click_probe --nocapture && ../../../target/debug/deps/shipped_tui_e2e-397235bf03fefdac --exact shipped_tui_launch_resume_and_visible_commands --nocapture )
```

TLC completed TuiMouseTargets with 64,800 distinct states and TuiInlineBounds with 139,968. Both queues emptied with no errors.

```sh
dir=$(mktemp -d)
for name in TuiMouseTargets TuiInlineBounds
do
  target/aster-formal-tools/temurin/Contents/Home/bin/java -XX:+UseParallelGC -Xmx1g -cp target/aster-formal-tools/tla2tools-1.7.4.jar tlc2.TLC -workers 1 -metadir "$dir/$name" -config "specs/tla/$name.cfg" "specs/tla/$name.tla" > /tmp/aster17-$name.log || exit 1
  tail -6 /tmp/aster17-$name.log
done
```

## Explicitly not claimed

No native Windows or Linux runs locally. The finite models cover target geometry and bounds. They do not prove the Rust implementation, every modal, all terminal emulators or all possible causes of visual movement. The temporary probe is excluded from the repository.
