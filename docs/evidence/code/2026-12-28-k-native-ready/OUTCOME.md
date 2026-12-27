# Pure K native qualification inputs

On macOS arm64, checked an isolated archive of 377dc2088 with the three test
updates. The optimized CLI and ACP pair used K source digest
`5ba60815958335777df2f36cff7078df0b90696ada61d5d0c2ad3fc4d719ade7`.
The concurrent KTUI implementation and its new input controls were excluded.

With PYTHONPATH=scripts/kact and ASTER_K_PAIR pointing at the optimized bin
directory, ran each pattern serially using
`python3 -Bu -m unittest discover -s scripts/kact -p PATTERN -v`.

| Pattern | Passed | Skipped |
| --- | ---: | ---: |
| test_k_tui_hints.py | 4 | 0 |
| test_k_tui_recovery.py | 5 | 0 |
| test_tui_*py | 74 | 7 |
| test_sdk_checks.py | 6 | 0 |
| test_k_bombadil_cli.py | 4 | 0 |

Both widths check ordered empty-draft hints during streaming and after completion.
The B05 rejection test generates a checkpoint-only fixture. The B43 comparison
tests construct independent mutable samples from the checked-in cases and wire table.
No production receipt parser, gate or test timeout changed.
`kact --validate -W .github/workflows/qualify-k-native.yml` passed with a
two-job matrix limit.

## Explicitly not claimed

The historical B05 and B43 raw recordings remain unavailable. Test samples are
not A/B evidence. Seven observer tests require a Cargo TUI_ANCHOR artifact.
No live provider, Kylin, native Linux or Windows results, or release is claimed here.
