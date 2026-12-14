# Core, ACP, and terminal history recovery

## Observed failures and changes

- Minimal mode purged the terminal's saved lines on resize and printed a bounded
  reconstruction. The normal draw path now updates the live viewport and leaves
  saved lines with the terminal. The PTY regression scrolls to an older reply,
  resizes, checks that no saved-line erase command was emitted, sees the same
  reply, and submits another prompt. Fullscreen coverage exercises Page Up,
  resize around a visible content anchor, and Page Down back to the latest reply.
  [XTerm erase-display semantics](https://invisible-island.net/xterm/ctlseqs/ctlseqs.html)
- A failed initial `/resume` left a session ID bound to the failed view. Another
  selection focused that view and did not issue a load. The failure handler
  releases the matching initial binding. The PTY regression corrupts a known
  session's local goal record, observes the load error, repairs the record, and
  re-selects the same session. Reconnect continues to use its own reload window.
- ACP could publish a live session with no `session/info` subscribers and
  discard the watch update. A lookup during the following replay would wait
  until the guard dropped or the 20-second deadline elapsed. The isolated
  production-state regression timed out before the fix and passed after
  `send_replace` retained the value for late subscribers.
- The registered Core `/history` command returned local statistics, then the
  terminal's suggestion RPC sent the command and statistics to the provider.
  A loopback fixture captured that secondary request. ACP now omits title and
  follow-up generation for Core slash commands. The expanded PTY suite also
  exposed a fixture routing error. A non-streaming title request consumed a
  scripted step for a streamed tool turn. The fixture now routes only streamed
  requests through that sequence, with the existing fail-before-pass oracle
  and expected tool output intact.
- The sidecar reader transfers complete frames without copying them and checks
  the 64 MiB limit before growing a frame. The reader and its UI notification
  queue each enforce byte budgets. At the notification limit the reader waits
  for consumer acknowledgement and retains wire order. Terminal output and
  bracketed-paste queues also enforce byte and record limits.
- Core rejects a foreign transcript cursor before reading the log and rejects a
  stale cut before projecting entries. Each page takes ownership of its entries
  into a page-sized vector. Source verification and stable entry IDs remain part
  of the pagination contract.
- Minimal mode retries a missing cursor-position report on a later draw.
  Permanent terminal read and writer failures reach the existing shutdown path.
  File exports build in slices and publish by atomic replacement only after
  successful completion. Permission summaries prefer the typed ACP tool kind,
  and editable text uses grapheme boundaries and terminal cell widths.

## Formal verification

Used [dmoka/skills](https://github.com/dmoka/skills/tree/d1006e14b02b3aa8ea2c4e7532eeeb6db1b41ede)
at `d1006e14b02b3aa8ea2c4e7532eeeb6db1b41ede`. The local TLA+ models use
`c678c052fd9ca13c8b00e5214a8fd3a7d951b541` as the source anchor and annotate the
working-tree changes modeled at those entry points. The invariants were frozen
without a separate human review.

| Model | Promise | Distinct states at sizes 2 and 3 | Mutant caught |
| --- | --- | --- | --- |
| `CoreSessionAdmission` | One build or live owner for a session ID, and no build can publish after agent close | 28, 76 | Allow a second reservation, then separately allow publication after close |
| `AcpLoadPublication` | A lookup arriving after publication sees the live session during replay | 63, 217 | Persist readiness only while a lookup is already waiting |
| `TuiResumeRetry` | A failed initial load releases its binding so the next selection can issue a new load | 7, 10 | Retain the failed binding |
| `TuiSidecarBackpressure` | Pending notifications stay within capacity, and a response follows its queued notifications | 12, 18 | Remove the capacity guard, then separately allow a response before the burst is queued |

The TLC runner from tla2tools v1.7.4 reported `PASS` on all eight runs, with every named action
enabled, zero queued states and deadlock checking enabled. All six mutants
violated their targeted invariant. The ACP publication and TUI retry mutants
replay the failures exercised by the Rust and PTY regressions. The other four
mutants remove guards that are present in the implementation.

Kani 0.68.0 and CBMC 6.11.0 reported `VERIFIED` for
`bmc_proofs::frame_size_matches_ndjson_limit` with 5/5 covers reached. The
harness calls the production frame-limit function directly and checks the
complete pair of native `usize` ranges against an independently widened sum.
Changing `<=` to `<` on a copy triggers the intended assertion at exactly the
cap. The frozen rule hash is
`9a9116b65e2859770f1a29df99e7e7467c240a10902486eec9d8d0bf21556d65`.
The skills' escape-hatch checks reported zero.

From the repository root, with the pinned skill scripts and TLC available,
`"$TLA_SCRIPTS/anchors.sh" specs/tla/CoreSessionAdmission.tla --repo "$PWD"`,
`"$TLA_SCRIPTS/freeze.sh" check specs/tla/CoreSessionAdmission.tla` and
`"$TLA_SCRIPTS/model-check-design.sh" specs/tla/CoreSessionAdmission.tla --workers 1`
replay the base run. Use the corresponding module name for each model. The
larger config changes its sole constant from 2 to 3. Run
`"$BMC_SCRIPTS/bmc-run.sh" target/aster-acp-frame.log kani --harness bmc_proofs::frame_size_matches_ndjson_limit --exact --output-format terse verification/acp_frame_limit.rs`
for the implementation-level check.

## Runtime and build verification

The host was macOS 27.2 on arm64, with Rust 1.97.1 and the pinned Studio
checkout initialized. The product tests use loopback model fixtures.

The final pair was built with
`cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp`.
Both executables returned
`aster-cli-pair-v1:923617f5f9366d45d83090b8384cab2175389065:aarch64-apple-darwin`.
The PTY suites used these immutable copies through `ASTER_TUI_BIN` and
`ASTER_ACP_BIN`, with `RUST_MIN_STACK=8388608`.

| Command or artifact | Observed result |
| --- | --- |
| `shipped_tui_e2e --test-threads=3` | 59 passed, 2 ignored in 175.59 seconds |
| `tui_913_hermetic --test-threads=2` | 13 passed in 52.97 seconds |
| `cargo test --locked -p aster-acp --test shipped_tui_e2e -- --ignored --exact goal_setup::goal_setup_deadline_returns_control_and_preserves_the_goal --test-threads=1` | Passed in 123.82 seconds against the fixed pair. The fixture explicitly supplies the existing 120-second acceptance threshold through the goal planning hard ceiling. |
| `RUST_MIN_STACK=8388608 cargo test --locked -p aster-pager -p aster-pager-minimal -p aster-pager-render -p aster-acp-lib --lib -- --test-threads=4` | 11,854 passed, 4 ignored |
| `RUST_MIN_STACK=8388608 cargo test --locked -p aster-core --lib agent_api::transcript::tests -- --test-threads=2` | 14 passed |
| `RUST_MIN_STACK=8388608 cargo test --locked -p aster-acp --lib -- inflight_session_load_tests plan_replay --test-threads=2` | 8 passed |
| Full ACP unit executable from `crates/code/acp`, with `RUST_MIN_STACK=8388608` and `--test-threads=1` | 592 passed, 10 ignored in 146.85 seconds |
| `RUST_MIN_STACK=8388608 cargo test --locked -p aster-core --test run_control_runtime --test test_session_close_lifecycle --test transcript_concurrent_reads -- --test-threads=2` | 18 passed across the three integration executables |
| Full Core unit executable with `RUST_MIN_STACK=8388608` and `--test-threads=4` | 6,183 passed, 25 failed, 35 ignored. Each failure was run again with `--exact --test-threads=1`. Six passed in isolation. |
| `RUST_MIN_STACK=8388608 cargo test --locked -p aster-acp --test acp_conformance_stdio --test boundary_e2e --test goal_resilience_e2e -- --test-threads=2` | 31 passed across the three integration executables |
| `cargo check --locked -p aster-core --features ci-all,deep-live` | Passed |
| `cargo check --locked -p aster -p aster-acp --all-targets` | Passed |
| `cargo clippy --locked -p aster-core -p aster-acp -p aster-acp-lib -p aster-pager -p aster-pager-minimal -p aster-pager-render -p aster-ratatui-inline -p crossterm --all-targets --no-deps` | Passed with warnings |
| `cargo clippy --locked -p aster-acp -p aster-pager-minimal --all-targets --no-deps` after the fixture changes | Passed with warnings |
| `cargo fmt --all -- --check`, `rustfmt --edition 2024 --check verification/acp_frame_limit.rs`, and `git diff --check` | Passed |
| `cargo test --locked -p crossterm --lib -- event::source::unix::parser::tests closed_input_is_reported_as_eof` and the same command with `--features use-dev-tty` | 3 passed on each event source |
| `python3.13 tests/workspace_dependencies.py` | 8 passed |
| `cargo check --locked --workspace --all-targets` | Blocked by the Capture Swift build. The installed Command Line Tools lack the `SwiftUIMacros.StateMacro` compiler plug-in. |
| `cargo build --locked --profile dev -p aster-pager-pty-harness --bench pty_bench` | The package is absent from the root workspace member set. No mixed-interaction benchmark result was produced. |

A parallel Cargo invocation replaced the shared debug ACP executable during
one intermediate PTY run, so two tests correctly refused the mismatched
product pair. The follow-up copied both binaries into a dedicated directory
and verified the pair's build ID before any PTY launched. The CI terminal
checks now snapshot the pair as well. The portable fixture requires a freshly
painted draft after resizing before sending Enter. The shorter status-line
fixture actually clamps the row, and Minimal copy regressions run with the
terminal-native palette used by Minimal mode.

The broad parallel ACP unit run reported 591 passed, 10 ignored and one
timeout in the 5,000-file offline vector indexing fixture. It reached 1,216
indexed files before its 15-second readiness deadline while other build work
ran on the host. The unchanged case passed when rerun by itself and in the
complete serial run.

Fifteen of the nineteen repeatable whole-Core failures are named in the
[retained December baseline](../2026-12-03-core-tui-open-issues/core-full-diff.json)
or the [release failure comparison](../2026-12-03-release-9.4.0-0.5.0/core-failure-comparison.json).
The other four repeatable failures were `close_preserves_accepted_controls_and_run_slots_and_drains_memory_before_parent_cancel`
with an early cancellation, `fact_log_read_image_bytes_reach_the_next_request_and_restored_history`
with an unexpected success, and the two Bash sandbox timeout tests
`sandbox_execution_is_bounded_when_the_backend_ignores_the_timeout` and
`sandbox_outer_timeout_includes_capture_summary_metadata`. They remain
unresolved by the history, command routing, and transport changes.

## Explicitly not claimed

- The models cover the named states and transitions. The Kani check covers the
  arithmetic decision on the host target. Terminal emulator reflow, ACP process
  scheduling, filesystem semantics and I/O are covered by runtime tests where
  exercised.
- The byte budgets apply at the named queues. Core still reads the full fact log
  to verify its source cut, and clipboard export still materializes its result.
- No desktop GUI, live provider, terminal multiplexer, SSH, or accessibility run
  is represented here. The native Windows PTY scenario is wired into the CLI
  release job and requires a Windows runner.
