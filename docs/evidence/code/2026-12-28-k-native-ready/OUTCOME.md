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

## Native release entry point and patch versions

On the isolated 0e9b3b9af checkout, the original release receipt validator
rejected the optimized K terminal with "Missing native K release receipt".
The new release build uses the KTUI builder and validates both native probes,
the pair manifest and the checked-out revision. A moving HEAD during two
local builds caused a revision rejection. The second build passed when
rechecked at its actual revision in a detached checkout.

Before the version update, ran the following offline checks.

- With TUI_ANCHOR set to the existing test artifact,
  `python3 -Bu -m unittest discover -s scripts/kact -p 'test_tui_*py' -v`
  passed all 81 tests, including all seven observer tests.
- The earlier CLI discovery command passed 155 and skipped 3 public-registry
  tests. The hints, recovery and share modules passed 11 tests.
- `python3 tests/release_governance.py`, `python3 tests/cli_release_workflow.py`
  and `python3 tests/cli_pair_delivery.py PairDelivery` passed 20, 26 and 23.
- `python3 scripts/kact/formal.py --output target/proof-stable` verified and
  replayed 302 obligations and checked 257336 distinct states in 14 models.
  `tui_proof.py --out target/proof-tui` verified 54 obligations and reported
  271 application FFI assumptions. `formal_state.py --output target/state-backend`
  passed 51432 states across 5 models including the previously missing
  BtwSideChannelIsolation model from the concurrent KTUI work.
  `tui_state.py --out target/state-tui --anchor "$TUI_ANCHOR"` passed the
  271453-prefix projection and its routing and editor checks.

With the 0.6.4 and 9.5.2 metadata and K digest
`f927e7edfd8871e22275c338e52134f5f7b353ae1c10017c2f73c8696234cc05`,
K 0.9.3 lock generation and locked verification passed offline.
`cargo metadata --locked --offline --no-deps --format-version 1` and
`cargo fmt --all -- --check` passed. Only the three product versions changed
in Cargo.lock. `kact --validate -W .github/workflows/release-aster-cli.yml` passed.

- `python3 scripts/kact/tui_native_ci.py --target darwin-arm64 --out target/new`
  built the optimized pair and standalone ACP. The native archive checks,
  `bash scripts/package-aster-cli.sh macos target/new/pair/bin "$archive"`,
  `python3 scripts/kact/release_cli.py macos --pair target/new/pair --archive "$archive"`
  and release_cli.check_download passed.
- `python3 -Bu -m unittest test_release_cli test_tui_native_ci test_release_acp test_release test_tui_matrix test_k_cli_startup test_k_share test_k_tui_hints test_k_tui_recovery -v`
  passed 58. `python3 tests/code_release_workflow.py` passed 8.

## Explicitly not claimed for the patch

Local artifacts carry the base revision and are not publication inputs.
Pre-bump proof counts and previous Actions results cannot qualify a new
commit. No tags, publishing, online evaluation or Kylin validation.
