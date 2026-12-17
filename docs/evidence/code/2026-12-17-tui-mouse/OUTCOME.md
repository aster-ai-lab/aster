# Fullscreen mouse interaction in CLI 0.5.16

On an 88 × 34 PTY with 95 history lines, starting a drag in column
87 originally left the tail visible. The track now includes the unused
gutter. A click without a prior hover could also leave the pointer stuck.
The regression checks a move off the track, over the follow arrow, and
back to blank space using the emitted OSC 22 sequences.

The command hint opens the palette on click. Usage and shortcuts occupy
rows 33 and 34. The stalled-turn test checks hover and cancellation on the
closing bracket of the stop control, keyboard cancellation and send-now.

## Local verification

macOS arm64, Rust 1.97.1, macOS SDK 26.5, default features except where
listed. The checkout also contained concurrent local Core and ACP edits.
Only the terminal changes and ACP test changes belong to this patch.

```sh
export SDKROOT="$(xcrun --sdk macosx26.5 --show-sdk-path)" CARGO_INCREMENTAL=0
unset NO_COLOR
cargo fmt --all -- --check
cargo check --locked --workspace --all-targets
cargo check --locked -p aster-core --features ci-all,deep-live
cargo clippy --locked -p aster-pager -p aster-acp --all-targets --no-deps
cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp && target/debug/aster --build-id && target/debug/aster-acp --build-id && test "$(target/debug/aster --build-id)" = "$(target/debug/aster-acp --build-id)"
RUST_MIN_STACK=8388608 cargo test --locked -p aster-pager --lib -- mouse scrollbar shortcut turn_status agent::tests hover
cargo test --locked -p aster-acp --test tui_mouse_scroll_recovery_e2e
RUST_MIN_STACK=8388608 cargo test --locked -p aster-acp --test shipped_tui_e2e -- mouse_stop_ctrl_c_and_send_now_release_a_stalled_turn --test-threads=1
git diff --check
```

The paired build IDs matched. 476 focused pager tests and two PTY tests
passed. Workspace and feature checks ran before the final pointer reset
change. The pager build and both PTY tests ran again after that change.
Clippy reported existing warnings, including a collapsible match in the
unrelated web-fetch link renderer.

## Bounded checks

```sh
tlcdir="$(mktemp -d)"
for name in TuiMouseTargets TuiInlineBounds; do
  java -XX:+UseParallelGC -Xmx1g -cp target/aster-formal-tools/tla2tools-1.7.4.jar tlc2.TLC -workers 1 -metadir "$tlcdir/$name" -config "specs/tla/$name.cfg" "specs/tla/$name.tla"
done
```

TLC found no invariant violations. Mouse geometry covered 64,800 distinct
states (129,600 generated) including gutter exclusion from content and
clipped labels. The existing inline bounds model covered 139,968 distinct
states (279,936 generated). Both queues drained.

## Explicitly not claimed

These finite models do not prove the Rust implementation or event timing.
The tests use real binaries with a fixture provider and an emulated iTerm2
PTY. They do not verify native pointer pixels, window padding outside the
terminal grid, host scrollbars or native Windows and Linux input.
