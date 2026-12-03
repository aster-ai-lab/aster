# Goal transcript insets and follow-up height

In published CLI `0.4.10`, the sent Goal was one shaded row under the explicit compact preference while the empty running follow-up used three. The checkout allows the configured transcript inset in fullscreen above 16 rows. The empty normal follow-up uses one shaded row. The separate usage and keyboard rows remain on the page canvas.

| Native PTY fixture | Published 0.4.10 | Local English pair |
| --- | --- | --- |
| 140×42 sent `/goal`, explicit compact mode | 1 shaded row | 3 shaded rows |
| Empty live follow-up at 140×42 and 68×18 | 3 shaded rows | 1 shaded row |
| Empty live follow-up at 68×16 and 68×14 | 1 shaded row | 1 shaded row |
| Two Chinese draft rows inserted using Alt+Enter, 140×42 and 68×18 | 2 draft rows with real top and bottom insets | Same text, input caret, and insets |

The release pair reported `aster-cli-pair-v1:03d348f6e7da7d9e84a1e9c3e405ccc28112dd2f:aarch64-apple-darwin`. Both old compact and default runs passed eight baseline frame checks. The first checkout pair with the padding changes reported `d261fc05e4c33c34036fba9437b2b5b42e89aef4` and passed the same 16 checks. The later English Goal pair reported `aster-cli-pair-v1:8170ead15edd9eee1324dbdef72d73bc0fcec36a:aarch64-apple-darwin`; its compact replay passed eight checks and used the actual Tasks keyboard sequence to focus, hide, resize, and restore. Expanded Tasks displays the count. When hidden, the header reads `Goal active 0/2`. The user's Chinese prompt and task text retain their original characters.

- [Release compact colors and rows](before/compact/checks.json), [release default comparisons](before/default/checks.json)
- [Old focused caret failure](before/before-empty-unit.log), [old transcript inset failure](before/before-bubble-unit.log), [four passing layout selectors](after-english/layout-tests.log)
- [English live replay](after-english/english-goal-insets.log), [recorded PTY colors and rows](after-english/checks.json)
- [Expanded Goal](after-english/fullscreen-goal-tasks-expanded-wide.txt), [68×18 collapsed Goal](after-english/fullscreen-goal-tasks-collapsed-narrow.txt), [two-line Chinese draft](after-english/fullscreen-draft-narrow.txt)

## English labels

The source inspection covered fixed literals in Pager, Pager Render and Minimal, including the composer, scrollback blocks, overlays, palette, settings, permission panels and workspace controls. The remaining fixed non-English strings in rendering code were matches for the old Goal status format. Formatted history recognizes just the exact stock headings, progress, section names and run notes emitted by the historical ACP path. The legacy source, copied text, exported Markdown, step names, evidence and filenames retain their original characters. Unicode, bidi and paste fixtures continue to cover non-English user data.

The versioned English checkout pair passed the updated shipped PTY test covering a Chinese Goal prompt, the English pause, resume and cancel receipts, and a Chinese model language instruction. On the same pair the remaining frozen harness passed 47 other cases, with two existing ignores and the outdated localized test excluded. Its connector timing test passed at three workers after an independent parallel run timed out at the handshake. These runs precede the tool hierarchy patch.

## Reproduce

Compile the decoder from the pinned toolchain using the `vt100` dependency built by the ACP tests. Supply the directory containing the verified executable pair and capture output in a separate directory.

```sh
rustc --edition 2024 -L "dependency=$DEP_DIR" --extern "vt100=$VT100_RLIB" docs/evidence/code/2026-12-03-tui-goal-insets/vt_cells.rs -o "$VT"
python3 -B docs/evidence/code/2026-12-03-tui-goal-insets/replay.py "$PWD" "$RELEASE_PAIR" "$VT" "$OUTPUT/before" --compact --expect release
python3 -B docs/evidence/code/2026-12-03-tui-goal-insets/replay.py "$PWD" "$CHECKOUT_PAIR" "$VT" "$OUTPUT/after" --compact --expect updated --check-goal-collapse
```

## Explicitly not claimed

These measurements cover actual macOS arm64 PTYs using the local fixture and decoded SGR background cells. Further coverage conditions include the caller's exact terminal grid, their historical session state, other native terminals and the release packaging of the local candidate. At the narrower live fixture size the older sent bubble can scroll above the viewport, so the 68×18 inset itself is checked by the Ratatui geometry test.
