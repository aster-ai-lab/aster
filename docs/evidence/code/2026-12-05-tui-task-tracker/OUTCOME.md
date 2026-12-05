# Fullscreen task list presentation

On the previous layout the native Terminal replay showed the completion fraction, a horizontal progress bar, a colored vertical rule and a persistent `Ctrl+T` beside the same task list. The regular shortcut bar also showed `Ctrl+T:tasks` in the same frame.

The task list uses one header with the completed and total counts. Task titles and order come from the original plan. Status marks distinguish waiting, current, completed and cancelled tasks. The focused selection and close control use the existing pane geometry. The shortcut bar shows the task filter when the list has focus. At short heights one line displays the current task and the key to expand the list. The status bar retains the counts when the list is closed.

## Reproduce

Build both executables from the repository root with the pinned Rust toolchain and the Studio submodule initialized. The task-pane suite contains nine cases, including display-width clipping of a Chinese title and contextual keyboard hints. The loopback Goal fixture covers three native frames, eight PTY frames in each density preference and the focus and collapse sequence. The capture driver, screenshots, cell receipts and logs are in `target/issue-scratch/release-942-052.SZQDgbYM` under the primary checkout.

```sh
cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp
cargo test --locked -p aster-pager --lib views::todo_pane:: -- --test-threads=1
cargo clippy --locked -p aster-pager --all-targets --no-deps
python3.12 -B "$SCRATCH/tracker/capture-tracker.py" "$PWD" "$SCRATCH/tracker/after-suite" "$SCRATCH/tracker/after"
python3.12 -B docs/evidence/code/2026-12-03-tui-goal-insets/replay.py "$PWD" "$SCRATCH/tracker/after-suite/pair" "$SCRATCH/vt-cells" "$SCRATCH/goal-default" --expect restored --check-goal-collapse
python3.12 -B docs/evidence/code/2026-12-03-tui-goal-insets/replay.py "$PWD" "$SCRATCH/tracker/after-suite/pair" "$SCRATCH/vt-cells" "$SCRATCH/goal-compact" --compact --expect restored --check-goal-collapse
```

## Explicitly not claimed

The manual visual acceptance covers the macOS arm64 fullscreen task pane. The background jobs dashboard and the Goal detail overlay use their existing presentation.
