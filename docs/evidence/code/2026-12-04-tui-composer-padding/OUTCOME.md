# TUI follow-up composer padding

The published macOS arm64 CLI 0.5.0 reproduced the reported one-row input in a live fullscreen turn. The regression replay compared actual background cells in a native PTY. At 140×42, the placeholder's background differed from both immediately adjacent rows in the default and explicit compact preferences. The published pair failed the restored-padding expectation on the first 140×42 frame. In a separate ordinary response, an empty composer, one line of Chinese input and the cleared composer measured one, three and one shaded rows.

Commit `243a56331` originally derived the composer pads from viewport height. Commit `60ee7d0bd` later made an empty live follow-up request zero top and bottom padding. The composer used that style for both desired height and drawing, so entering the first character could add two rows while clearing it could remove them. The current style again derives both pads from viewport height. It requests one row on each side above 16 rows and uses the existing short-window fallback at or below 16 rows. The same style sizes and paints the placeholder and the draft. [December 3 composer acceptance](../2026-12-03-tui-goal-insets/OUTCOME.md)

The previous running-composer test expected the caret on the first row of the prompt. The updated assertion measures the caret from the top inset and verifies the blank cells and their background along both edges. The shell's status row is checked on the page canvas below the composer. The December 4 stable manifest still selected CLI 0.5.0. Both retained checkout executables matched the hashes in the native PTY receipt. [CLI stable channel](https://github.com/aster-ai-lab/aster/releases/tag/aster-cli-stable)

The current macOS arm64 pair passed eight Goal frames in default mode and eight in explicit compact mode. The empty input used three shaded rows at 140×42 and 68×18, and one at 68×16 and 68×14. It restored three on growing back to 140×42, including with scrollback focused. Both normal-size views retained the two-line Chinese draft and the transcript insets. An ordinary response at 140×42 kept the same three shaded rows when empty, after one line of Chinese input, and after clearing it. The usage row painted on the page canvas. [Native PTY cells and pair digests](native-pty.json)

The broader fullscreen and Minimal chrome replay reported the same six usage-text expectation failures on the published pair and the current pair. The fixture expects `Σ 0 tokens` during the turn and `Σ 84k tokens` afterward. Both pairs displayed `Σ 18 tokens` and `Σ 84.1k tokens` in the compared ordinary turn. The remaining chrome assertions and both compact-preference toggles passed.

The first unit run exposed a setup gap at 68×17: the direct draw helper still used noncompact appearance, so the draft viewport showed one of two lines. Both native pairs showed the two lines and both blank rows at that size. The unit fixture now applies the existing automatic compact rule used by the app before drawing the frame.

With Rust 1.97.1, all 338 selected Pager tests and the all-target workspace check passed. Pager Clippy passed with existing warnings outside the changed lines. The repository dependency and CLI pair checks passed 34 cases. Scoped Rust formatting and `git diff --check` passed. Workspace formatting flagged the existing Studio files `document_processing_tests.rs`, `document_processors.rs` and `document_processors_tests.rs`. The CLI pair, terminal frames and command logs are in `target/issue-scratch/tui-composer-padding.HOeTDa7a`.

## Reproduce

Use the pinned Rust toolchain from the repository root with `apps/studio` initialized. Build both executables and use the same native VT cell decoder as the existing Goal replay.

```sh
cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp
cargo test --locked -p aster-pager --lib -- composer_layout_tests views::prompt_widget::tests views::agent:: app::agent_view::render::tests --test-threads=1
cargo clippy --locked -p aster-pager --all-targets --no-deps
cargo fmt --all -- --check
cargo check --locked --workspace --all-targets
python3.12 -B docs/evidence/code/2026-12-03-tui-goal-insets/replay.py "$PWD" "$RELEASE_PAIR" "$VT" "$OUTPUT/before" --compact --expect restored
python3.12 -B docs/evidence/code/2026-12-03-tui-goal-insets/replay.py "$PWD" "$PWD/target/debug" "$VT" "$OUTPUT/default" --expect restored
python3.12 -B docs/evidence/code/2026-12-03-tui-goal-insets/replay.py "$PWD" "$PWD/target/debug" "$VT" "$OUTPUT/compact" --compact --expect restored
```

## Explicitly not claimed

Native coverage is limited to the recorded macOS arm64 terminal sizes with a loopback provider.
