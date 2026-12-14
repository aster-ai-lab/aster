# CLI release qualification through a real PTY

The [CLI release qualification](../../../../.github/workflows/qualify-aster-cli.yml)
already builds both shipped executables and gates release tags by the exact
source SHA. Its Linux job now also runs `shipped_tui_e2e` and
`tui_913_hermetic` against the pair. The step stages both executables in a
private temporary directory, verifies their build IDs, exports both paths
to the test harnesses, and removes the staged files on exit. It runs
immediately after the paired build. The first local run against the existing
`target/debug` directory found mismatched build IDs and stopped before
running a test. The directory had an ACP binary from a separate Cargo
test invocation.

The default suites cover historical navigation and search, resize and
paste, resume and retry, session controls, and the TUI–ACP connection.
The [search mailbox outcome](../2026-12-12-search-mailbox/OUTCOME.md)
records the same two suites passing on current macOS and Linux arm64
binaries alongside the standalone goal-setup deadline case.

## Verification

The real macOS run used Rust 1.97.1 on arm64 and rebuilt the pair with
`cargo build --locked --jobs 2 -p aster -p aster-acp --bin aster --bin aster-acp`.
Then Bash ran the workflow's PTY shell body with the real Cargo test
command. Both staged executables reported
`aster-cli-pair-v1:2c6fbb96a511b538ca55ddfe3d2d6ac9ebcdf684:aarch64-apple-darwin`.

| Check | Observed result |
| --- | --- |
| `uv run --no-project --python 3.13 python3 tests/cli_release_workflow.py` | 24 passed. The new case ran the step's shell body against matching, different, and empty build IDs. It checked both test targets, the staged binary paths and cleanup. |
| `uv run --no-project --python 3.13 python3 tests/code_release_workflow.py` | 7 passed. |
| `python3 tests/cli_pair_identity.py` | 3 passed. |
| `python3 tests/cli_pair_delivery.py` | 23 passed. |
| `uv run --no-project --python 3.13 python3 tests/release_governance.py` | 20 passed. |
| Ruby YAML parser and `git diff --check` | Passed. |
| Rebuilt Core unit executable with `RUST_MIN_STACK=8388608` and `--test-threads=2`, after the parallel Clippy and PTY jobs had exited | 6,210 passed, 0 failed, 35 ignored in 686.30 seconds. The same 5-second guards and assertions ran. |
| Workflow PTY body on macOS with the freshly built pair | `shipped_tui_e2e` passed 59 cases with 2 ignored in 148.93 seconds. `tui_913_hermetic` passed all 14 cases in 15.63 seconds. |
| `cargo test --locked --jobs 1 -p aster --bin aster -- --test-threads=4` | 58 passed, 0 failed, 0 ignored. |

The first two CLI unit build attempts exhausted local disk space while
writing dependency archives before the tests started. After removing
regenerable outputs from this campaign, the single-job command completed
with the original test settings.

## Formal verification

After the PTY gate passed, `model-check-design.sh` from the pinned
dmoka/skills revision ran both bounds for all seven models again. All
14 runs passed, with deadlock checking enabled and empty final state
queues. Both search bounds reached all eight actions, with 62 and
190 distinct states. The anchor and freeze checks passed. The
escape-hatch checks reported zero.

The same revision's `bmc-run.sh` verified the ACP frame arithmetic with
5 of 5 cover points and the bounded Git worktree predicate with 3 of 3.
The transition mappings, proof scope, and search counterexamples are
retained with the [mailbox model evidence](../2026-12-12-search-mailbox/OUTCOME.md#formal-verification).
[Pinned dmoka/skills revision](https://github.com/dmoka/skills/tree/d1006e14b02b3aa8ea2c4e7532eeeb6db1b41ede)

## Explicitly not claimed

- GitHub-hosted Ubuntu execution of the new step requires a run from this
  worktree's sources. Linux evidence so far comes from the separate arm64
  execution recorded above.
- Windows ConPTY remains unverified on this worktree. The host has Xcode
  Command Line Tools, and the full workspace check still requires full
  Xcode for the Capture build.
