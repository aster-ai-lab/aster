# Aster TUI terminal lifecycle and input work

Baseline commit `c678c052fd9ca13c8b00e5214a8fd3a7d951b541`. The installed comparison pair reported CLI `0.5.8 (495e439aaca1)`. The difference between those revisions was the release evidence.

## Observed behavior and changes

- The installed Fullscreen TUI entered the alternate screen and enabled bracketed paste under `TERM=dumb` in a macOS PTY. Interactive startup now refuses this terminal before initializing the TTY and identifies `aster -p` as the noninteractive entry point.
- Terminal input now reserves space in a bounded queue before reading. Each pass has an event budget, native paste continuation has an absolute deadline, and sustained input gives ACP one message between input batches. An interrupted native paste retains the state needed to treat the next fragment's newline as draft content. Terminal I/O failures follow the exit path that snapshots pending drafts.
- The terminal releases its input reader, pending display output, raw mode, and applicable screen modes before the pager or editor runs. An exit signal can interrupt the foreground child and return to terminal cleanup.
- Markdown and Minimal ANSI transcript paths share a private temporary-file owner. The pager gets parsed arguments, and launch or exit failures appear in the TUI. Minimal suppresses an unavailable transcript command hint while Ctrl+O belongs to an interaction.
- Scrollback appends update the last turn without rescanning old entries. Navigation looks up turns by their sorted start positions. The Agents and Personas modal uses terminal display columns and grapheme boundaries to fit names and details.

## Verification

Host macOS 27.2 arm64, Rust `1.97.1 (8bab26f4f 2026-07-14)`, Studio pin `734ad62601cb884db0f9361259ecf0665ae5cd5a`. The PTY fixtures use an isolated local profile and a loopback model server.

- `cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp` passed. The fresh pair reported `aster 0.5.8 (c678c052fd9c)` and ACP `9.4.7`. The build reported existing dependency and macOS linker warnings.
- `cargo fmt --all -- --check` and `git diff --check` passed.
- `uv run --no-project --offline --python 3.12 python -B tests/workspace_dependencies.py` passed 8 tests.
- The first `shipped_tui_e2e terminal_lifecycle` run passed the dumb-terminal case and timed out in the other 3 fixtures. The captured Minimal screen had a live composer and a transcript hint. The readiness helper was waiting for Fullscreen-only text. The tests now wait for the Minimal transcript hint before sending input.
- A separate PTY smoke run using the fresh pair, a loopback fixture, and a VT100 decoder passed the quoted-pager, missing-pager, and SIGTERM editor scenarios. The editor process was gone when Aster finished exiting.
- The corrected PTY run passed 4 tests. The final pair, rebuilt after the paste continuation change, passed all 6 selected end-to-end scenarios in 117.14 seconds. The other 48 scenarios were outside this run.
- The first full Pager run passed 10,492 tests with 3 failures and 4 ignored. All 3 failures reproduced individually and again with the unmodified baseline sources. The failures are `row_clamped_away_by_the_prompt_keeps_the_exported_size`, `short_terminal_keeps_script_usage_prompt_and_shortcuts`, and `resume_after_load_failed_reissues_load`.
- The final full Pager run passed 10,492 tests with 4 failures and 4 ignored. It reproduced the 3 baseline failures and observed a parallel-run failure in `purple_highlighting_on_second_line` that passed when run alone. A focused run of the final Pager test binary passed all 82 selected tests, including the paste-boundary, temporary-file, and scrollback-index regressions.
- The final Minimal run passed 102 with 2 failures. The unmodified baseline run had the same count and the same two failures, `semantic_copy_exact_width_hard_break_code_lines_stay_separate` and `paint_committed_trims_pads_and_semantic_copy_keeps_yaml_intact`. The Render suite passed all 1,223 tests.
- `cargo clippy --locked -p aster-pager -p aster-pager-minimal -p aster-acp --all-targets --no-deps` exited 0. The lint report contained warnings in existing code and dependencies. Comparing diagnostic locations with the changed source found zero warnings on added or changed lines.
- `cargo check --locked --workspace --all-targets` exited 101 in the existing `crates/capture` build. The active developer directory was `/Library/Developer/CommandLineTools`, whose macOS 27.2 SDK could not resolve the `SwiftUIMacros` plugin used by `capture-helper`. No full Xcode installation was found on the host.
- `cargo check --locked -p aster -p aster-acp --all-targets` exited 0 with the existing warnings.

### Final PTY command

```sh
ASTER_TUI_BIN="$PWD/target/debug/aster" ASTER_ACP_BIN="$PWD/target/debug/aster-acp" \
  RUST_MIN_STACK=8388608 cargo test --locked -p aster-acp --test shipped_tui_e2e -- \
  --test-threads=1 terminal_lifecycle shipped_tui_launch_resume_and_visible_commands queue_drains_three_follow_ups_in_order_once
```

### Pager unit commands

```sh
RUST_MIN_STACK=8388608 cargo test --locked -p aster-pager -p aster-pager-minimal -p aster-pager-render --lib
RUST_MIN_STACK=8388608 target/debug/deps/aster_pager-e312f4b505a99fb9 \
  native_paste_tests appended_entries_extend_only_the_last_turn transcript_pager_owns_and_cleans_up_the_private_file \
  session_load_barrier:: mode_switch:: views::agents_modal:: reader_thread:: terminal_restore:: \
  writer_failure_event_returns_original_error --test-threads=1
RUST_MIN_STACK=8388608 target/debug/deps/aster_pager_minimal-6487bdd62a1dcefe --test-threads=4
RUST_MIN_STACK=8388608 target/debug/deps/aster_pager_render-80b1881efdaa050a --test-threads=4
```

## Remaining review findings

- Crossterm accumulates an entire bracketed paste before emitting an event. The input event count has a fixed budget. The parser still needs a byte budget with explicit recovery at the closing delimiter. The event count also leaves memory used by ACP messages outside that budget.
- The shared drawing path discards some `io::Result` errors at resize and frame flush. The writer thread already reports delivery errors. Direct frame construction and terminal resize need an explicit error contract and fault-injection coverage.
- The permission view classifies some edits using the English text of an `AllowAlways` option. Renaming or translating that label can change the title and description shown when asking for consent. The selection itself already carries a typed option ID. The presentation can use the typed tool kind or option ID as well.
- Transcript assembly still keeps the whole document in a `String`. The Minimal renderer time-slices the per-entry work. Whole-transcript memory and the synchronous final file write still scale with the session.
- The input editor and the Agents and Personas modal use grapheme-aware width helpers. Session titles and picker previews still truncate by Unicode scalar count in some paths.
- The Unix PTY suite exercises different terminal semantics from Windows ConPTY. The release CI still needs a native Windows interaction lane for resize, paste, focus, and clean exit. Real terminal and screen-reader behavior require separate coverage from the VT100 parser.

## Explicitly not claimed

- Native Linux, Windows ConPTY, tmux, SSH, or screen-reader runtime coverage.
- Measured speedup, allocation savings, or a byte limit for a single terminal parser paste.
- Release packaging or published binaries.
