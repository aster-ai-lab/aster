# Tool hierarchy and command previews

On published CLI `0.4.10`, two reads folded under `Read 2 files`. Opening the group drew its members as flat rows. The subsequent successful command drew its title alone and kept all five output lines behind its existing expansion action. The same fixture now draws an explicit branch for each expanded child and shows the beginning of completed command output with an exact count of additional non-empty lines.

| Native macOS arm64 PTY | Published 0.4.10 | Candidate 60ee7d0 |
| --- | --- | --- |
| Folded exploration, 140×40 | One `Read 2 files` header | Same header, both paths hidden |
| Keyboard-expanded exploration, 140×40 and 68×18 | Two flat rows | Two child branches, preserving both paths including `beta-报告.txt` |
| Completed shell command, 140×40 | Title only | First two genuine output lines, then `… 3 more lines` |
| Completed shell command, narrower 68×18 | Title only | Title only |
| Keyboard-expanded command | All five output lines retained | All five output lines retained |
| Live command, 140×40 then 96×28 | Tail shows three, then two rows | Same live tail. Settlement shows the first output row and `… 4 more lines` at 96×28. An exact ACP completion receipt retains all five output lines. |

The release pair reported `aster-cli-pair-v1:03d348f6e7da7d9e84a1e9c3e405ccc28112dd2f:aarch64-apple-darwin`. Exact candidate `60ee7d0bd7efd96a24054b3f447e3d579b786058` used CLI `0.4.11`, ACP `9.3.10`, and shared build ID `aster-cli-pair-v1:e54c4ce7d8806b236b8c2882e4d9434bc46b2141:aarch64-apple-darwin`. Both replays used the same hermetic provider, actual Bash process, PTY decoder and keyboard actions. The checkout checks format with `cargo fmt --all -- --check` and whitespace with `git diff --check`.

- [Published replay](before/replay.log), [flat wide children](before/expanded.txt), [completed title alone](before/collapsed.txt)
- [Candidate replay](candidate-60ee7d0/replay.log), [wide children](candidate-60ee7d0/expanded.txt), [narrow children](candidate-60ee7d0/expanded-narrow.txt), [command preview](candidate-60ee7d0/collapsed.txt), [expanded command](candidate-60ee7d0/command-open.txt)
- [Live tail](candidate-60ee7d0/stream-running-wide.txt), [completed preview](candidate-60ee7d0/stream-completed.txt), [wire receipt](candidate-60ee7d0/stream-receipt.json)

The first concurrent candidate trial reached an idle connected composer with the submitted words still present as a draft, before any provider call. The repeated hierarchy trial submitted once and completed all checks. A separate 12-trial comparison submitted on the first Enter with exactly one provider request every time. Each pair ran four bracketed-paste-plus-Enter bursts and two trials with visible text before Enter. The initial retained-draft event remains unexplained. [Initial trial](diagnostics/initial-cold-trial.log) · [Retained draft](diagnostics/initial-unsent-draft.txt) · [Isolated comparison](diagnostics/cold-submit-results.json)

## Reproduce

Set `TMPDIR` to the desired scratch volume and use the same decoder as the [Goal inset replay](../2026-12-03-tui-goal-insets/OUTCOME.md).

```sh
python3 -B docs/evidence/code/2026-12-03-tui-tool-hierarchy/replay.py "$PWD" "$RELEASE_PAIR" "$VT" "$OUTPUT/before" --check-stream
python3 -B docs/evidence/code/2026-12-03-tui-tool-hierarchy/replay.py "$PWD" "$CHECKOUT_PAIR" "$VT" "$OUTPUT/after" --updated --check-stream
```

## Explicitly not claimed

The fixture measures direct macOS PTYs with synthetic tool results. A keyboard test opens the group and command output. Native terminal font differences, mouse expansion, other platforms, all tool categories, and all fresh-session timing conditions are outside this sampling.
