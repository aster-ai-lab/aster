# Pure K CLI, ACP and Core stable qualification

The baseline was `7cf2f5fe1110ebcdd39f4f4898e7fc89040496f0` on
`origin/main`. Tests ran in isolated source copies with the changes under
review, separate from concurrent KTUI and desktop work. The revision in
development version strings is the baseline. The K source digest identifies
each actual input set. Neither copy is a publication artifact.

Host checks ran on macOS 27.2.1 arm64, Python 3.12, pinned K 0.9.3,
KTUI 1.0.0 and Bombadil 0.9.0. Local model and account fixtures used
loopback. The Linux cross compiler was Zig 0.17.1.

## Changes exercised

- The CLI rejects malformed session IDs before opening ACP. It checks the
  local summary, workspace and expected directory, then requests retirement
  only from the matching sibling. ACP distinguishes a missing journal from
  a conflicting one under its existing record checks.
- YOLO permits external file targets. Default and accept-edits modes,
  explicit denials, reserved paths and workspace-only indexes retain their
  restrictions. File results use absolute names outside the workspace.
- The terminal keeps outcome and review status without a failed-check tally.
  Help includes `/goal status`. F2 has a typed key code. An active prompt
  retains its draft on the help shortcuts.
- Sharing remains disabled. Both entry points must refuse without upload,
  including with a populated session and synthetic account. The slash
  property requires exactly one refusal and identifies it as `share`.
- The SDK runner checks both copies of the repository fixture before
  starting. The input at
  `crates/code/fixtures/agent-release-contract/.aster/asset.acl` had SHA-256
  `8b90285c42186b20597fe2b7667ae5e7976f8980394c947d46112f15c5040d54`.
  Earlier results from an incomplete source copy were excluded.

## Commands and observations

The final K input digest was
`5ba60815958335777df2f36cff7078df0b90696ada61d5d0c2ad3fc4d719ade7`.
The local functional pair used `python3 scripts/kact/tui_pair.py target/native/pair`
with a test-only Clang wrapper appending `-O0`. The following commands used
`ASTER_K_PAIR=$PWD/target/native/pair/bin` and
`PYTHONPATH=$PWD/scripts/kact`.

- `python3 -m unittest test_k_cli_startup -k sessions_delete -k yolo -v`
  passed 6 tests. Five cover cross-directory deletion and adjacent resume,
  argument validation, mismatched records, an external ACP and a different
  sibling build. One covers external paths, spaces, non-ASCII names, batch
  reads, listing, grep, indexed search scope and writes.
- `python3 -m unittest discover -s scripts/kact -p 'test_k_cli_*.py' -v`
  ran 158 tests. 155 passed and three public registry tests were skipped.
  `python3 -m unittest test_k_share -v` passed 2 refusal tests.
- `python3 scripts/kact/test_k_long_session.py --pair "$ASTER_K_PAIR" --out target/native/long`
  passed 100 turns, 10 reads and 5 reloads. The ledger had 332 records.
- `python3 k/verification/terminal/slash_checks.py --ktui-screen "$ASTER_K_PAIR/aster" target/slash-real.json`
  verified 106 actions and the disabled share refusal. After clearing,
  this test resumes the original ID. Interactive `--continue` can pick
  the newly created empty session. The ordinary chat suite exercises
  `--continue` after a populated turn.
- `python3 -m unittest test_tui_native_ci test_release_cli test_sdk_checks test_k_bombadil_cli test_k_bombadil_terminal.ReplayTests -v`
  passed 21 tests. `python3 tests/cli_musl.py` and
  `python3 tests/acp_musl.py` each passed 4 tests.
  `kact --validate -W .github/workflows/qualify-k-native.yml` passed.

## Distribution checks

- `python3 scripts/kact/tui_native_ci.py --target darwin-arm64 --out target/optimized`
  completed with the default optimization settings. The collector's
  `tui_native_ci.validate` checked the resulting packet. The installed pair
  opened a new session and the standalone ACP archive passed readback.
  Its pair and the functional pair have identical CLI input manifests
  and distinct binary hashes. The functional results below refer to the
  test build.
- For `linux-x64-musl` and `linux-arm64-musl`,
  `python3 scripts/kact/tui_pair.py "target/$target" --target "$target"`
  and `python3 tests/cli_musl.py --no-launch --machine "$machine" "target/$target/bin/aster" "target/$target/bin/aster-acp"`
  passed for x86_64 and aarch64 respectively. All four checksums passed
  `shasum -a 256 --check SHA256SUMS` in each bin directory.
  `tui_matrix.assess` verified both pairs and both closed archives.
  Both native receipts remain missing.

## Offline Bombadil

The runner used `k_bombadil.run_group` and `k_bombadil.replay` for the
individual domains under `target/bombadil`. The backend used
`quality_external.build_sdk` and
`python3 scripts/kact/k_bombadil_backend.py --pair "$ASTER_K_PAIR" --out target/bombadil/backend --resume`.
Three attempts to compile the debug edge probe on the initial source
copy exceeded 1,200 seconds. With approval, only its compilation ceiling
was changed to 90 minutes. The pinned debug build completed on the final
copy. Pausing the host interrupted round three. Both completed traces
were checked with `sdk_checks.inspect` against the probe hashes, then
archived with the interrupted attempt. `sdk_checks.check_runs` used the
same compiled probe to produce three fresh runs. No interrupted traces
count towards the totals.

`python3 scripts/kact/k_bombadil.py --pair "$ASTER_K_PAIR" --out target/bombadil --audit`
passed. The local `summary.json` SHA-256 was
`912327faa1842853bd76b557e2f18479aab27f3e1e5c6229710186b013b5d66f`.
Across three runs and three reproductions, the 2,430 actions break down
as follows.

| Domain | Actions |
| --- | ---: |
| CLI | 864 |
| Recovery | 120 |
| Slash including six required refusals | 660 |
| ACP | 102 |
| Tools | 174 |
| Effects | 156 |
| Catalog | 18 |
| SDK | 54 |
| Additional SDK checks covering 82 operations | 282 |

The terminal driver separately passed 23 scenarios in each of three
rounds, with 69 unique traces, 3,920 states and 438 inputs. All three
help runs included `/goal status`. With
`K_BOMBADIL_RESULTS=$PWD/target/bombadil`,
`python3 -m unittest test_k_bombadil_terminal -v` passed 14 controls.

## K suite and native probes

`python3 scripts/kact/tui_test.py --ktui-screen target/native/pair --out target/native/tests`
ran 147 K cases. 146 passed on the first attempt. The host pause caused
a timeout in dispatch case 50. In the same prepared project layout,
`k test verification/tui/dispatch_test.k --filter test_click_regions_are_half_open_and_meter_rounding_is_stable --build -O0 --debug --require-tests --timeout 240 --json`
passed the remaining case. The original aggregate process exited nonzero.

The remaining probes ran separately, in order. Using `tui_pair.prepare`
and the pair's client lock, `k build verification/acp_client/main.k --offline`
and `k build verification/terminal/main.k --offline` supplied the harnesses
for `smoke.py` and `pty_checks.py`. The original ACP smoke expected
interactive continuation to skip a newly opened empty session. The client
has included empty interactive sessions since `882d0f229`. The revised
smoke checked populated replay, the exact empty session ID, and headless
continuation of the populated session. All 7 ACP and 4 PTY cases passed.
The terminal drivers `chat_checks.py --ktui-screen`, `slash_checks.py --ktui-screen`
and `registry_checks.py` passed 17 chat cases, 107 slash observations
and 10 registry checks respectively.

The standalone ACP smoke source changed after the Bombadil run. The
archived SDK manifest pins the earlier copy of that verification file.
The application sources, compiled pair and Bombadil drivers did not change.
Replay the archived evidence from its frozen source directory.

## Release limits

- `python3 -m unittest test_k_tui_hints test_k_tui_recovery -v` ran
  9 tests. Seven passed. Two footer tests had four failing subtests
  expecting Ctrl+c cancel or exit while the baseline rendered Shift+Tab
  mode. Concurrent KTUI work on those tests was excluded.
- `python3 -m unittest discover -s scripts/kact -p 'test_tui_*py' -v`
  on the baseline ran 81 tests with 60 passes, 7 skips and 14 errors.
  The absent historical inputs were `B43-stdio/report.json` and
  `B05-visual/manifest.json`. No substitute receipts were created.
- While local checks ran, main advanced to `e8e2a1631`. Its changed
  paths had no intersection with the tested pair's source manifest
  or the files in this change. A fresh CI build of the committed revision
  is still required.

## Explicitly not claimed

No live provider tests, paid calls, Kylin VM, native Windows or Linux
execution, historical Rust parity, or six-target release qualification.
No public release, tag or channel changes. CLI 0.6.3 and ACP 9.5.1 are
already released. Neither version may be overwritten. The native
qualification workflow is read-only and the existing mixed CLI release
workflow does not establish a pure K release.
