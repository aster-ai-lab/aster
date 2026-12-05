# Fullscreen TUI outer margins

The published macOS arm64 CLI 0.5.1 used the effective content density flag for the fullscreen viewport. At 120×30, enabling compact mode left one column on each side of both shaded blocks and removed the blank page row above the input. The ordinary view left two columns and retained the blank row. Both views had one shaded padding row above and below the text.

The fullscreen viewport now uses the exterior margins from `pager.toml` at heights above 20 rows. Shorter viewports use the existing one-column margins. The composer, transcript and input panels share the viewport geometry. The reply status gap still honors the appearance setting.

The new frame regression failed on the old layout with margins of one column on both sides where the fixture configured four on the left and six on the right. It passed with those configured margins in both preferences at 120×42, one-column margins at 120×18 and restored configured margins on expansion. The same test checks the page and fill colors on both edges of the blank rows in the composer and the sent message.

Six live macOS Terminal screenshots covered startup, streaming, typing a Chinese draft, settling the reply and streaming and settling in explicit compact mode. The terminal cell replay found a two-column margin on each side of the composer and sent messages, with one shaded row of padding above and below each text row. All three responding frames had one blank page row between the status and the composer. Pixel checks on all six captures independently confirmed the same horizontal edges in both preferences. In the published compact captures both boxes were seven pixels wider per side on the same terminal grid.

The two native PTY Goal replays passed all 16 frames across the default and compact preferences. They covered 140×42, 68×18, 68×16 and 68×14, restored padding on expansion and retained the multiline Chinese draft and sent message padding at normal height. The scoped Pager run passed 346 tests, plus three dropdown chrome tests. Workspace formatting, the all-target workspace check, Pager Clippy and `git diff --check` passed. Clippy and the workspace check reported existing warnings outside the modified code.

## Reproduce

The candidate was built with Rust 1.97.1 on macOS 27.2.1 arm64, from base `1c0f39d6f618fdf3703e4a3c60ff6bfdd3c0ed70` with the local Pager diff. Both tools reported build ID `aster-cli-pair-v1:1102efd6bd00ece7e59da16466e7c14a3103fe86:aarch64-apple-darwin`. Screenshots, replay scripts, cell and pixel receipts, executable digests and command logs are in `target/issue-scratch/tui-outer-margins.BHZnovp0` under the primary checkout.

```sh
cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp
cargo test --locked -p aster-pager --lib -- composer_layout_tests views::prompt_widget::tests views::agent:: app::agent_view::render::tests app::agent_view::subagent_takeover --test-threads=1
cargo test --locked -p aster-pager --lib dropdown_chrome -- --test-threads=1
cargo fmt --all -- --check
cargo clippy --locked -p aster-pager --all-targets --no-deps
cargo check --locked --workspace --all-targets
python3.12 -B "$SCRATCH/capture-macos.py" "$PWD" "$SCRATCH" "$SCRATCH/native"
"$SCRATCH/check-screenshot-edges" "$SCRATCH/native"
python3.12 -B docs/evidence/code/2026-12-03-tui-goal-insets/replay.py "$PWD" "$SCRATCH/pair" "$SCRATCH/vt-cells" "$SCRATCH/goal-default" --expect restored
python3.12 -B docs/evidence/code/2026-12-03-tui-goal-insets/replay.py "$PWD" "$SCRATCH/pair" "$SCRATCH/vt-cells" "$SCRATCH/goal-compact" --compact --expect restored
```

## Explicitly not claimed

Live screenshots and resize coverage apply to the tested macOS arm64 terminal sizes with a loopback provider. Linux and Windows native sessions and custom scrollbar positions were outside this run.
