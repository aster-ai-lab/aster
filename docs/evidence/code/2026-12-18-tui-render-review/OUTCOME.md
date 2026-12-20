# Terminal rendering and history review, 2026-12-18

Host was macOS aarch64 with Rust 1.97.1. Baseline was 4dae9a36a plus local changes, including concurrent Core and ACP work. The offline deliverable is a local build artifact at `target/aster-tui-review-20261218.html`. Its SHA-256 is `1dcc5e30ac21955076572e125d18f6d5c0bf7c2a1f1e2fecab0f461f4ba3e005`. Save a copy before clearing target.

## Observations and changes

- Two focused cases failed before the fix. The first history wheel notch over a short pane left offset 50 instead of 47. The running layout missed a separator. The transcript now receives wheel input over non-scrolling panes, while multiline inputs and overflowing lists retain local scrolling. A no-op upward gesture at the top avoids disabling follow.
- At 157 × 73, the released 0.5.18 put the second prompt on row 3. With page flipping opt-in, prompts occupy rows 4 and 19. Explicit page flip settings still apply. Normal-height screens separate the header from the transcript and the turn status from the input. A 20-row or shorter viewport retains compact spacing. The full-screen shortcut row reaches the terminal grid bottom.
- A standalone 25-column StatusBar overwrote part of the left label with Review. The fix budgets by display columns, clips the left with an ellipsis and hides a center label that cannot fit. Two tests cover narrow labels and wide characters. The main session uses AgentStatusBar separately.
- The original slash gate test and its instrumented copy both reported a visible /reconcile missing from the effective list. The implementation already dispatched ReconcileSession. Added the command to the tested list and retained the visibility assertion.

## Verification

Commands ran from the root with Studio initialized, CARGO_INCREMENTAL=0 and RUST_MIN_STACK=8388608. Default Cargo features applied except where specified. Counts overlap.

```sh
cargo test --locked -p aster-pager -p aster-pager-render -p aster-shared --lib -- composer_layout_tests views::agent:: mouse scrollbar appearance:: shortcut key_owner card_ turn_status agent::tests hover scrollback:: views::tasks_pane:: views::queue_pane:: views::prompt_widget:: scroll_granularity_tests page_flip dock_input_tests ui_config --test-threads=4
cargo test --locked -p aster-pager --lib -- apply_aster_slash_gate_hides_unsupported_builtins aster_tui_function_coverage_is_at_least_95_percent unresolved_effect_recovery --test-threads=1
cargo test --locked -p aster-pager --lib -- 'views::' 'scrollback::' 'app::agent_view::' 'app::status_line' 'minimal_api::' 'app::dispatch::queue' 'app::app_view::' --test-threads=3
cargo fmt --all -- --check
cargo clippy --locked -p aster-shared -p aster-pager-render -p aster-pager -p aster-acp --all-targets --no-deps
cargo clippy --locked -p aster-pager --all-targets --no-deps
cargo check --locked --workspace --all-targets
cargo check --locked -p aster-core --features ci-all,deep-live
cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp
target/debug/aster --build-id
target/debug/aster-acp --build-id
ASTER_TUI_BIN="$PWD/target/debug/aster" ASTER_ACP_BIN="$PWD/target/debug/aster-acp" cargo test --locked -p aster-acp --test tui_mouse_scroll_recovery_e2e -- --test-threads=1
git diff --check -- crates/terminal crates/code/acp/tests/tui_mouse_scroll_recovery_e2e.rs
```

- Focused results were 2,069 pager, 165 render and 8 shared tests passed. 12 gate and recovery tests passed. The expanded uninstrumented pager run passed 5,326 with 5,205 filtered. Formatting, Clippy and both check configurations passed with existing warnings including workspace dead code and future incompatibility notices for block and proc-macro-error2.
- The extended PTY test failed on the 0.5.18 release at the prior answer assertion. One test passed on the local pair, including scrolling, resize, SIGCONT, command and model clicks. During subsequent capture a separately rebuilt companion caused an identity mismatch. Rebuilding both together restored matching IDs. The final pair passed the same test using a standalone build of the test source. Its ID was `aster-cli-pair-v1:1b658e1f6391419488eda4c296738a8d5e02e540:aarch64-apple-darwin`.
- TLC completed both configured searches with zero queued states and no errors. TuiMouseTargets generated 129,600 states with 64,800 distinct. TuiInlineBounds generated 279,936 with 139,968 distinct.

```sh
d=$(mktemp -d)
for name in TuiMouseTargets TuiInlineBounds; do
  target/aster-formal-tools/temurin/Contents/Home/bin/java -XX:+UseParallelGC -Xmx1g -cp target/aster-formal-tools/tla2tools-1.7.4.jar tlc2.TLC -workers 1 -metadir "$d/$name" -config "specs/tla/$name.cfg" "specs/tla/$name.tla"
done
```

## Capture and audit

Temporary test instrumentation sampled 280 drawing functions in 84 files in a separate copy of the pager sources. This was a test harness only. The initial instrumented run passed 5,324 with one slash gate failure described above. Additional probes rendered jump, timeline, import and individual status and approval labels. A separate PTY harness based on the ACP test used local loopback fixtures and isolated homes. For each version and grid, it captured welcome, three turns, 12 wheel-up events, another 170 upward, 165 downward, running, queued and queue focus. Local captures reached REPLY1-001 and REPLY3-110 at 48 × 14, 80 × 24, 120 × 40 and 157 × 73.

The HTML contains 95 terminal captures including 15 extra command states, 120 full compositions, 8,860 component and intermediate frames and 11,549 mismatched question area stress frames. The views index covers 65 modules with 55 directly sampled and 10 linked to related surfaces. Captures omit empty buffers and buffers over 245 × 100. Function, dimensions, text and cell styles determine deduplication. Chromium rasterized rows into embedded PNG sheets at 9 × 18 per cell. All 20,624 frames were reconstructed and checked for dimensions and nonuniform pixels in text regions. Representative contact sheets and narrow crops were inspected visually. The browser test exercised comparisons, persisted notes, PNG download, 65 index entries, jump to stress frame 11,549, search and a 390px viewport.

## Explicitly not claimed

No exhaustive proof of every input, every click, animation stability, server-side history pagination, terminal window padding, font fidelity, native Linux or Windows behavior, or production model operation. Intermediate draw calls can be incomplete. Pixel checks do not establish readability or individual visual sign-off. No release or issue closure for this review.

Separate raw ACP session/prompt probes found that /clear could report success while the next model request still contained the previous exchange. /model could report a switch while the following request used the original endpoint. Direct session/set_model changed the model. Follow up on discarded action values in agent_api/command_runtime.rs and verify the next outbound request. These findings remain outside the layout edits.

## Second review of Markdown and full terminal interactions

The standalone second report is `target/aster-tui-markdown-review-20261218.html`, SHA-256 `8bec60f6fae691c9ea73244e25a0607667bc0c1623a9542d76a01443b6b957dc`. Its 390 PNGs cover 40 Markdown prompts, 22 command or input scenes and 9 tool interaction states at 48 × 22, 80 × 26, 120 × 40 and 157 × 73. The 284 main images are accompanied by 80 scroll positions, 12 intermediate SSE states, two same-session resize frames and 12 earlier comparison frames. Version one remains a separate archive. The new report does not count stress-test buffers as terminal screenshots.

The capture used temporary Rust PTY probes derived from the mouse recovery test. They ran the checkout's CLI and companion with isolated homes and a local model endpoint. The report embeds the Markdown inputs. Build IDs began with 1b658e1f for the local baseline, 41816551 after the table changes and 51b53a63 after the permission view changes. The 48-column streaming table probe was repeated with explicit synchronization on the final pair because a timer captured the second chunk too early. A concurrently replaced debug companion was excluded by checking paired IDs and retaining the verified pair for subsequent probes. Timed-out startup probes and incomplete captures were excluded. Commands and test results below refer to the same root, toolchain and host as above.

- A 48-column screen previously clipped the last four columns of an eight-column response. With insufficient room for the grid and a grapheme per cell, the renderer now displays fields in source order. This mode supports linear selection. Only a grid carries rectangular cell-copy metadata. At 80 columns the long identifier case no longer splits the two-character test heading. Both cases failed before the fixes. Tests check source order, display width, links, copy metadata and narrow-to-wide streaming reflow.
- A real ask_user prompt displayed the same question twice. The permission view now measures and wraps the question body once, without treating it as JSON arguments. A 24-column buffer and an 80-column buffer retain the prompt and context. Captures cover a long question, Tab moving selection to HTML, file write and edit approval, refusal, file reading and a Ctrl+T task list.
- Chromium decoded every PNG, checked dimensions and pixel variation, and exercised resize comparisons, intermediate streaming states, saved notes, the 71-item thumbnail page and a 390px mobile viewport. 159 targeted frame checks passed, including the command surfaces, tool responses and table markers. Wide and narrow contact sheets and selected full-size frames were inspected. A content marker only demonstrates the asserted content, not every visual detail.

```sh
cargo test --locked -p aster-markdown --lib
cargo test --locked -p aster-pager --lib -- markdown table_geometry table_ --test-threads=3
cargo test --locked -p aster-pager --lib -- permission_view:: question_display table_geometry markdown_content --test-threads=3
(cd crates/terminal/crates/codegen/aster-pager && env -u NO_COLOR ../../../../../target/debug/deps/aster_pager-7428ea249a8f823e markdown table_geometry table_ permission_view:: question_display permission_question_tests --test-threads=3)
cargo clippy --locked -p aster-markdown --all-targets --no-deps
cargo clippy --locked -p aster-pager --all-targets --no-deps
cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp
cargo fmt --all -- --check
cargo check --locked --workspace --all-targets
git diff --check -- crates/terminal
```

Markdown passed 502 tests. The pager runs under ambient NO_COLOR=1 passed 132 and 104 respectively with the same one failure in each run. The existing code_blocks_add_inner_padding_without_polluting_copy_or_prewrap_indices test expects three background rows and observed zero. An isolated execution reproduced the failure with NO_COLOR=1 and passed with the variable absent. The combined colored run passed 202 tests. Neither the assertion nor the original test was changed. Both Clippy checks completed with warnings, including the existing sort suggestion in the table allocation code. The full workspace check passed. The extended standalone mouse recovery PTY test passed against the final pair, with matching ID `aster-cli-pair-v1:51b53a6366fb8fc05b208f896fba61162f8fa7ae:aarch64-apple-darwin`.

### Explicitly not claimed

No exhaustive coverage of arbitrary Markdown, cross-platform terminal emulators, exact window pixels, animation timing or all button actions. Examples retained for further review include literal escape characters, link formatting markers, quoted code rails, HTML, footnotes, emoji sequences, invalid diagram actions and duplicated Thinking indicators. The earlier TLC models do not verify Markdown or ACP question rendering. No new release was made.

## Round 3 — Inline Markdown, quoted source and pending input

On macOS arm64 with Rust 1.97.1 and the macOS 26.5 SDK, the first three Markdown regressions reproduced visible escape characters, nested link delimiters, the image exclamation mark and orphan rails. A fourth test isolated the lost second rail in a syntax-highlighted, streamed quote. The pager regression initially observed `◆ Thinking…` while the blocking question was visible. The fixes preserve raw input for the asserted cases, hide fence-only prefixes, keep multiline highlighting across quote boundaries and replace stale streaming labels with Waiting for input while a card is blocking.

```sh
unset NO_COLOR
export CARGO_INCREMENTAL=0 RUST_MIN_STACK=8388608
export SDKROOT="$(xcrun --sdk macosx26.5 --show-sdk-path)"
cargo test --locked -p aster-markdown --lib pretty_layout_tests
cargo test --locked -p aster-markdown --lib
cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp
cargo fmt --all -- --check
cargo test --locked -p aster-pager --lib -- turn_status:: permission_view:: question_display table_geometry markdown_content --test-threads=3
cargo clippy --locked -p aster-markdown -p aster-pager --all-targets --no-deps
cargo check --locked --workspace --all-targets
git diff --check -- crates/terminal
```

The 4 new Markdown tests and all 506 Markdown library tests passed. The standalone local build of `tui_mouse_scroll_recovery_e2e.rs` passed one test using `ASTER_TUI_BIN="$d/pair5/aster" ASTER_ACP_BIN="$d/pair5/aster-acp" "$d/check-pty" --test-threads=1`. It reached the first history line after a second response and returned to the newest response, including mouse capture recovery and selected click actions. The temporary directory variable `d` refers to the local capture workspace. The paired executable IDs matched within each run. Baseline ID digest was `51b53a6366fb8fc05b208f896fba61162f8fa7ae` and final digest was `99e2c3284b9543dd22e49fd3fdd53a67660219c9`. Other workspace changes were present during the builds.

All 152 selected pager tests passed with color enabled. Formatting, diff whitespace, Clippy and the workspace check passed. Clippy still suggests sorting by key in the existing table width allocation. No diagnostics identified the new test files or turn status change.

The local report at `target/aster-tui-review-03.html` covers 18 states at 48×22, 80×26, 120×40 and 157×73. Local derivatives of the PTY harness replayed the same mock responses against both pairs. Each version ran 12 Markdown and 3 tool scenarios per size. The 120 successful runs yielded 96 pairs including mid-stream, option change, denial and wheel-up frames. Chromium decoded all 192 PNGs, checked their dimensions and exercised navigation, zoom and history toggling. All embedded PNGs matched the capture exports byte for byte. Contact sheets were reviewed with targeted full-size and cell-text checks.

### Explicitly not claimed

The report uses rasterized terminal cells, not live window pixels. These tests do not establish exhaustive coverage of Markdown, all controls, animation, native Windows or Linux behavior, or formal verification. Reference-style link definitions remain visible. Some bottom shortcuts are hidden at 48 columns. The historical thinking row is retained. There was no release in this round.

## Round 4 — Component inventory, Markdown boundaries and interaction sequences

The source inventory uses the direct modules in `aster-pager/src/views/mod.rs`. Of 65 modules, 55 have first-round standalone test frames. The remaining ten are listed with their roles or evidence gaps. The gallery also includes 73 Markdown inputs, 24 interaction groups, 10 unavailable or unknown command routes, 33 earlier UI groups and 4 earlier combined groups. A command error is not evidence that the associated panel opened.

The 48-column PTY showed a Chinese glyph covering the first bracket of Send now. The first regression run of `cargo test --locked -p aster-pager --lib wide_queue_text` failed at width 32 with send enabled. Ratatui skips the second column of wide glyphs when diffing buffers. The queue now replaces a straddling glyph with an ellipsis at the action boundary. The regression checks the actual terminal diff for 32–55 columns with send enabled and disabled.

After two Tab presses and typing a free answer, both the first and third radio markers were filled. The permission-channel input already paints a filled marker. The option renderer now suppresses the previous cursor while the input is active. The first combined run passed 161 tests and failed one new assertion because the buffer text helper includes a blank continuation cell after each Chinese glyph. The captured text already had one filled marker. The test now ignores those spaces for the label comparison and retains the marker count check.

On macOS arm64 with pinned Rust 1.97.1 and initialized Studio, commands from the workspace root were

```sh
unset NO_COLOR
export CARGO_INCREMENTAL=0 RUST_MIN_STACK=8388608
export SDKROOT="$(xcrun --sdk macosx26.5 --show-sdk-path)"
cargo fmt --all -- --check
cargo test --locked -p aster-pager --lib -- queue_pane:: permission_view:: question_view:: --test-threads=3
cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp
cargo clippy --locked -p aster-pager --all-targets --no-deps
cargo check --locked --workspace --all-targets
git diff --check -- crates/terminal
```

The baseline pair digest was `99e2c3284b9543dd22e49fd3fdd53a67660219c9`. The fresh local pair returned matching IDs `aster-cli-pair-v1:0d4b6fe178c5f48e5511b7ebcc9c6174c51e0af3:aarch64-apple-darwin`. Other changes were present in the shared workspace. The standalone PTY scroll and click recovery test passed once against the fresh pair with `ASTER_TUI_BIN="$v/pair/aster" ASTER_ACP_BIN="$v/pair/aster-acp" "$d/check-pty" --test-threads=1`, where d and v are temporary harness directories.

Local harnesses derived from the PTY test replayed 30 additional Markdown inputs at 36×16, 64×24, 100×32 and 157×73. Five inputs used two streamed chunks. Two narrow sizes also captured wheel-up frames. UI sequences used 48×22 and 100×32, including resizing to 42×18. The baseline produced 450 frames across 188 runs. One baseline Send now lookup failed at 48 columns and sent no click. Sixteen targeted reruns produced 92 more frames. After the fix the harness located and clicked Send now, edit, cancel and stop at both widths. The first queued message entered the conversation on send, edit filled the composer, cancel removed the first row, and stop allowed the next queued turn to begin. The question and long-form sequences showed one selected marker during typing and deletion at both widths. Write and edit approval runs left their temporary target files unchanged.

The offline artifact `target/aster-tui-review-04.html` has 21,640 records, including 20,624 first-round records and 474 second- and third-round snapshots. The browser replayed every record and checked dimensions, row references, issue navigation, source table, paging, zoom and mobile overflow. The 1,016 second- through fourth-round records were compared to the original terminal cell arrays. The 542 new frames were reviewed as contact sheets with targeted text and full-size checks. The Downloads copy and localhost responses were byte-compared to the artifact.

The final targeted test run passed 162 tests. Formatting, diff whitespace, Clippy and the workspace check passed. Clippy emitted existing warnings and did not identify the changed queue or permission paths.

### Explicitly not claimed

These are reconstructed terminal cells and test buffers. Contact sheets and programmatic checks do not amount to full-size visual review of every historical record. Test inputs do not cover arbitrary Markdown, native Linux or Windows terminals, every button or every authenticated backend. Remaining observations include visible Setext markers and reference links, quote rails detached from tables, footnotes shown as source and incomplete emoji sequences in PTY capture. These checks do not establish formal verification. No new release was made.

## Round 5 — Inventory, terminal actions and layout regressions

On macOS arm64 with Rust 1.97.1 and the initialized Studio submodule, the two CLI builds used the same local checkout without a new branch or worktree. Each build produced matching CLI and ACP build IDs. The PTY driver used a temporary workspace and a local provider fixture. The two builds identify the initial Markdown capture and quoted-table recheck respectively. The build IDs identify their base commits only, since the checkout included local changes.

The pre-fix cases exposed visible Setext rulers and ATX closing hashes, visible reference syntax, and an isolated quote rail above a table. The regression for the last case initially rendered a separate rail row and removed the indentation from every table row. The updated parser reserves the quote width and shifts table link hit ranges. Two table tests check nested quotes, narrow records, links and raw rendering. A separate regression covers definitions delivered after link labels. The raw text stays available.

Commands from the root included

```sh
unset NO_COLOR
export CARGO_INCREMENTAL=0 RUST_MIN_STACK=8388608
export SDKROOT="$(xcrun --sdk macosx26.5 --show-sdk-path)"
cargo test --locked -p aster-markdown-core -p aster-markdown --lib
cargo test --locked -p aster-pager --lib -- 'views::' --test-threads=3
target/debug/deps/aster_pager-7428ea249a8f823e --test-threads=3 click mouse
cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp
cargo fmt --all -- --check
cargo test --locked -p aster-pager --lib -- --test-threads=4
cargo test --locked -p aster-pager --lib -- --test-threads=2
cargo clippy --locked -p aster-markdown-core -p aster-markdown -p aster-pager --all-targets --no-deps
cargo clippy --locked -p aster-shell --all-targets --no-deps
cargo check --locked --workspace --all-targets
git diff --check -- crates/terminal
```

The Markdown libraries passed 510 and 42 tests. All 65 direct view modules had passing tests among 2,901 view tests. Another filter passed 316 click or mouse tests. The sets overlap. The first full Pager run passed 10,531 with two failures and four ignored. The heartbeat restart test passed on isolated retry. The slash contract still failed for reconcile, which was an existing pager command missing from the shell reservation list. Added the reserved key.

The isolated driver for crates/code/acp/tests/tui_mouse_scroll_recovery_e2e.rs passed once for each pair. The separate gallery driver completed 380 sessions. It captured 316 completed responses for 79 Markdown inputs at four widths, 158 scrolled views, 52 intermediate responses, 90 mouse before/after records, six quoted table rechecks and 15 combination records. Of the 45 mouse scenarios, 44 visible targets yielded the expected local transition. At 48 columns the shortcuts hint was absent. The keyboard fallback opened the panel in the combination check. Refusing a tool selected the refusal option only. Selecting a model filled in the command only.

The fifth HTML report in Downloads contains 22,277 records. A separate reader decoded its gzip payload, compared all 637 new records against every source cell and checked the width, phase and input lists. Offline Chromium drew all records with no dimension errors, exercised module, test, source and Markdown navigation, and reported no page errors or network fetches. The local HTTP response matched the offline file byte for byte. The first-round 280 instrumented positions map to 218 archived function entries with standalone frames. The report lists the 62 unmatched entries separately. A syn scan listed 143 visible top-level enums with 577 variants and 36 direct HitArea fields across the views directory and app/agent_view/mod.rs.

For each of eight specs/tla/Tui*.tla models, TLC reported no error and an empty queue. The report includes distinct-state counts. The command used each file stem as name and a separate temporary metadata directory.

```sh
target/aster-formal-tools/temurin/Contents/Home/bin/java -XX:+UseParallelGC -Xmx1g \
  -cp target/aster-formal-tools/tla2tools-1.7.4.jar tlc2.TLC -workers 1 \
  -metadir "$meta/$name" -config "specs/tla/$name.cfg" "specs/tla/$name.tla"
```

### Explicitly not claimed

The 22 parser statistics fields all have positive examples. This does not cover all syntax, fonts or state combinations. The source inventory includes data and behavior types, not just visual states. Model checking covers only the modeled properties. Missing captures do not prove unexecuted code. No claim of exhaustive mouse interaction, connected services, native Linux or Windows rendering, or individual full-size visual inspection of all archived frames.

## Rounds 6 and 7 — component buffers and mouse dispatch

On macOS arm64 with Rust 1.97.1 and default package features, the 48 × 16
persona dialog could draw beyond the right border and overwrite footer keys.
The body now bounds both axes and reserves space ahead of the footer. Long
paths can still be clipped. The directory trust prompt now wraps its question
and warning using terminal cells. Regression cases include Chinese text,
very short bodies and trust prompts at 32, 48 and 80 columns.

Checks ran from the root with Studio initialized, NO_COLOR unset,
CARGO_INCREMENTAL=0 and RUST_MIN_STACK=8388608.

```sh
cargo fmt --all -- --check
cargo test --locked -p aster-pager --lib -- --test-threads=3
target/debug/deps/aster_pager-7428ea249a8f823e app::leader_cluster --ignored --test-threads=1
cargo clippy --locked -p aster-pager --all-targets --no-deps
cargo check --locked --workspace --all-targets
git diff --check -- crates/terminal
```

All passed. The final pager run passed 10,536 with four ignored. The four
ignored cluster scenarios passed in isolation. The earlier two-thread run
passed 10,533 with the same four ignored after the slash command fix. Earlier
Clippy runs also passed for aster-shell and for aster-markdown-core,
aster-markdown and aster-pager together with the same flags. Warnings remain
including the existing Markdown sort suggestion and welcome menu warnings.
The workspace check reported future incompatibility in block and proc-macro-error2.

The local temporary capture harness instrumented a copy of pager and ran
`REVIEW_FRAMES="$z/endframes" "$z/aster_pager-audit" --test-threads=1 review_supplement views::agents_modal::layout_tests views::welcome::trust_layout_tests`.
All 23 gallery cases and three regression cases passed. The local six.py
export and sixqa.py comparison retained the previous 22,277 records and
verified 228 current and 12 earlier comparison buffers across 62 additional
sites. The fixed source index has 218 prior and 62 additional locations.
Chromium opened all 280 source links without a missing target and redrew
22,517 records. Eight thumbnail sheets of 30 new buffers each were inspected.
The standalone 06 HTML SHA256 is
`fffd415e72cda4cce794ab2558ed4f04e324e39d79870be852d51c7d550b10ec`.

Round 7 adds source excerpts for all 36 directly declared HitArea fields.
34 have mouse dispatch paths. hit_credits has hover handling without a
click handler. hit_subagent_close has no dispatch in the reviewed tree.
hit_subagent_frame_close handles exiting the full-screen subagent view.

### Explicitly not claimed

A source capture can be a wrapper, partial paint, test helper or feature-gated path.
The component gallery includes fixture data. Neither mouse reachability nor all
combinations of state and width follow from having an image for each location.

## Round 8 — spacing, modal footer and command target

At 48 × 22 the active modal bypassed drawing the shortcuts while still reserving
their row. Modal layout now releases that row and restores it on close. Model
configuration now reserves a gutter at the provider split, shortens guidance
and uses a compact model count heading when needed. The screenshots show
48 × 22, 80 × 26 and 120 × 40 for six open and close sequences. All 18
close clicks removed the modal and restored the shortcuts. The configuration
border can occupy the final row when height is limited.

Two of four original PTY runs on the intermediate build opened Keyboard
Shortcuts while expecting Commands. A separate 88 × 34 capture with a delayed
local response reproduced the command label moving from column 45 to 27.
The click at the old coordinate selected Keyboard Shortcuts. Keeping Commands
ahead of the transient cancel hint for the empty prompt with no queue at
80 columns and above kept the label at column 27 on both frames. The same
click opened Commands. At 48 columns the running bar retains cancel priority.

Final macOS arm64 checks used Rust 1.97.1 and the environment above.

```sh
cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp
cargo test --locked -p aster-pager --lib -- --test-threads=2
target/debug/deps/aster_pager-7428ea249a8f823e app::leader_cluster --ignored --test-threads=1
cargo fmt --all -- --check
cargo clippy --locked -p aster-pager --all-targets --no-deps
cargo check --locked --workspace --all-targets
git diff --check -- crates/terminal
```

All passed with 10,539 regular tests and four ignored tests passing separately.
Warnings remain in existing code including model_config/state.rs outside
the edited status and the workspace future compatibility warnings above.
The paired binaries returned the same build ID
`aster-cli-pair-v1:d899e170c59cc4236defade6e23d788493a3a337:aarch64-apple-darwin`.
The isolated PTY driver passed four consecutive runs. A fresh driver built
directly from crates/code/acp/tests/tui_mouse_scroll_recovery_e2e.rs using
`rustc --edition 2024 --test` and the workspace dependency artifacts also
passed once, including the second-turn history check. Both used ASTER_TUI_BIN
and ASTER_ACP_BIN pointing to the pair and ran with --test-threads=1.

The local publish8.py export and Chromium qa8.js validation checked 22,559
records, including 42 new PTY captures. The comparison control navigated 295
nonempty groups and 307 width selections. The original ten modules without
standalone frames retain their notes. Visual review included eight sheets of
116 archived examples in total, the 18 width comparisons and the two
three-stage command sequences. The HTTP response matched the standalone HTML
byte for byte. SHA256 for aster-tui-review-08.html is
`9f5dc7f50368b03bc64614dcb31a63a6ff2499a97873638f4bb42c50700cad7e`.

### Explicitly not claimed

These are terminal cell reconstructions. Empty rows may contain background
padding or remaining viewport space. Historical samples are not a full rerun
on the last binary. This does not establish every dynamic button, every
combination, native terminal font metrics, live services or native Windows
and Linux behavior. The earlier TLC runs do not prove the latest layout.

## Round 9 — Parent views, resize and scheduled tasks

On macOS arm64, Rust 1.97.1, default features, the 36-column MCP
picker disappeared and retained old click rectangles. The picker now
uses compact margins and shows a size notice below its minimum. A wide
schedule pushed next/due off the right edge at 36 and 48 columns.
Preserve the styled time suffix and the space before the kill button.

- `cargo fmt --all -- --check` and `git diff --check -- crates/terminal` passed.
- `cargo test --locked -p aster-pager --lib -- --test-threads=2` passed
  10,541 with four ignored. The same test executable with
  `app::leader_cluster --ignored --test-threads=1` passed all four.
  An earlier run had 10,539 passes and one supervised sidecar transport
  failure (response channel closed). It passed alone and on the final run.
- `cargo clippy --locked -p aster-pager --all-targets --no-deps` and
  `cargo check --locked --workspace --all-targets` finished with warnings.
- `cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp`
  produced matching build IDs. The isolated driver compiled from
  crates/code/acp/tests/tui_mouse_scroll_recovery_e2e.rs, checked against
  the source with cmp, passed 1/1 with ASTER_TUI_BIN and ASTER_ACP_BIN
  pointing to that pair and `--test-threads=1`.
- Ran TLC 1.7.4 with `-workers 1 -config specs/tla/<name>.cfg specs/tla/<name>.tla`.
  All eight Tui models finished with empty queues. Distinct states were
  2,292 HistoryReflow, 139,968 InlineBounds, 64,800 MouseTargets, 7 ResumeRetry,
  77 SearchMailbox, 12 SidecarBackpressure, 32 StickyGeometry and 164 ToolResultReplay.
- Local parents_checked.py added capture hooks to a disposable source copy.
  The pinned rustc test driver with filters `gallery_parent mcp_picker_survives
  narrow_scheduled_rows --test-threads=1` passed 12/12. Inspected ten
  multi-width sheets, four task comparisons and the five-step resize.
  Local finalreport9.py, audit9.py and Chromium qa9final.js checked 22,559
  archived records, 88 parent states, five resizes and eight earlier task
  samples. All 22,660 redrew, with 347 selections across 305 groups.
  The HTTP and offline aster-tui-review-09.html copies matched SHA256
  `74fc78b7802cda7d4238bb71c96b99b4f0f2e63272992517110ed87c63bccca1`.

### Explicitly not claimed

Ten of the 65 view modules are observed through consumers. These are
terminal cell captures. They do not prove every interaction, state
combination, external service, native font or other platform. TLC only
checks the specified models. These results precede the model editor changes.

## Round 10 — Model configuration

The 36×16 editor lost the active model ID below the last visible row.
All 11 original provider and detail shortcut declarations were hint-only.
Opening an edit retained actions whose keys would insert text. The width
sweep also showed incomplete provider counts and a wrapped footer directly
touching the selection. Use one pane when fewer than 38 content columns
are available, scroll to the selection, abbreviate counts, leave one row
above wrapped controls when space allows and route the active shortcuts
through the same modal key dispatcher. The status line during editing
distinguishes applying a value from saving the file.

On macOS arm64 with Rust 1.97.1 and default features:

- Initial compilation after the count change reported E0283. Passing a
  string slice removed the ambiguity. An intermediate regression run
  found the obsolete add hint in the untruncated 120-column status.
  The final test retains that assertion.
- `cargo test --locked -p aster-pager --lib -- --test-threads=2` passed
  10,543 tests with 4 ignored. The same executable with
  `app::leader_cluster --ignored --test-threads=1` passed 4/4.
  The two new cases exercise six display sizes and nine left-button
  clicks on the last cell of actual rendered labels, including a save
  and reload from a temporary ACL file.
- Local ten.py captured disposable copies of the editor before and after
  the change. The final pinned test driver with filters
  `gallery_parent_config model_footer_clicks model_editor_keeps --test-threads=1`
  passed 3/3. The app source for the final editor matched the checkout.
  Inspected 18 before/after pairs covering providers, details and editing
  at 36×16, 40×20, 48×22, 60×20, 80×26 and 120×40.
- Local report10.py and shortcut10.py checked the 36 new records against
  raw buffers and added the 171 Shortcut declarations in 18 source files.
  Chromium qa.js verified the 18 sections and 365 selections across 308
  groups, redrew 22,696 records and reported zero empty groups and zero
  geometry errors. Offline, Downloads and HTTP copies matched.
  SHA256 of aster-tui-review-10.html is
  `8f4dbdd7ce75de6c474a88020322c96974318567dde10c8fb8c13bf8ae09fdaa`.
- `cargo fmt --all -- --check`, `git diff --check -- crates/terminal`,
  `cargo clippy --locked -p aster-pager --all-targets --no-deps` and
  `cargo check --locked --workspace --all-targets` passed. Existing
  warnings include collapsible cursor-edit conditions in state.rs and
  warnings in document.rs outside the changes.
- `cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp`
  produced matching build IDs. The round 9 driver was checked against
  the current source and passed 1/1 on the rebuilt pair, including
  scrolling, clicking, resizing, clearing and SIGCONT recovery.
  Repeated the round 9 TLC command on all eight Tui specs with the same
  distinct state counts, zero pending states and no reported errors.

### Explicitly not claimed

The 23 clickable declarations and 148 hint-only declarations are source
locations, not counts of unique controls or successful clicks. A hint
can describe a gesture, navigation, or an action with a separate handler.
The nine-step test injects mouse events into the modal dispatcher. It does
not verify every provider action in a live terminal. A 36-column status
can still be ellipsized. The existing gallery, generated cell screenshots
and bounded models do not certify every possible state, native terminal
font, live integration or non-macOS platform.

## Round 11 — Wrapped footers, hover and selection

At 36×16 settings showed one choice and persona details showed only two
fields. Long CJK values could overwrite the border. Hovering a keyboard
hint looked like hovering a button. An empty search retained a previous
selection, and the search footer advertised actions that would type into
the filter. Adjust outer margins for wrapped controls, retain the active
field, bound the contents and remove unavailable actions. Use explicit
footer IDs to enter the existing key handlers. Copy actions keep their
own IDs. Hints retain their layout without a hover highlight.

On macOS arm64 with Rust 1.97.1 and default features:

- The first full run had 10,546 passes, two failures and four ignored.
  The heartbeat child test reported a closed response channel. The same
  executable passed that test alone. The new border test mistook the
  upper right corner for a vertical edge. It now uses the popup rectangle,
  checks both right corners and checks both vertical edges separately.
  The intermediate single-thread run passed 10,548 plus four isolated
  tests before the filtered-persona regression was added.
- The local capture11b.py driver ran four before cases and ten after
  cases (four fixtures and six regressions). The pinned test binary used
  `gallery_parent hidden_persona_cannot persona_footer_edits usage_footer_routes
  settings_footer_clears agents_footer_switches hints_do_not_highlight
  --test-threads=1 --nocapture`. All passed. The regression paths include
  filter editing, switching tabs, creating and cancelling a form, search
  mode, opening a filtered-out persona, saving and cancelling a temporary
  persona edit, wrapping CJK fields, copy dispatch and hover.
- Inspected 21 sheets at 36×16, 40×20, 48×22, 60×20, 80×26 and 120×40.
  This gives 126 comparisons and 252 terminal cell screenshots. Seven
  unchanged sheets were byte-compared to the previously inspected images.
  The report checks hover buffers against their resting state. Hover
  samples reuse the corresponding click map and do not add clicks.
- The before fixture clicked 4,692 label columns, with 204 returning an
  action ID. After filtering unavailable actions the driver clicked
  3,438 columns across 282 actionable and 60 hint labels. Of these,
  2,892 returned the corresponding ID, including 564 in settings, 1,500
  in agents, 396 in persona detail and 432 in usage. The remaining 546
  did not dispatch an action. Counts include repeated widths and states.
- Local review11.py and shortcut11.py checked new raw buffers, retained
  the existing gallery and indexed 174 production Shortcut declarations
  in 18 files. Chromium qa.js verified 13 categories, 491 selections
  across 329 groups and all 22,948 canvas dimensions. No group was empty.
  The offline, Downloads and HTTP copies of aster-tui-review-11.html
  matched SHA256
  `35765380be8032d0cee1129ec72d9b2fd813fb4262616e608d516209cdc33053`.
- Final `cargo test --locked -p aster-pager --lib -- --test-threads=1`
  passed 10,549, including all six new regressions. The same binary
  with `app::leader_cluster --ignored --test-threads=1` passed 4/4.
  `cargo fmt --all -- --check`, `git diff --check -- crates/terminal`,
  `cargo clippy --locked -p aster-pager --all-targets --no-deps` and
  `cargo check --locked --workspace --all-targets` passed. Clippy still
  reported 43 library warnings and 53 library test warnings including
  duplicates. No diagnostics pointed at the new footer handlers or tests.
- `cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp`
  yielded matching build IDs. The isolated driver described in round 9
  matched the current test source and passed 1/1 against this rebuilt pair.
  The round 9 TLC command completed all eight Tui models with no errors
  and empty queues. No model describes the new footer labels.

### Explicitly not claimed

The earlier 22,696 gallery records were retained. Only this round's
four panel families were freshly captured here. The static inventory
has 75 clickable and 99 hint-only declarations. The latter include
multi-key descriptions and actions still awaiting mouse support.
Column coverage measures dispatch of an ID, not all downstream effects.
Clipboard outcomes, external editor launch, actual account changes,
deletion, every possible data combination and all terminal platforms
were not end-to-end verified. The report reconstructs terminal cells
and cannot guarantee native font rendering or zero clipping at all sizes.

## Round 12 — Picker and document spacing

On macOS arm64 with Rust 1.97.1, the initial 36×16 agent modal
captures showed zero session rows, one command and no guide choices.
Both margins consumed four rows each. Wrapped footer actions reached
the body without a gap. The same short note in a 120×40 terminal
occupied a 32-row dialog.

- Measured wrapped controls before allocating vertical margins.
  Kept the body separated from the footer. Limited the height of short
  notes, single-provider model lists without tabs and small settled
  session lists without previews. Reserved the normal session footer
  while searching or confirming a deletion. At 36×16 the two fixture
  sessions and their group headings now fit. At 120×40 the loaded
  list uses 14 rows, the single model uses 8 and the notes use 10–12.
  Refreshing sessions still reserve room for incoming results.
- Routed footer actions through the modal handlers and the existing
  session filter action. Tested the last column of rendered controls
  for opening and leaving a guide, entering and leaving session search,
  filtering, arming, cancelling and confirming deletion, toggling
  enhanced notes and cancelling. The deletion test checks the requested
  session ID without executing the returned action.
- Used the round 11 test-only capture method on the parent agent view.
  The gallery_parent_picker fixture used Commands (empty and filtered),
  a model, sessions (refreshing and loaded, each in normal, search
  and confirmation modes), guide list and Markdown viewer, plus waiting,
  raw and enhanced notes. Compared 14 states at 36×16, 40×20, 48×22,
  60×20, 80×26 and 120×40. Reviewed the 84 pairs in browser contact
  sheets, including a second pass over changed layouts. Rechecked
  equal popup bounds across the three session modes in both data
  states at each size. Distinct capture runs reused identical non-session
  states only once. All 168 new records were unpacked and compared to
  their captured styled rows.
- Clicked each of 2,994 footer cells in the final fixtures. 2,382
  returned the corresponding shortcut ID and 612 were inert hints.
  There were 246 action instances and 78 hints across the 84 final
  views. The static production inventory found 177 Shortcut declaration
  sites across 18 files, 91 clickable and 86 informational or pending.
- Reopened target/aster-tui-review-12.html offline in Chromium. The
  gallery contained 343 groups, 13 categories and 23,116 stored records.
  Exercised 575 comparison selections, the coordinates, zoom, category
  and size controls. All stored canvases matched the expected dimensions.
  No blank records, external requests, browser errors or horizontal
  overflow at 390 px were observed. Compared the Downloads copy and
  the response from http://127.0.0.1:18763/12.html with the file.
  SHA256 a303d3951d3b8d46aaf4db89e4d4ce83962203ef0fd03fd408ede9a0563eb612.
- `cargo test --locked -p aster-pager --lib -- --test-threads=1`
  passed 10,551 tests. The same binary passed all four isolated
  `app::leader_cluster --ignored --test-threads=1` tests.
  `cargo fmt --all -- --check` and `git diff --check -- crates/terminal`
  passed.
- `cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp`
  produced equal build IDs ending in
  465d7d62fb7708911ccbad204af2a53cd268bb25:aarch64-apple-darwin.
  The isolated round 9 PTY driver matched the current test source
  and passed 1/1 with this pair. Reran the round 9 TLC command for
  all eight Tui specs with no errors and zero states left in the queues.
- `cargo clippy --locked -p aster-pager --all-targets --no-deps`
  passed with 43 library warnings and 53 library test warnings including
  duplicates. The identical branches at app/modals.rs:770 predate this
  change. No diagnostics pointed to changed lines in this round.
  `cargo check --locked --workspace --all-targets` passed with warnings.

### Explicitly not claimed

The 23,116 records include historical captures and test frames. They
do not establish complete component coverage. This round reviewed
14 agent modal states, without a native font comparison or a full
Windows and Linux run. The existing TLC models do not prove visual
quality. The PTY test covers terminal recovery, not every new control.
The 86 non-clickable declarations include navigation hints and actions
still needing review, including the dashboard, tutorial and shortcuts
help. The settled session height limit does not apply while refreshing,
expanding details, showing content hits or displaying a preview column.
No release or issue closure is attributed to this review.

## Round 13 — Tutorial, shortcuts help and dashboard pickers

On macOS arm64 with Rust 1.97.1, captured the actual tutorial,
shortcuts, dashboard location and session renderers before editing.
With 36 columns and 16 rows neither the topic list nor the shortcuts
list showed a selectable item. A long topic title resumed after the
close glyph. The location and session rows touched the wrapped footer.
Shortcuts help duplicated its drawing pipeline in the agent view.

- Both hosts now use the shared help renderer. It accounts for search,
  selected row kind, expansion and available width. Detail height uses
  wrapped lines. Dashboard pickers omit unavailable actions and route
  clicks into the existing input handlers. The modal title reserves
  space for the close control. The tutorial shortens the introduction
  and next-topic label on small terminals. Only a guide heading matching
  its title is removed. Wide, single-row lists fit their topic count.
- The initial completed-tour fixture assigned selection directly and
  retained an old scroll offset. Replaced it on both sides with Enter
  and nine Right events. Returning to the list now reveals and selects
  the last topic read. Reran both tutorial captures, compared styled
  rows and reviewed every changed pair. At 120×40 the directory of
  topics decreased from 32 rows to 18. At 36×16 three topic titles are
  visible. The selected final topic was visible at all six sizes.
- Reused the round 11 capture method. The 33 states include the initial
  and completed lists, all nine topics and eight guide routes, seven
  help states, three location states and four dashboard session states.
  Several routes share a guide. At 36×16, 40×20, 48×22, 60×20, 80×26
  and 120×40, inspected 198 pairs of reconstructed terminal screenshots.
  The generator compared 396 new records to captured rows. Of 6,480
  final footer character positions, 4,608 dispatched the expected
  action ID and 1,872 did not dispatch. The 456 actionable instances
  and 210 hints are counts across sizes, not unique actions.
- Opened target/aster-tui-review-13.html offline. Chromium checked
  376 groups, 13 categories, 773 comparison selections, zoom and
  coordinates. All 23,512 stored canvases had the expected sizes.
  No empty records, browser errors, network requests from the local
  file or overflow at a 390 px viewport were reported. Compared the
  Downloads copy and http://127.0.0.1:18763/13.html byte for byte.
  SHA256 45158be7c6e1c0f89b053439ffbe25c181c7f947fa799748d527f74d29878183.
- `cargo test --locked -p aster-pager --lib footer -- --test-threads=1`
  passed 70 tests during development. New tests use rendered button
  coordinates and verify topic traversal, guide return, section and
  detail controls, search, filtering, path completion, directory and
  session selection and close actions. The round 9 TLC command passed
  all eight Tui models, with no errors and empty queues.
- Final `cargo test --locked -p aster-pager --lib -- --test-threads=1`
  passed 10,555 tests. The same binary passed four additional
  `app::leader_cluster --ignored --test-threads=1` cases.
  `cargo fmt --all -- --check`, `git diff --check`,
  `cargo clippy --locked -p aster-pager --all-targets --no-deps` and
  `cargo check --locked --workspace --all-targets` passed. Clippy
  reported 43 library warnings and 53 library test warnings including
  duplicates. The identical branches in app/modals.rs:770 and sorting
  suggestion in views/dashboard/state.rs:942 are on unchanged lines.
- `cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp`
  produced matching build IDs ending in
  e2a4ee09ea37020dbc5c991e60ee4349f0f5c8a7:aarch64-apple-darwin.
  The isolated round 9 driver matched the current PTY test source.
  It passed 1/1 against the final pair.

### Explicitly not claimed

The static inventory has 178 Shortcut declarations across 18 files.
111 enable clicks. The other 67 include instructions, progress and
actions awaiting work in feedback, extensions, memory, imports and
workflows. Counts of declarations or stored records do not measure
complete interaction coverage. This round reviewed selected viewports,
without an exhaustive check of scrolling through each document or
of all compact, Vim, theme and focus combinations. The PTY test checks
terminal recovery and TLC checks the existing finite models. Neither
establishes that every visible label is clickable. The primary review
was on macOS. Native Windows and Linux rendering remain unverified.
Several existing tutorial paragraphs still mention Grok. No publishing
or issue closure is attributed to this review.

## Round 14 – modal spacing and footer behavior

On macOS arm64 with Rust 1.97.1, compared 37 parent states at 36×16,
40×20, 48×22, 60×20, 80×26 and 120×40. The five families are feedback
(11), memory (7), Claude import (4), workflow runs (6) and extensions
(9). The extensions fixtures include six loading tabs and three forms.
The offline report embeds buffer rows, source paths, fixture names and
per-label hit coordinates. Each side uses the parent renderer. Before
and after include actual send-result transitions for feedback, with
synthetic text and no external send.

The initial red cases included missing modals, footer rows adjacent
to content, long warnings overwriting borders, a clipped consent prompt
and a missing second field in the short MCP form. The first focused
click run passed 75 of 76 tests. The failed import assertion exposed a
mislabelled Left action. Initial focus is a leaf, so Left visits its
parent before it can collapse that group. The revised test checks the
parent, collapse, expand and toggle sequence. The memory test checks
that a repeated click against a stale hit map cannot confirm deletion.
The connectors test checks the returned action without launching a browser.

Commands used from the workspace root with apps/studio initialized,
CARGO_INCREMENTAL=0, RUST_MIN_STACK=8388608 and the macOS 26.5 SDK:

```sh
cargo test --locked -p aster-pager --lib footer -- --test-threads=1
cargo test --locked -p aster-pager --lib -- --test-threads=1
target/debug/deps/aster_pager-7428ea249a8f823e app::leader_cluster --ignored --test-threads=1
cargo fmt --all -- --check
cargo clippy --locked -p aster-pager --all-targets --no-deps
cargo check --locked --workspace --all-targets
cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp
git diff --check
```

The whole pager run initially passed 10,559 with two failures and four
ignored. Both failures assumed that a 100×22 dialog spent 14 rows on
outer margins. With adaptive margins the labels now fit. Tests retain
the two-row composer and invisible-focus assertions at 100×8 and add
a 100×22 check for visible labels, intact draft and keyboard focus.

- The local capture harness used temporary test-only source copies and
  ran `aster_pager-audit gallery_parent --test-threads=1 --nocapture`
  on each side. Five renderer drivers passed per side. The before
  driver preserved empty buffers. Across 222 pairs, blank results went
  from 18 to zero. Nonblank content immediately above the first footer
  row went from 52 cases to zero. The border scan found 12 damaged rows
  before and zero after. The mouse sweep checked 9,348 footer cells,
  of which 8,172 dispatched the expected ID and 1,176 were hints.
- Reopened the embedded payload, compared every new row with the
  captured buffers and reviewed before/after sheets. Offline Chromium
  redrew 23,956 records in 413 groups, exercised 995 comparison
  selections, zoom, coordinate tables and mobile layout. Zero missing
  groups, reported script errors, external requests or horizontal
  overflow at 390 pixels. `aster-tui-review-14.html` SHA-256 is
  `72fd61d9791ae2b9419f64c64b3821c436aff892b0aca7cca598a2fd82402872`.
  The Downloads copy and loopback response matched byte for byte.
- TLC 1.7.4 ran all eight `specs/tla/Tui*.tla` models with matching
  configurations, one worker and isolated metadata. Each completed
  with zero queued states and no error.
- Both rebuilt binaries reported the same BUILD_ID ending in
  `933753451671b09ed35d732e274e63f35482e441:aarch64-apple-darwin`.
  The standalone driver for `tui_mouse_scroll_recovery_e2e.rs` matched
  the current test source. With ASTER_TUI_BIN and ASTER_ACP_BIN pointing
  to the pair, `check-current --test-threads=1` passed 1/1.
- Package formatting passed. After an unrelated transient formatting
  difference in crates/code/acp/src/computer_use_tests.rs, workspace
  formatting passed on retry without editing that file. Pager Clippy
  completed with warnings (43 library, 53 library-test including 43
  duplicates). Its identical branches in app/modals.rs at the provider
  tab handler predate this pass. No diagnostic pointed to the new
  footer handlers. Follow up separately on the redundant branch after
  checking the return-value contract of apply_model_provider_tab.
- The final pager run passed 10,562 with four ignored. The separate
  leader-cluster invocation passed those four. Workspace all-targets
  check and git diff whitespace check passed. The final test-only
  changes after capture concern the 100×8 and 100×22 label contracts.

### Explicitly not claimed

The 182 static Shortcut declarations include 142 with click handling
and 40 hints or other cases. This inventory does not identify all
buttons. The coverage of dynamic combinations, real-terminal clicks,
Vim focus transitions and native Linux and Windows remains incomplete.
Trace consent continues to require a keyboard decision. The formal
models check their specified invariants, and the PTY test covers one
recovery scenario. Neither certifies all layouts. Contact sheets were
reviewed for this round rather than individually inspecting every
historical frame at native scale. No external send, deletion, import,
authentication, release or issue closure was performed in this round.

## Round 15 – extension overlays, Vim search and picker spacing

On macOS arm64 with Rust 1.97.1 and the default features, captured 55
parent states at 36×16, 40×20, 48×22, 60×20, 80×26 and 120×40. Cases
include wrapped tabs, empty and populated data, loading, errors, search,
authorization wait, row progress, confirmation and result feedback.
The extension overlays now use the measured tab height. The wait URL
has horizontal padding. Notices and actions have separate rows.
Unavailable operations are hidden and clicks stop at the active overlay.
Vim search and confirmation use the shared footer mouse handlers.

The narrow progress fixture lost its name and border. An initial
half-width badge limit also clipped a worktree tag at 80 columns.
The existing render_location_picker_tags_worktree test caught this.
The final budget makes unused label space available to the badge.
The new English and Chinese test originally required truncation even
when text fit. It now checks the full badge at 120 columns and checks
for the full value or a prefix with ellipsis at the smaller widths.
A Clippy indexing error in the pending spinner was corrected with get.

- Temporary instrumented copies ran `aster_pager-audit gallery_parent
  --test-threads=1 --nocapture` with four drivers passing per side.
  Across 330 pairs, invisible footer targets dropped from 48 to zero,
  missing MCP tabs from 25 to zero and broken border rows from nine
  to zero. Of 11,562 footer cells, 11,304 resolved to the expected
  actions and 258 were hints. The 1,260 action label instances include
  repetitions across widths. These checks exercise synthetic fixtures.
- Compared all 660 new grids against the embedded rows and inspected
  the contact sheets. After the worktree correction 328 final grids
  were unchanged. Rechecked the two wider progress grids at 80 and
  120 columns. Narrow labels can still be shortened with ellipses.
- Offline Chromium redrew all 24,616 records in 468 groups without
  missing frames or dimension errors. Exercised 13 categories, 1,325
  comparison selections, source navigation, zoom and narrow layout
  with no external requests or page errors. The Downloads copy of
  `aster-tui-review-15.html` and the localhost response matched the
  target file byte for byte. SHA-256 was
  `2bcd7789c6984a0c3318e78dfdd0db798fda6a50353449df03d31da39baee24e`.
- TLC 1.7.4 ran the round 9 command for the eight Tui specifications
  and matching configurations. All eight completed with no errors.
- `cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp`
  succeeded. Both --build-id calls returned
  `aster-cli-pair-v1:3bcfcc3156caab9161e50d976f0ce78a9cc0a2cd:aarch64-apple-darwin`.
  The round 10 PTY driver source matched the checkout by cmp. Running
  `check-current --test-threads=1` against this pair via ASTER_TUI_BIN
  and ASTER_ACP_BIN passed the scroll, click, resize and resume case.
- `cargo fmt --all -- --check` and `git diff --check` passed.
  The pager test binary with the filters render_location_picker_tags_worktree
  and pending_badge_keeps_the_entry_name_and_right_border passed both.
- `cargo test --locked -p aster-pager --lib -- --test-threads=1`
  passed 10,568 and ignored four. Running the same test executable
  with `app::leader_cluster --ignored --test-threads=1` passed all four.
  `cargo clippy --locked -p aster-pager --all-targets --no-deps`
  and `cargo check --locked --workspace --all-targets` passed.
  Two existing collapsible-if suggestions at picker.rs lines 2768 and
  3051 concern empty-query tab handling. Review those keyboard paths
  separately if refactoring the picker. No new layout lint remains.

### Explicitly not claimed

The 186 static Shortcut declarations include 147 click-enabled sites
and 39 hints or other cases. These counts cannot establish the total
number of live controls. Dynamic data, all combinations of Markdown
and application state, real-terminal click coverage and native Windows
and Linux remain incomplete. The contact sheets do not establish
individual native-scale review of every historical capture. The model
checks cover their specified invariants. No external authorization,
server deletion, release or issue closure was performed in this round.

## Round 16 – short task lists and subagent actions

macOS arm64, Rust 1.97.1, default features. The live field for the
fullscreen close button is hit_subagent_frame_close in
app/agent_view/subagent_takeover.rs. The similarly named
hit_subagent_close has no painted rectangle. The status bar does not
emit a credits item for hit_credits. Both rectangles were absent in
the captured parent fixtures. The earlier 34/36 figure counts field
references and cannot be interpreted as a button success rate.

At 32×12 the entire expanded pane showed a group header and scrollbar.
A first correction to the fractional height cap requested two rows.
Instrumentation still measured an actual height of one, with five rows
of history, a two-row prompt and one shortcut row. The layout solver
kept a one-row separator before turn status. The final change drops
that separator when a multi-row task pane would overcommit the
viewport. The added draw and mouse regression exercises a 32-column
resize from 14 through 13 to 12 rows. It checks for the first task
below the header, a visible history entry and composer, and the stop
action at the shortest size.

- A temporary test copy ran `aster_pager-audit gallery_parent
  --test-threads=1 --nocapture` using the task_icon_mouse_tests
  fixtures and real AgentView drawing. One driver passed per version.
  Capture sizes were 26×10, 32×12, 36×16, 40×20, 48×22, 60×20,
  80×30 and 120×40. The two types were background tasks and subagents,
  each with dock disabled and enabled. At the three shorter heights
  the enabled dock fell back to the top pane or was hidden.
- Painted task controls were located by glyph. Mouse movement, redraw
  and left press covered every bracket and inner cell. Checked the
  opened view, child identity or returned stop action. The child close
  test read the painted label at the actual frame hit rectangle and
  sent input through handle_input. Before the fix there were 60 label
  instances and 210 successful probes. After it there were 70 and 240.
  The ten recovered controls are from the four 32×12 combinations.
- Inspected four contact sheets with 144 embedded captures, including
  the four original 32×12 cases. Excluded redundant reveal frames when
  the controls were already visible. Decoded and compared each new
  row with the saved renderer grids. Offline Chromium checked 24,760
  records in 472 groups and 1,357 comparison selections, including
  the new width controls, coordinate tables and zoom. No missing
  frames, dimension mismatches, page errors or external requests.
  The HTTP response and Downloads file matched the target bytes of
  `aster-tui-review-16.html`. SHA-256 was
  `ba70c1a558ae2a4e23d974f2f04ec5bee7d8c05b73676730413f7efec94e1540`.
- The round 9 TLC command with one worker and 1.7.4 completed all
  eight existing Tui models with no errors and empty queues. The
  specifications were unchanged during layout adjustments.
- `cargo fmt --all -- --check`, `git diff --check` and
  `cargo clippy --locked -p aster-pager --all-targets --no-deps`
  passed. The existing redundant format references in tasks_pane.rs
  line 542 concern the schedule prompt and suffix. Leave their
  cleanup for the scheduled task formatter. The changed sizing and
  mouse test lines had no diagnostics.
- `cargo test --locked -p aster-pager --lib -- --test-threads=1`
  passed 10,569 with four ignored. The same test binary with
  `app::leader_cluster --ignored --test-threads=1` passed those four.
- `cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp`
  succeeded. Both binaries reported
  `aster-cli-pair-v1:dbe53ccfd8f44d35daaa7bf2be991d66cf945967:aarch64-apple-darwin`.
  The unchanged PTY driver from round 10 passed one scroll, click,
  resize and resume scenario via `check-current --test-threads=1`
  with ASTER_TUI_BIN and ASTER_ACP_BIN pointing to that pair.
- `cargo check --locked --workspace --all-targets` passed with existing
  future compatibility notices for block and proc-macro-error2.

### Explicitly not claimed

The 26×10 layout keeps the existing suppression below 12 rows and
clips running status text. The narrow_area_clips_cue_tail_keeping_counts
test documents priority for counts. Compact wording remains to review.
The task viewer's own controls, mixed task lists, all Markdown states,
native Windows and Linux and every interaction in a live terminal
remain outside these probes. A simulated stop returned an action and
did not terminate a real process. The existing finite models do not
prove pixel spacing. No release or issue operation was performed.

## Round 17 – watcher counts, queue state and opening the tasks pane

Tested on macOS arm64 with Rust 1.97.1 and default features. In the
26×10 capture, the running command ended with a partial word. Clicking
the cue focused Tasks and changed the shortcuts row while the pane
remained hidden. The same effect occurred for a subagent and for a
mixed list. Every one of 66 positions across the three original labels
reproduced it. The render path now budgets the icon and label together.
It retains complete counts where space permits and uses an aggregate
when the full list cannot fit. Only an explicit focus can reveal the
pane below 12 rows. In this case the layout borrows from the history
minimum as needed after giving up the separator. At 26×10 the command
fixture still shows its history entry, prompt and shortcut row.
The cue can move vertically when focus changes. The regression test
reads the new rectangle before clicking to close.

The temporary capture harness ran two tests on copies of the checkout
with `aster_pager-audit gallery_parent --test-threads=1 --nocapture`.
The component driver toggles the presence of commands, monitors,
loops, subagents and workflows. Counts are one for each present kind
except monitors, which use two. The 31 nonempty subsets have four
states each. With no work, the three parked states still render. The
states cover idle, waiting, a sendable queue and a held queue of three.
For each of 26, 32, 36, 40, 48, 60, 80 and 120 columns, 127 cases
produce 1,016 comparisons. The original text lost the complete queue
count in 300 cases and ended with a separator or comma in 81 cases.
The first compact pass still rendered identical sendable and held text
in 50 comparisons at 26 and 32 columns. The final change adds a return
key indicator when the longer instruction cannot fit. Legacy Windows
console handling avoids that glyph.

The parent driver drew command, subagent and mixed work at the eight
round 16 viewport sizes. It hid the initial pane and suppressed the
one-time tip to isolate layout. Each click uses a fresh fixture and
goes through handle_input at an actual cue cell. It checks focus and
at least two visible task rows. Click tests cover the entire cue width,
including the icon. The before and after captures each include the
initial and opened views. These account for another 96 images.

- Both capture drivers passed per version. All 647 final label cells
  opened a visible pane. Label lengths changed with the captions.
  The original 671 cells included 605 successes. In the 1,016 final
  component cases, zero queue counts were lost and zero lines ended
  with a dangling comma or separator. All 256 sendable cases had an
  Enter hint or return glyph. None of the 256 held cases had one.
  Every 120-column case preserved the original wording. The last
  change affected only 63 sendable cases at widths 26 and 32. Compared
  their new sheet with the original after reviewing the eight width
  matrices and three full-view contact sheets.
- Reopened the embedded payload and compared each of 2,128 new
  records to the captured rows. Offline Chromium redrew 26,888 records
  across 507 groups. Checked 1,637 comparison selections, source
  navigation, 13 category tabs, coordinate tables, zoom and narrow
  layout. No script errors, missing images or external requests.
  `aster-tui-review-17.html` in Downloads and the local HTTP response
  matched the generated target bytes. The final SHA-256 was
  `2d004cdc43b461a228469f44b022ede60e142cb8ef9eb7f30311001b09647013`.
- A new queue test initially expected the short form even when the
  full non-sendable label fit. The test now asserts the exact suffix
  in each state. The pager binary with `--test-threads=1
  views::turn_status::watcher_tests clicking_idle_cue_reveals_an_actionable_task`
  passed four. The same three watcher tests also passed in a separate
  process with `GROK_FORCE_LEGACY_CONSOLE=1`.
- TLC 1.7.4 ran all eight existing Tui models with the round 9
  command. All reported no error and empty queues. The final key
  indicator changed the Rust label only and did not change a model.
- `cargo test --locked -p aster-pager --lib -- --test-threads=1`
  passed 10,573. Four ignored tests passed separately via the test
  executable with `app::leader_cluster --ignored --test-threads=1`.
  `cargo fmt --all -- --check`, `git diff --check` and
  `cargo clippy --locked -p aster-pager --all-targets --no-deps`
  passed. The two existing redundant format references on line 542
  of tasks_pane.rs are the schedule formatting warnings described in
  round 16. No diagnostics targeted the new sizing or cue code.
- `cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp`
  produced matching build IDs
  `aster-cli-pair-v1:130ba884151910c441f942c76a53ae6e6443333f:aarch64-apple-darwin`.
  The unchanged PTY driver from round 10 ran via
  `check-current --test-threads=1` with ASTER_TUI_BIN and ASTER_ACP_BIN
  set to that pair. The scroll, click, resize and resume case passed.
- `cargo check --locked --workspace --all-targets` passed with warnings.

### Explicitly not claimed

This covers the listed task presence combinations and queue states at
fixed sample counts. The smallest parent tested was 26×10. Other
counts, smaller screens, competing overlays, native Windows and Linux,
and every task viewer button remain unverified. Contact sheets and
renderer grids do not certify each historical capture at native scale.
The return glyph is a keyboard hint. Mouse clicks on the watcher cue
toggle the tasks pane. No real queue message was sent, no issue was
closed and no release was published.

## Round 18 — Detail viewer input and selection

On macOS arm64 with Rust 1.97.1 the old footer inserted command
characters into a query on 74 center presses. At 26×10 the divider
also painted over the search match in Markdown. The new footer uses
the active input and selection modes. ListPane owns the input row
and selection reserves its row before computing the viewport.

- Temporary audit copy with an appended test helper, run using
  `python3 "$z/capture18.py" eighteenfinal` and
  `REVIEW_FRAMES="$d/eighteenfinal/img" "$d/eighteenfinal/aster_pager-audit" gallery_parent --test-threads=1 --nocapture`.
  Fresh AppView instances handled left presses on all 3,734 cells
  of 492 visible footer and close control instances. All checked
  outcomes matched. Markdown, BgTask and PlainText cover three of
  eleven ViewerKind variants for this specific protocol.
- `python3 "$z/report18.py" eighteenfinal` compared 256 records from
  16 groups at eight sizes before and after. Offline Chromium via
  `node qa.js "$file"`, `node sheets.js` and `node panels.js` redrew
  27,144 records across 523 groups with 1,765 comparison selections
  and 13 tabs. No page errors or external requests. Reviewed four
  comparison sheets and checked the 26×10 match above the query.
  Downloads and HTTP /18.html matched target/aster-tui-review-18.html
  via cmp. SHA-256 f6be94a95fbda14df300b29cd8758837a38e8377ac84d1a19451a977a268bd73.
- `cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp`
  gave both binaries the base ID
  `aster-cli-pair-v1:0b504205a7a5ac86b1a60c2df923c688a38fe8fc:aarch64-apple-darwin`.
  The tree included local edits. The round 10 PTY driver source
  matched the checkout. With ASTER_TUI_BIN and ASTER_ACP_BIN pointing
  to this build, `check-current --test-threads=1` passed one scroll,
  click, resize and resume scenario.
- TLC 1.7.4 with the round 9 command passed eight existing Tui
  models with empty queues before the final layout edit. No model changed.
- `cargo test --locked -p aster-pager --lib -- --test-threads=1`
  passed 10,575 tests. The pager test executable passed four more with
  `app::leader_cluster --ignored --test-threads=1`. Both new tests passed.
  `cargo fmt --all -- --check`, `git diff --check`,
  `cargo clippy --locked -p aster-pager --all-targets --no-deps`
  and `cargo check --locked --workspace --all-targets` passed.
  Warnings remain. No Clippy diagnostic referenced the three changed files.

### Explicitly not claimed

The other eight ViewerKind variants, clipboard contents, overlay
combinations, exhaustive Markdown, native Linux and Windows and
individual full-resolution inspection of all historical captures remain
outside this round. Model checks do not verify pixels or mouse targets.
The static index and passing samples do not establish overall completion.
No release or issue closure was performed.

## Round 19 — Tool detail viewers and web failures

On macOS arm64 with Rust 1.97.1, web fetch and web search failures
produced header-only viewers. A fixed-width line above Sources also
wrapped at 36 columns. Both viewers now retain multiline errors and
partial content. A single blank separates sources from nonempty content.

- Temporary test copy using the round 18 driver with tool fixtures
  and an in-memory sink at AgentView::copy_to_clipboard. Commands
  `python3 "$z/capture19.py" base19` and
  `python3 "$z/capture19.py" final19` built the test executables.
  For each stage, `REVIEW_FRAMES="$d/$stage/img" "$d/$stage/aster_pager-audit" gallery_parent --test-threads=1 --nocapture`
  ran with BASELINE=1 for the first stage only. The final pass used
  a fresh AppView per left press. Five copy labels delivered exact
  command, path, pattern, URL and query strings to the sink across
  346 cells. All 11,135 cells of 1,449 visible close and footer
  control instances matched the checked outcomes. Quote checks tested
  the nonempty prompt, without verifying exact quote content.
- `python3 "$z/report19.py" final19` verified 752 embedded records
  across 47 groups at eight sizes. Comparing each pair found 44 changed
  grids confined to failed requests and web search layouts. The
  combined round 18 and 19 index checked the source enum and constructor
  names against 11 kinds and 12 routes, including ListDir as PlainText.
  The two rounds cover 63 groups, 1,941 control instances and 14,869
  click positions. The earlier three kinds retain round 18 evidence.
- Offline Chromium via `node qa.js "$file"`, `node sheets.js` and
  `node panels.js` checked 12 route links, 13 tabs, 2,141 comparison
  selections and 27,896 records in 570 groups. No missing records,
  script errors or external requests. Reviewed 12 comparison sheets.
  Downloads and HTTP /19.html matched target/aster-tui-review-19.html
  via cmp. SHA-256 f229f54a79d379f4d3248c47ce648517b01a5d7165ffc82273c71ed2b728100d.
- `cargo test --locked -p aster-pager --lib -- --test-threads=1`
  passed 10,576 including the new web regression. The test executable
  passed four more with `app::leader_cluster --ignored --test-threads=1`.
  `cargo fmt --all -- --check`, `git diff --check`,
  `cargo clippy --locked -p aster-pager --all-targets --no-deps` and
  `cargo check --locked --workspace --all-targets` passed with warnings
  in Clippy and the workspace check. No Clippy diagnostics referenced
  the changed viewer files. All eight Tui models completed with zero
  queued states and no errors via the round 9 TLC command.
- `cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp`
  produced matching base IDs on the modified checkout
  `aster-cli-pair-v1:b35ce943e4d083202b26f52a22c8cd902b0889c6:aarch64-apple-darwin`.
  The round 10 driver source matched the checkout. With ASTER_TUI_BIN
  and ASTER_ACP_BIN set to the new pair, `check-current --test-threads=1`
  passed one scroll, click, resize and resume PTY scenario.

### Explicitly not claimed

The 26×10 directory screenshot still shows two blank rows between
the wrapped header and the first filename, pushing that name offscreen.
The expanded list renderer retains panel padding even though the detail
viewer discards the panel background. Follow up in static_lines_from_block.
Coverage of viewer types does not establish coverage of all states,
overlays, Markdown, actual clipboard writes, network services, native
Linux or Windows, or all historical frames at full resolution.
No issue was closed and no release was published.

## Round 20 — Directory padding and wheel traversal

macOS arm64, Rust 1.97.1. At 26×10 a wrapped title plus two empty
rows left no visible files. The viewer retained panel padding while
discarding its background. Disabling that decoration for the viewer's
expanded output restores main.rs on the first screen. The transcript
renderer keeps its defaults. The two Grep states at all eight sizes
matched the old cells exactly.

- An initial rapid synthetic loop omitted the event loop's scroll ticks.
  Discarded those measurements. Replayed fixed wheel input using
  AppView::handle_input_at_with_paste_provenance at 200 ms intervals,
  one event per tick and three lines per tick. The pre-fix copy used
  the previous viewer source. The current copy matched the working
  source. The temporary audit command was
  `python3 "$z/precisecap20.py" "$stage"` followed by
  `REVIEW_FRAMES="$d/$stage/img" "$d/$stage/aster_pager-audit" gallery_parent --test-threads=1 --nocapture`
  for before20 with BASELINE=1 and after20 without it. Empty and failed
  directory entries and failed Grep entries are excluded from the
  viewer by RenderBlock::has_normal_fullscreen_viewer.
- `python3 "$z/report20.py" after20` checked 272 records across
  17 groups at eight sizes. For each size the initial viewport plus
  24 events each way showed every one of 64 names in order, with the
  same visible names after returning. 338 close and footer controls
  passed all 2,567 cell presses in 88 non-wheel states.
- Offline Chromium via `node qa.js "$file"`, `node sheets.js` and
  `node panels.js` verified 587 groups, 28,168 records, 2,277
  comparisons, 392 viewport ranges and 12 route links. No script
  errors or external requests. Reviewed five sheets. Downloads and
  HTTP /20.html matched target/aster-tui-review-20.html via cmp.
  SHA-256 042d97428862f890200ca4064efca942056c0b4438f3bd0d0069c066cfaf66bc.
- `cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp`
  gave both modified-checkout binaries the same base ID
  `aster-cli-pair-v1:3c4a8d40b8b1502289739dad17fcd19cb01ac26f:aarch64-apple-darwin`.
  The unchanged round 10 PTY driver passed one scroll, click, resize
  and resume scenario with `check-current --test-threads=1` using
  ASTER_TUI_BIN and ASTER_ACP_BIN set to this pair. All eight Tui
  models passed with empty queues using the round 9 TLC command.
- `cargo test --locked -p aster-pager --lib -- --test-threads=1`
  passed 10,577 tests. The pager executable with
  `app::leader_cluster --ignored --test-threads=1` passed four.
  `cargo fmt --all -- --check`, `git diff --check`,
  `cargo clippy --locked -p aster-pager --all-targets --no-deps` and
  `cargo check --locked --workspace --all-targets` passed. Clippy and
  workspace warnings remain. None of the Clippy diagnostics targeted
  the changed viewer files or compact directory test.

### Explicitly not claimed

In visual selection at 26×10 the count consumed one line, pushing the
first name below the viewport. The fixed wheel checks do not cover
every native trackpad cadence, arbitrary wrapping, concurrent updates,
all terminal backends or the full history of each transcript.

## Round 21 — Selection counts without a lost content row

On macOS arm64 with Rust 1.97.1 the previous selection status displaced
the first directory entry at 26×10 and clipped the unit at 18×10. Moved
it to the free space before the close button. Full, compact and numeric
forms use the remaining width. The content viewport now keeps its
height. The compact test verifies four body rows and a gap before [x].

- The round 19 temporary harness ran
  `python3 "$z/capture21.py" "$stage"` and
  `REVIEW_FRAMES="$d/$stage/img" "$d/$stage/aster_pager-audit" gallery_parent --test-threads=1 --nocapture`
  using old21 with BASELINE=1 and new21 without it. Both succeeded.
  The final renderer and viewer module in the capture matched the
  checkout via cmp. At nine sizes from 18×10 to 120×40 the two runs
  gave 666 records in 37 groups across 12 constructors. The active
  selection tests verified all 6,857 cells of 889 visible controls
  including 675 close-button cells. Quote acceptance checks only the
  nonempty prompt. Copy requests were intercepted before system I/O.
- `python3 "$z/report21.py" new21` read the first log record after
  the libtest prefix and scoped header assertions inside the popup
  border so background cells at 120 columns remained outside the
  comparison. Checked 225 counts (199 full, 26 compact) and 108
  cleared headers. Background tasks already at the end still selected
  one line after two downward movements. The ten-line fixture used the
  plain text viewer.
- `node qa.js "$file"`, `node sheets.js` and `node panels.js` in
  offline Chromium checked 624 groups, 28,834 records, 2,610 comparison
  selections, 392 prior wheel ranges and 12 prior route links with no
  script errors or network requests. Reviewed ten comparison sheets.
  Downloads and HTTP /21.html matched target/aster-tui-review-21.html
  via cmp. SHA-256 5a458b16dfc23d399958b50d2b8ac3fdb4c80d6815963dcffe1ff81b18c4109a.
- `cargo test --locked -p aster-pager --lib -- --test-threads=1`
  passed 10,578 tests. The pager executable with
  `app::leader_cluster --ignored --test-threads=1` passed four more.
  `cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp`
  produced a matching pair on the modified checkout with base ID
  `aster-cli-pair-v1:4caae236097eac4d60e087f5366bb6b0222b715a:aarch64-apple-darwin`.
  Source comparison of the round 10 PTY driver succeeded. With the
  new pair in ASTER_TUI_BIN and ASTER_ACP_BIN, the driver passed one
  scroll, click, resize and resume case via `check-current --test-threads=1`.
- `cargo fmt --all -- --check`, `git diff --check`,
  `cargo clippy --locked -p aster-pager --all-targets --no-deps`
  and `cargo check --locked --workspace --all-targets` passed.
  Warnings remain. No Clippy diagnostic referenced the modified
  agent viewer renderer or the new test.

### Explicitly not claimed

Selection count cases cover 1, 3 and 10 logical lines. The numeric
fallback for much narrower headers, simultaneous search and selection,
arbitrary overlays, native Linux and Windows and individual full-size
review of all archived frames remain outside this round. A long path
can still wrap over the first screen at 18 columns. The eight prior
Tui model checks did not model header placement. No release was made
and no issue was closed.

## Round 22 — Viewer filtering and recovery

On macOS arm64 with Rust 1.97.1, an empty filter left a blank viewer.
The first cell of 56 quote and 16 select hints had no effect. Esc closed
the viewer in 36 filter recovery cases. Empty filters now show No matches,
omit unavailable hints and allow clearing the query. Accepted queries use
display width for the right inset and compact labels on narrow screens.

- Temporary test driver with a clipboard sink, for before22 and after22,
  used `python3 "$z/capture22.py" "$stage"` and
  `REVIEW_FRAMES="$d/$stage/img" "$d/$stage/aster_pager-audit" gallery_parent --test-threads=1 --nocapture`.
  The baseline used BASELINE=1. Reviewed 14 comparison sheets covering
  4 constructors × 14 states × 9 sizes, 504 pairs. The two focused
  regressions passed. `python3 "$z/report22.py" after22` checked 14,363
  cells of 1,906 controls and 252 exact first-cell quote payloads.
- Offline Chromium drew 29,842 records without empty images or dimension
  errors, exercised 13 tabs and reported no page errors or external requests.
  Downloads and localhost copies of aster-tui-review-22.html matched
  SHA256 9949707ee021cf7f0ceb98724467900b1976544904e99a716367740fd552d3f0.
- `cargo test --locked -p aster-pager --lib -- --test-threads=1` passed
  10,580 with 4 ignored. Running the same binary with
  `app::leader_cluster --ignored --test-threads=1` passed all 4.
  `cargo fmt --all -- --check`, `git diff --check`,
  `cargo clippy --locked -p aster-pager --all-targets --no-deps` and
  `cargo check --locked --workspace --all-targets` passed with existing
  warnings. No Clippy diagnostic referenced the four changed files.
- `cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp`
  built the pair from the modified checkout at base 97e0c536b.
  With ASTER_TUI_BIN and ASTER_ACP_BIN set, the source-compared PTY driver
  `check-current --test-threads=1` passed one scroll/click/resize/resume test.
  TLC 1.7.4 with `-workers 1` passed all eight existing Tui models.

### Explicitly not claimed

The models do not prove visual spacing. Contact sheets do not establish
individual full-size review. Search without a hit still retains the current
row and lacks an explicit miss indicator. Long paths can fill a narrow
viewport. Coverage of every overlay, Markdown combination, system clipboard,
native Windows and Linux remains open. No release or issue closure.

## Round 23 — Feedback actions and short windows

The previous footer inventory included 39 hint declarations. The three
feedback navigation hints mapped to four states, with 32 visible hints
across nine sizes. They had no click target. At 26 × 10 the draft list
lost every row to search chrome, the picker hid its selected value,
the trace question hid all choices and the composer still offered
label editing after the labels disappeared. At 18 × 10 the five
isolated modal renders returned blank buffers.

- Shared arrows now dispatch Up and Down. The modal aligns available
  actions with visible focus, gives the last free row to draft text,
  and shortens the trace wording on tight grids. Trace consent still
  requires the keyboard. Below the modal minimum the window displays
  a resize prompt and clears stale hit areas.
- On macOS arm64 with Rust 1.97.1 the temporary copied-source driver ran
  `python3 "$z/capture23.py" "$stage"` then
  `REVIEW_FRAMES="$d/$stage/img" "$d/$stage/aster_pager-audit" gallery_parent --test-threads=1 --nocapture`
  for before23 and after23c. Compared 45 pairs in two contact sheets
  and enlarged selected cases. In 30 layouts with navigation arrows,
  60 clicks matched keyboard results and buffers. Each down action
  changed the display and up restored it. Two tight label states dropped
  the invisible focus. Five resize notices were excluded from actions.
  The focused driver passed 56 tests including the temporary gallery.
  `python3 "$z/verify23.py"` checked visible content, actions and default
  trace choices on all 45 output buffers.
- `python3 "$z/report23.py" after23c` and offline Chromium `node qa.js`
  verified 685 groups, 29,932 decoded records, 3,159 comparisons,
  13 tabs and no network fetch or page error. The 90 new records matched
  captured source rows. The local HTTP and Downloads copies of
  aster-tui-review-23.html matched the generated file, SHA256
  cdc5fb753671697ceabe9c7f8c832ddcf2ee5a73edbc7039c7d0a733652ef8f5.
- The revised 184 footer declarations include 149 enabled definitions
  and 35 individually classified hints. Two shared arrow definitions
  replace three grouped hints. The redundant picker typing hint was
  removed. The remaining inventory has 27 directional declarations,
  one mixed navigation and drag helper, three input hints, one gesture,
  two statuses and one explicit keyboard confirmation.
- The first test run caught a changed picker label. Restored Enter select
  in the picker, kept Press Enter on the confirmation and fixed formatting.
  TLC 1.7.4 `-workers 1` completed all eight existing Tui models with
  empty queues and no errors.
- Final `cargo test --locked -p aster-pager --lib -- --test-threads=1`
  passed 10,583 with 4 ignored. Running that binary with
  `app::leader_cluster --ignored --test-threads=1` passed all 4.
  `cargo fmt --all -- --check`, `git diff --check`,
  `cargo clippy --locked -p aster-pager --all-targets --no-deps` and
  `cargo check --locked --workspace --all-targets` passed. Warnings
  remain but Clippy referenced none of the four modified files.
- `cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp`
  produced matching source digest 9ef93d83636cc6d087f9fdb1ef0818751aaf2958
  on aarch64-apple-darwin. The source-compared PTY driver
  `check-current --test-threads=1` with ASTER_TUI_BIN and ASTER_ACP_BIN
  passed one scroll, click, resize and resume case.

### Explicitly not claimed

The PTY case does not cover feedback submission. No feedback was sent.
The models do not prove visual spacing. The resize prompt does not make
a full modal usable at 18 columns. Wide windows with short lists still
have excess vertical space. Other modal navigation, every state combination,
individual full-size review of the archive and native Linux and Windows
remain open. No release or issue closure.

## Round 24 — Feedback draft lists and confirmations

Baseline at 120 × 40 used a 26-row dialog for both three and forty
drafts. At 26 × 10, Delete failed displaced every item. The discard
question and cancel label were clipped. Loading, deleting, opening
and confirmation states still displayed browse commands.

- The tabbed draft list uses the existing body limit with two rows of
  tab chrome. Three drafts now take a 12-row popup. A long list retains
  its 18 visible entries. Explicit compact mode retains its full height.
  The last free row goes to draft text before the divider and gap.
  Edge navigation is dimmed. Confirmation offers confirm and cancel
  instead of list commands. A repeated press at the same position during
  the existing double-click interval cannot approve discarding edits.
- Review of a first revision caught two additional problems. Loading
  errors also claimed the list was empty. In a separate instrumented
  run, typing the first query character shifted the search bar down one
  row at 35 × 17, 37 × 21 and 45 × 31. The renderer now measures before
  hiding filtered actions. Checks include those three grids and 53 × 25,
  57 × 27 and 79 × 29. The previous second-row message is absent in all
  eight grids displaying the error.
- Temporary copied-source captures on macOS arm64 with Rust 1.97.1 used
  `python3 "$z/capture24.py" "$stage"` and
  `REVIEW_FRAMES="$d/$stage/img" "$d/$stage/aster_pager-audit" gallery_parent --test-threads=1 --nocapture`
  for before24 (BASELINE=1) and after24c. The driver passed 59 tests via
  `--test-threads=1 views::feedback_modal::tests --skip gallery_parent`.
  `python3 "$z/verify24.py"` checked 144 pairs from 16 states and nine
  sizes. Four contact sheets and enlarged samples were inspected.
  In 104 layouts with enabled footer controls, 280 instances and 2,144
  cells matched keyboard outcomes and complete redraws. Each press used
  fresh modal state. The 16 resize prompts were excluded. No live account,
  feedback send or persistent draft deletion was involved.
- `cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp`
  produced matching source digest 65d5eec2e2a9c5671e9f2e854b363a65335e2f66
  on aarch64-apple-darwin. With ASTER_TUI_BIN and ASTER_ACP_BIN set,
  the source-compared `check-current --test-threads=1` driver passed
  one scroll, click, resize and resume test. TLC 1.7.4 with `-workers 1`
  passed all eight existing Tui models.
- `python3 "$z/report24.py" after24c` verified all new records against
  the raw cells. Offline Chromium `node qa.js` exercised 13 tabs and
  3,303 comparisons and drew 30,220 records in 701 groups with no
  dimension failures, page errors or external requests. Downloads and
  local HTTP copies of aster-tui-review-24.html matched SHA256
  2edfc58f503c3e909ba09a901371ea5a0b8d93b071261d0447cae0031df88c12.
- Final `cargo test --locked -p aster-pager --lib -- --test-threads=1`
  passed 10,587 with 4 ignored. Running that binary with
  `app::leader_cluster --ignored --test-threads=1` passed all 4.
  `cargo fmt --all -- --check`, `git diff --check`,
  `cargo clippy --locked -p aster-pager --all-targets --no-deps`
  and `cargo check --locked --workspace --all-targets` passed.
  Existing warnings remain.

### Explicitly not claimed

The 151 enabled definitions among 186 footer declarations include
conditionally disabled arrows. These counts do not establish application
click coverage. The PTY driver does not exercise draft persistence.
The eight models do not prove layout or confirmation safety. Double-click
protection was exercised at the same cell within 300 ms. Coverage does
not extend to every pointer trajectory, timing, full-size archive image,
overlay combination, Markdown input, native Linux or Windows. Compact
mode keeps full height. No release or issue closure.

## Round 25 — Footnotes, reference definitions and fenced code spacing

- macOS arm64, Rust 1.97.1, default features. The initial focused
  tests exposed false links from Chinese footnote bodies, a reference
  target on its own line and a CR left at the end of a styled line.
  The shared parser now recognizes footnotes. Pretty output renders
  bracketed markers, preserves actual body links and keeps reference
  destinations next to labels. Newline handling preserves source offsets.
- In the first revision, case 106 lost the fenced block background and
  both padding rows. This was reproduced twice at 80 columns. The
  existing pager padding test also failed (10,586 passed, one failed,
  four ignored). Restoring the line style in the highlighted newline
  path addresses that regression. The report retains six intermediate
  views alongside the original and corrected views.
- The offline viewer originally populated an unrelated example. The
  57-character first Markdown input displayed zero characters. The
  viewer now targets the source panel explicitly.
- Temporary PTY harness commands used
  `python3 run.py old pair24c`, `python3 run.py new pair25m` and
  `python3 run.py final pair25f`. The initial 48-column streaming
  table timed out twice waiting for START above the viewport. The
  probe now waits for the visible table value with the same timeout.
  The baseline rerun passed. Inputs and time limits were unchanged.
- `cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp`
  produced paired digest aa6e144dab1a67bcb8e6bde58e7679deb9aa65c8.
  With ASTER_TUI_BIN and ASTER_ACP_BIN set, source-compared
  `check-current --test-threads=1` passed the scroll, click, clear,
  resize and SIGCONT test. Baseline and final each passed 136 PTY
  runs (34 inputs at 36 × 16, 48 × 22, 80 × 30 and 120 × 40).
  `python3 padding.py` matched background bounds in six views of 106.
  At 80 columns the restored block spans 72 cells on three rows.
  At 48 columns the bottom viewport shows just the lower edge.
  Scrolling up reveals the literal and padding.
- `python3 report.py` matched 446 new records to raw cell captures.
  Reviewed overview sheets across sizes and enlarged content samples.
  Offline Chromium `node sheets.js` verified 113 Markdown source
  strings and 34 new destinations. `node qa.js` checked 13 tabs,
  3,439 comparisons and 30,666 record dimensions across 735 groups.
  No empty groups, page errors or external requests. The Downloads
  file and loopback copy of aster-tui-review-25.html matched SHA256
  9ee063798fc17162132f970854d6a96751445da16ed936c62e79148564b60145.
- `cargo test --locked -p aster-markdown -p aster-markdown-core --lib -- --test-threads=1`
  passed 514 and 42. `cargo check --locked --workspace --all-targets`
  and `cargo clippy --locked -p aster-markdown -p aster-markdown-core --all-targets --no-deps`
  passed. Existing warnings include sorting in parse.rs and an
  optional return in mermaid.rs, both outside the edits.
- Final `cargo test --locked -p aster-pager --lib -- --test-threads=1`
  passed 10,587 with four ignored, including a pass for the padding
  regression. The same binary with
  `app::leader_cluster --ignored --test-threads=1` passed all four.
  `cargo fmt --all -- --check` and `git diff --check` passed.

### Explicitly not claimed

Escaped brackets in 84 and 91 still collide with math normalization.
Nested image click priority, all dynamic state combinations, full-size
visual inspection of every archived record and native Linux or Windows
remain unverified. PTY cell reconstructions use a local fixture provider.
The prior eight TUI models do not prove Markdown rendering. No release
or issue closure in this round.

## Round 26 — Markdown escapes, quoted equations and renderer inventory

- macOS arm64, Rust 1.97.1, default features. The initial focused
  Markdown tests reproduced dollar signs in place of literal brackets
  in 84 and 91. Additional failures showed separate quoted paragraphs
  and two list entries being merged into display math. The normalizer
  now preserves unmatched bracket escapes. Definitions use an unescaped
  closing bracket and apply prose escapes to labels. Tests cover raw,
  pretty, streamed and linked output, including even backslash counts.
- Comparing PTY results revealed a spare rail-only row and a missing
  rail on quoted equations in 115 and 127. A focused test reproduced
  the issue. Display math now shares opening-prefix handling with
  tables and renders quote rails on each row of a matrix. Additional
  assertions check nested quotes, inline lead-in text and raw mode.
- `cargo test --locked -p aster-markdown --lib -- --test-threads=1`
  passed 518. `cargo clippy --locked -p aster-markdown --all-targets --no-deps`
  passed. The existing optional return in mermaid.rs and sort in
  parse.rs are outside the changed lines.
- `cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp`
  produced paired digest 4cca91f403f95a7763c9b1fa3b0bb33af2593a18.
  The source-compared `check-current --test-threads=1` passed one PTY
  scroll, click, clear, resize and resume test with ASTER_TUI_BIN and
  ASTER_ACP_BIN pointing to the pair. The temporary capture driver
  used `python3 run.py old pair25f` in three batches (76, 28 and 16)
  and `python3 run.py final pair26f` (120). All passed at 36 × 16,
  48 × 22, 80 × 30 and 120 × 40. Reused resize filenames were excluded.
  `python3 resizes.py` isolated all ten runs of 130–134 by build and
  case, taking each through 120 × 40, 48 × 32 and back.
- A temporary syn visitor traversed 712 Rust files in aster-pager/src
  and found 297 signatures accepting direct mutable Buffer or Frame
  references. The historical index matches 273 by unique path and name.
  Six same-name methods need disambiguation. Of 18 new signatures, one
  is an empty default implementation. Repeating the enum and HitArea
  scan returned the same 179 entries. This is a syntactic inventory.
- `python3 cap26.py` instrumented a temporary source copy before the
  quoted-equation fix. With REVIEW_FRAMES set,
  `aster_pager-audit --test-threads=1 views:: app::agent_view:: minimal:: scrollback:: slash:: tips::`
  passed 5,482 and produced 1,058 intermediate buffers in 15 functions.
  `python3 direct.py` and `aster_pager-audit audit_direct26 --test-threads=1`
  passed one additional direct test and retained 66 buffers in two
  functions. The checks covered copy and enlarge alone and together,
  9,840 per-target cell checks at six widths, and 36 minimal dropdown
  geometry cases including 12 insufficient-height cases.
- `python3 report.py` re-read all 1,538 additions against source cells.
  Offline Chromium via `node qa.js`, `node sheets.js`, `node detail.js`
  and `node buffer.js` verified 13 tabs, 3,576 comparisons, 143 Markdown
  inputs, 47 new entry points, 297 inventory rows and all 32,204 record
  dimensions in 782 groups. No page errors or external requests.
  Reviewed overview sheets and enlarged 80-column excerpts for the 30
  Markdown cases, the 66 direct views and samples of intermediate buffers.
  Local HTTP and Downloads copies of aster-tui-review-26.html matched
  SHA256 f70ee07623b1c54456ddea343183de238da7f5bb58219ef1ebe1758ab26ea2bf.
- Final `cargo test --locked -p aster-pager --lib -- --test-threads=1`
  passed 10,587 with four ignored. The same test binary with
  `app::leader_cluster --ignored --test-threads=1` passed four.
  `cargo fmt --all -- --check`, `cargo check --locked --workspace --all-targets`
  and `git diff --check` passed with existing build warnings.

### Explicitly not claimed

Case 130 still separates a bullet and a display equation. In 132 the
leading source space offsets the first quote rail by one cell relative
to the formula. Idle icon contrast needs review in the enclosing view.
Intermediate buffers can be blank or partial. No complete visual or
interaction coverage, click execution for the direct hover probes,
macro expansion, all possible Markdown or overlay combinations,
native Linux or Windows validation, new formal proof, release or issue
closure is claimed.

## Round 27 — List formulas, quote rails and selected message controls

On macOS arm64 with Rust 1.97.1 and the macOS 26.5 SDK, using the
workspace defaults and one test thread:

- Three new aligned layout cases failed first. All three passed after
  fixing the list marker join, matrix hanging indent and quote prefix.
  `cargo test --locked -p aster-markdown --lib -- --test-threads=1`
  passed 521. The paired 80-column screenshots for 230 and 232 now show
  the bullet on the formula row and the two rails in the same column.
- `cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp`
  produced matching build IDs. The PTY runner from
  `tui_mouse_scroll_recovery_e2e.rs` (source compared with cmp) passed
  the scroll, click, clear, resize and SIGCONT test with this pair.
  `python3 run.py old pair26f` and `python3 run.py final pair27` each
  passed 120/120 cases across 36, 48, 80 and 120 columns. Compared
  30 pairs of 80-column excerpts. Retained 392 PTY records including
  partial streams and narrow scroll positions.
- On temporary instrumented source copies, `aster_pager-audit audit_select27`
  passed before and after. Each stage dispatched 66 copies and 60 opens
  from painted coordinates. The OS sink was replaced with an in-memory
  payload check and simulated delivery. Direct selection left the reply
  and task outside the 18×10 viewport. `aster_pager-audit audit_nav27`
  used select_next and passed 144/144 visible actions including that
  size. The option remains disabled by default. For the 80-column copy
  icon, measured sRGB foreground/background contrast changed from
  1.63–2.11 to 4.86–11.28 across five RGB themes. Terminal colors vary.
- `cargo test --locked -p aster-pager --lib -- --test-threads=1`
  passed 10,588 with four ignored. The same binary passed four with
  `app::leader_cluster --ignored --test-threads=1`.
  `cargo clippy --locked -p <package> --all-targets --no-deps` completed
  for aster-pager and aster-markdown. Existing warnings include the
  sort in parse.rs, the Mermaid early return and earlier viewer code.
- `cargo fmt --all -- --check` and `cargo check --locked --workspace --all-targets`
  passed. The syn scan of 712 files matched round 26 as a multiset
  of 297 signatures. Of these 273 have unique historical path/name
  matches, 17 were captured in round 26 and one is an empty default.
  For the six same-name methods, captured 43 intermediate buffers
  from 201 passing file search and list pane tests. A direct fixture
  initially used an unboxed source and then a plain line handled by
  the caller. With a Markdown line, a comment and a prefilled Mermaid
  prefix, `aster_pager-audit audit_owners27` passed at six widths,
  yielding another 36 buffers. The prefix renderer clears cells and
  leaves the rest to the parent.
- `python3 report.py` re-read 1,767 additions against their cell records.
  Offline Chromium via `node qa.js`, `node sheets.js`, `node types.js`
  and `node compact.js` verified 13 tabs, 3,732 comparisons, 173 Markdown
  groups, 66 new routes and 33,971 record dimensions in 848 groups.
  No page errors or external requests. Reviewed the six implementation
  excerpts, the six theme comparisons and 18-column navigation crops.
  A pixel check confirmed the offline canvas now fills the unrecorded
  continuation of a wide character with the original background.
  Local HTTP and Downloads copies of aster-tui-review-27.html matched
  SHA256 477f7d7115851a7b5052d1bcbb6c7dda9312c0cdf0fa53163a241bdea721fc97.
  `git diff --check` passed.

### Explicitly not claimed

Signature mapping includes test code and excludes macros and indirect
renderers. Historical matches do not establish current visual acceptance.
Intermediate buffers are not full pages. The 18-column close control
remains faint in some themes. No exhaustive combination, spacing or click
coverage, real OS clipboard delivery, native Linux or Windows execution,
new formal proof, release or issue closure is claimed.

## Round 28 — Popup spacing, hit regions and plan actions

macOS arm64, Rust 1.97.1, macOS 26.5 SDK, workspace defaults.

- `cargo test --locked -p aster-pager --lib viewer_chrome_ -- --test-threads=1`
  initially failed three tests. At 36×16 the default vertical margins
  left only two rows. The message close glyph used RGB 88/88/88 on
  the dark background. File preview retained stale targets on shrink.
  The shared modal now reserves room for controls and up to three body
  rows before applying margins. Fullscreen picker titles leave one cell
  before and after the three-cell button. File titles truncate before
  controls. Visible title actions use secondary text and bold primary
  text on hover. Block and file targets are cleared on undersize.
- `aster_pager-audit audit_close28 --test-threads=1 --nocapture`
  on an instrumented source copy captured 1,098 baseline buffers and
  dispatched 312 events. An intermediate screenshot showed that the
  18×10 approval preview disappeared on enlargement despite the mode
  flag changing. Fullscreen now gives up its padding at the minimum size.
  A permanent test verifies visible text and the button on both sides
  of a round trip. Plan actions wrap onto additional rows when they fit,
  reserving at least two document rows.
- `aster_pager-audit audit_close28 audit_picker28 audit_plan28 --test-threads=1 --nocapture`
  passed three tests on the final instrumented copy. Its 1,998 buffers
  include full AgentView, picker, and standalone frame renders. Checked
  294 viewer operations, 72 modal close requests, 504 picker clicks
  (including each bracket) and 222 approval operations. The approval
  fixture used local test state and a memory-only clipboard. Checks
  covered focus, unmount, copy payload or fullscreen geometry as
  applicable. No real plan was submitted. The syn inventory on 712
  files added one direct Buffer signature, render_plan_footer, bringing
  the total to 298. The old per-round tables remain historical.
- `python3 report.py` re-read all 3,096 additions. Chromium offline
  `node qa.js`, `node review.js` and `node closeups.js` checked 13 tabs,
  3,822 comparisons, 37,067 record dimensions across 938 groups and
  all 630 new theme/state/size combinations. No page errors, external
  requests or horizontal overflow at 390 px. Inspected the 18- and
  36-column before/after crops, six-theme close and approval sheets and
  action hover crops. The HTTP and Downloads copies of
  aster-tui-review-28.html matched SHA256
  88c6bc6621e063d45f7ee8dc3ff5b22897a4d5e1047bb269b4b9e56419124b04.
- `cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp`
  produced matching build IDs. The PTY test binary built from
  tui_mouse_scroll_recovery_e2e.rs (compared with cmp) passed the
  scroll, click, clear, resize and SIGCONT test with this pair.
- `python3 check.py` found styled nonblank cells at each clicked position,
  a style change on hover, and bold close and fullscreen controls.
  `node overview.js` added comparison sheets for 26, 48, 80 and 120
  columns. Wide crops show the two edges side by side.
- Final `cargo test --locked -p aster-pager --lib -- --test-threads=1`
  passed 10,593 including five new cases, with four ignored.
  `app::leader_cluster --ignored --test-threads=1` passed four.
  `cargo fmt --all -- --check`, `cargo check --locked --workspace --all-targets`,
  `cargo clippy --locked -p aster-pager --all-targets --no-deps`
  and `git diff --check` passed. Existing warnings include picker
  keyboard handling outside the changed title and close paths.

### Explicitly not claimed

The 18×10 approval footer has no room for comment, copy or quit,
and 20×12 omits copy and quit. Pending-comment variants still need
review. The narrow picker filter overlaps the search hint. New cases
without a baseline are marked as such. No complete visual acceptance,
native clipboard, native Windows or Linux verification, formal proof,
release or issue closure is claimed.

## Round 29 — search and filter geometry

- macOS arm64, Rust 1.97.1, SDK 26.5, default features. Re-ran
  the round 26 syn scanner over 713 pager source files. The only
  addition to round 28 was PickerState::render_search_filter, for
  299 direct Buffer/Frame signatures. This measures inventory only.
- Ran the copied pager test binary with
  `audit_picker29 --test-threads=1 --nocapture` before and after.
  The original picker returned zero filter actions from 12,180 clicks.
  After separating the search viewport, all 10,680 visible filter
  cells across 1,260 cases dispatched FilterCycled. Widths changed,
  so these counts differ. The 252 other cases had no rendered picker.
- `python3 report.py` compared 5,544 additions against the source
  cell rows. Chromium `node qa.js` and `node review.js` checked the
  offline file, 13 tabs, 4,038 comparisons, 42,611 record dimensions
  in 1,154 groups and 1,512 picker combinations. Zero page errors,
  network requests or 390 px horizontal overflow. Inspected the 18,
  26 and 48 column comparison sheets across six themes. Long queries
  scroll before the filter and narrow source names use an ellipsis.
  The Downloads copy of aster-tui-review-29.html and HTTP response
  matched the target file byte for byte. SHA-256
  `0c9e6d3a777ea53b049b58fca926c8a18d11d30ca9abbac3db2b4f5eaa3fe1e6`.
- The first full run failed the existing grapheme caret assertion at
  width 12. Restored the standard search label at 12 without editing
  the assertion. Checked all 72 affected 26-column images in Chromium
  with `node check72.js`. The 12-column editor displays only the tail
  of longer queries. Hover text stays separate from the caret.
- A separate AgentView probe reproduced a Skills click returning
  unchanged All instead of Enabled. Rendering, keyboard and mouse now
  read the same active filter and use the existing cycle action.
  The instrumented binary with `audit_picker29 painted_skills_filter
  painted_session_filter picker_graphemes filter_and_query
  --test-threads=1 --nocapture` passed five tests. The two page-level
  tests inspect the painted f cell before sending the mouse event.
- `cargo test --locked -p aster-pager --lib -- --test-threads=1`
  passed 10,596. The four ignored leader cluster cases passed with
  `app::leader_cluster --ignored --test-threads=1`. The paired build
  `cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp`
  returned matching IDs ending in 7ae8ffa0f92c222adf1b600e6afe436bbfbd6097
  and aarch64-apple-darwin. The source-compared PTY runner
  `check-current --test-threads=1` passed one fullscreen scroll, click,
  clear, resize and SIGCONT case. Concurrent checkout changes occurred.
  Compared the seven modified Rust files to the capture inputs excluding
  the appended test harness. No differences.
- `cargo fmt --all -- --check`, `cargo clippy --locked -p aster-pager
  --all-targets --no-deps`, `cargo check --locked --workspace --all-targets`
  and `git diff --check` passed. Existing warnings include collapsible
  conditions in picker keyboard navigation at lines 2806 and 3089.

### Explicitly not claimed

This checks picker dispatch, two page-level actions and one PTY scenario.
It does not establish all-history reachability, remote session loading,
visual sign-off for every record, support for the 252 unrendered cases,
full approval footer coverage, native Linux or Windows verification,
formal verification, a release, or issue closure.

## Round 30 — compact picker and scroll position

- macOS arm64, Rust 1.97.1, macOS 26.5 SDK, default features.
  Replayed the copied pager's `audit_picker30 --test-threads=1 --nocapture`
  before and after. Matrix of 6 themes × 6 session sources × 6 states
  × 7 sizes from 18×10 to 120×40. The original picker drew no list in
  792 cases. Another 216 displayed the list without the close target.
  The matrix contains all 252 missing cases from round 29.
- Changed picker frame sizing, tab padding, close hit regions and resize
  cleanup. The first visual pass found that two 18-column source names
  both displayed as A… despite passing dispatch checks. Removed the
  redundant space before close. Inspected the resulting As… and All,
  and the six-theme sheets for the previously blank tabbed picker at
  18/20/26/36 columns and floating list at 18/20/26 columns.
- The final instrumented `audit_picker30 narrow_picker_keeps
  --test-threads=1 --nocapture` passed two tests. Every one of 1,512
  states exposed distinct controls. Checked 55,584 list, 37,368 search,
  12,168 filter, 4,536 close and 3,456 inactive-tab clicks against the
  picker action or search focus. These are component-level mouse events.
  The permutation count is separate from physical application pages.
- Reused the PTY startup, local fixture and SGR helpers from
  `crates/code/acp/tests/tui_mouse_scroll_recovery_e2e.rs` in temporary
  Rust probes. `history --test-threads=1 --nocapture` on the first pair
  missed soft-wrapped markers. Reassembled the visible marker text
  across wraps, waited for the follow pill to clear, and still found
  88→48 columns changed the visible markers from 81–95 to 36–41.
  With an explicit scroll to the tail after resize, the width-specific
  sweeps found all 95 markers in both directions at 88×34, 48×22 and
  120×40. This did not pass the resize-preservation check.
- `mid --test-threads=1 --nocapture` scrolled up 36 notches and
  resized 88→48→120→88. Before the scroll changes, marker 45 was
  lost at both intermediate sizes. The renderer stored a display-row
  offset within a logical line. Now it restores the byte position
  within the soft-wrapped text, retaining row offsets for padding.
  The intermediate pair kept marker 45 in view at all three sizes.
- The old layout treated manual landing and following as different
  modes. Preserve a positive manual bottom offset at the new maximum
  both before measurement and after settlement, retaining manual mode.
  A Clippy run rejected the initial slice and pair indexing in
  wrap_offsets. Switched to zipped iterators over the same cached rows.
- TLC 1.7.4 with `-workers 1` ran all eight frozen/existing Tui models.
  All queues emptied with no errors. TuiHistoryReflow checked 2,292
  distinct states of the previous fixed-height logical-line model.
  Kept the frozen model unchanged. The supplementary model next to
  this outcome enumerates arbitrary soft wrap positions within a
  six-byte logical line and old/new viewport heights one to three.
  Its first run exposed negative maximum offsets in the model for
  short content. Matched the implementation's saturating subtraction
  and reran all invariants. 71,424 generated, 47,616 distinct, zero
  queued, no errors. Reproduction from the repository root follows.

```sh
ev=docs/evidence/code/2026-12-18-tui-render-review
d=$(mktemp -d)
for model in specs/tla/Tui*.tla "$ev/WrappedHistory.tla"; do
  name=$(basename "$model" .tla)
  target/aster-formal-tools/temurin/Contents/Home/bin/java -XX:+UseParallelGC -Xmx1g -cp target/aster-formal-tools/tla2tools-1.7.4.jar tlc2.TLC -workers 1 -metadir "$d/$name" -config "${model%.tla}.cfg" "$model"
done
```

### Final verification

- `cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp`
  produced matching IDs
  `aster-cli-pair-v1:8c2d26c0a353ae1306ff7423911982b8d3398a62:aarch64-apple-darwin`.
  The source-compared `check-current --test-threads=1` passed its
  mouse, scroll, resize, clear and SIGCONT test. The same mid-paragraph
  probe passed. The previously failing resize probe passed without
  extra wheel events to recover the bottom. The first frame after
  narrowing shows marker 95 and SECOND-REPLY. All 95 markers appeared
  in both directions at all three sizes. Recorded 84, 223 and 47
  terminal screens per direction respectively (708 total). Twelve
  supplementary screens compare reading position and bottom before
  and after resize. These are not additional test passes.
- `cargo test --locked -p aster-pager --lib -- --test-threads=1`
  passed 10,599 tests. The four ignored cluster tests passed via
  `app::leader_cluster --ignored --test-threads=1`. Final
  `cargo fmt --all -- --check`, `git diff --check` and
  `cargo clippy --locked -p aster-pager --all-targets --no-deps`
  passed. Existing Clippy warnings include collapsible keyboard
  conditions in picker.rs. The macOS linker warned about compact
  unwind table size. The syn inventory on 713 files found the same
  299 direct drawing signatures as round 29.
- `cargo check --locked --workspace --all-targets` passed. The
  `python3 report.py` readback compared the 3,024 picker records
  and 720 PTY snapshots with the source cell arrays. Offline Chromium
  `node review.js`, `node verifywheel.js` and `node qa.js` exercised
  1,512 paired combinations, 720 history steps, image zoom, 13 tabs,
  4,254 comparisons and 45,635 gallery records across 1,370 groups.
  No browser errors, network requests or overflow at 390 px.
  Inspected the initial and final resize screens. HTTP and Downloads
  copies of aster-tui-review-30.html were byte-identical to target.
  SHA-256 `f49a4f3a026cd7d524a13d1e83202905a69b213121fd72e699fa36f93b053a2e`.

### Explicitly not claimed

The bounded model is not a proof of Rust, terminal emulators or all
Markdown layouts. The end-to-end fixture uses a local mock provider
and a two-turn transcript on macOS. No native Linux/Windows, real
remote provider, all-history or all-component sign-off. The narrow
approval footer, pending comments and remaining visual combinations
are outside this pass. Traces and generated test frames are evidence,
not a numerator for overall completion. No release or issue closure.

## Round 31 — Plan approval action layout

On macOS arm64, the previous viewer placed actions greedily until it
ran out of rows. With a pending comment it could skip the approve
label entirely. Measured 840 of 1,008 expected actions before editing.
Missing counts were 54 copy, 54 quit, 36 approve and 24 comment.
The viewer now tries whole label sets, preserving a divider and two
document rows. Plan overlays can use up to 18 columns before reserving
side padding. The comment hit rectangle includes the count and dot.

- Ran instrumented source copies with `python3 cap.py base` and
  `python3 cap.py after`, followed for each by
  `REVIEW_FRAMES=<stage>/img <stage>/aster_pager-audit audit_plan31 --test-threads=1 --nocapture`.
  Both tests passed. Default and pending-comment approval fixtures
  used fullscreen (0 or 1 comment) and popup (0 or 12 comments) at
  18×10, 20×12, 26×12, 36×16, 48×22, 80×30 and 120×40 across six themes.
  Tested 1,008/1,008 action centers after editing. Checked review
  dismissal, comment and prompt focus, copy payload and presence of
  fullscreen geometry. The permanent regression checks the fullscreen
  round trip, body and button geometry, and another test targets the
  trailing cell of the comment button.
- The syn scan of 713 files matched all 299 signatures in round 30.
  `python3 report.py` read back 4,032 added records against captured
  cells. Offline Chromium `node review.js`, `node detail.js`,
  `node qa.js` and `node verifywheel.js` exercised 2,184 approval
  selections, 13 tabs, 4,278 comparisons, 49,667 record dimensions,
  1,394 groups and 720 archived history steps. No browser errors,
  external requests or 390 px overflow. Visually compared the four
  states at 18/20/26/36/48 columns on AsterNight and hover details at
  18/80/120 columns on six themes. The 18-column footer prioritizes
  action visibility over side padding. HTTP and Downloads copies of
  aster-tui-review-31.html compared equal to the generated file.
  SHA-256 `14de960a8cd36e103012d44b8e96965c18f3dad62c2f0910771fd6d804b33d1c`.
- `cargo fmt --all -- --check` and `git diff --check` passed.
  `cargo test --locked -p aster-pager --lib -- --test-threads=1`
  passed 10,600 with four ignored. The same test executable passed
  4/4 with `app::leader_cluster --ignored --test-threads=1` and
  2/2 with `plan_comment_count_is_part viewer_chrome_plan_actions --test-threads=1`.
- `cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp`
  produced matching BUILD_ID values. Verified the PTY harness source
  against crates/code/acp/tests/tui_mouse_scroll_recovery_e2e.rs
  with cmp. `ASTER_TUI_BIN=<pair>/aster ASTER_ACP_BIN=<pair>/aster-acp check-current --test-threads=1`
  passed 1/1 for mouse, scroll, clear, resize and SIGCONT recovery.
- `cargo clippy --locked -p aster-pager --all-targets --no-deps` and
  `cargo check --locked --workspace --all-targets` passed. Existing
  warnings include picker.rs keyboard conditions. Clippy did not flag
  the two changed files in this round.

### Explicitly not claimed

No general completion percentage follows from these checks. The matrix
does not cross every comment count with both modes. It does not exercise
every cell, an active edit with unsaved text, the casual plan flow,
system clipboard or a real approval service. The quantity badge keeps
its accent when the rest of the button is highlighted. Very narrow
viewports can fall back to keys alone. No new formal proof, verification
on native Windows/Linux, release or issue closure in this round.

## Round 32 — Comment drafts in plan approval and preview

On macOS arm64, the review and casual plan viewers exposed their
normal footer while a line comment owned the composer. Re-entering
the editor replaced the draft. Clicking the divider in approval
restored the previous prompt and dropped the draft. A click on a
review action could leave editing or submit review state. Reproduced
through AgentView input after drawing the actual buttons. Of 2,520
baseline probes, 1,512 did not keep the draft in edit mode. This
includes deliberate clicks on exit and submit, so it is not a count
of accidental data-loss incidents.

- Changed the editing footer to save, cancel and copy. It uses the
  comment handlers and hides the casual close control while editing.
  Kept the fullscreen control. Comment count and dot now follow
  the comment button hover background or reverse video. A scrollbar
  press can still clear a provisional empty selection when the
  release was lost. A second drag keeps the text, and an existing
  comment edit keeps its identity.
- The first temporary edit probe did not wait for stable-ID selection
  to resolve. Redrew after select_by_id before entering the editor.
  Ran `python3 cap.py <stage>` and
  `REVIEW_FRAMES=<stage>/img <stage>/aster_pager-audit audit_draft32 --test-threads=1 --nocapture`
  on source copies. Tested approval and ordinary plan preview, popup
  and fullscreen, new and edited comments, all six themes and seven
  sizes from 18×10 to 120×40. The first short-prompt pass succeeded
  for 2,016 actions but missed two failures caught by the regular
  pager suite (10,599 passed, two failed and four ignored). The lost
  release case left a provisional range behind. The new regression
  used a longer restored prompt and lost the entire plan window.
- Reproduced the latter at 18×10 with the prompt "original notes".
  The casual preview had six rows available, one below the viewer
  minimum. In 48 of 672 save/cancel checks the text was restored but
  the plan was absent. Preserve the viewer minimum where possible by
  shrinking the textarea viewport, keeping at least one prompt row.
  Kept both regression assertions.
- Re-ran `audit_draft32` and `audit_draft32long` on the final copy,
  two passing tests. All 2,016 short-prompt probes passed, covering
  clicks on the rightmost cell of save, cancel, copy and fullscreen,
  and clicks in the body and on its divider. All 672 longer prompt
  probes restored the original text and the comment target. The
  memory-only clipboard received plan content; saved and canceled
  comment counts and text matched expectations. The same five focused
  tests passed in the copy and the normal pager test executable with
  `plan_draft_footer gutter_drag_while_commenting scrollbar_gesture_drops_stale plan_comment_count_is_part viewer_chrome_plan_actions --test-threads=1`.
  The syn inventory still matched round 31 at 713 files and 299 direct
  drawing signatures.
- TLC checked the unchanged TuiMouseTargets model (64,800 distinct)
  and PlanViewport (104,544 distinct). No errors, no states queued.
  PlanViewport enumerates fixed bottom rows 0–5, heights 8–24,
  prompt requests up to half the height, inner widths 8–40, and
  the final compact key sets. It checks that prompt clamping does
  not sacrifice a fitting plan, that all fallback keys fit and that
  two document rows remain. Reproduction from the repository root
  uses the same TLC tools as round 30.

```sh
ev=docs/evidence/code/2026-12-18-tui-render-review
d=$(mktemp -d)
for model in specs/tla/TuiMouseTargets.tla "$ev/PlanViewport.tla"; do
  name=$(basename "$model" .tla)
  target/aster-formal-tools/temurin/Contents/Home/bin/java -XX:+UseParallelGC -Xmx512m -cp target/aster-formal-tools/tla2tools-1.7.4.jar tlc2.TLC -workers 1 -metadir "$d/$name" -config "${model%.tla}.cfg" "$model"
done
```

- `python3 report.py` re-read 11,088 additions against the captured
  source cells. Chromium `node review.js` checked 6,720 selections,
  9,744 main captures and four long-prompt panels for each scenario.
  Inspected before/after 18, 20 and 26 column sheets, the six-theme
  hover sheets at 18 and 48 columns and save/cancel comparisons at
  18 columns. `node verifywheel.js` replayed 720 archived PTY steps.
  HTTP and Downloads copies matched target/aster-tui-review-32.html.
  SHA-256 `f3a667f7b12b2bfc9d2394ff27d062aeb5a43be79f72a87cdfe0157c926a81b1`.
- `node qa.js` checked 60,755 dimensions in 1,490 groups,
  4,374 comparisons, 13 tabs and 390 px layout. No horizontal
  overflow, missing records, network requests or browser errors.
- `cargo test --locked -p aster-pager --lib -- --test-threads=1`
  passed 10,601 with four ignored. The same executable passed 4/4
  with `app::leader_cluster --ignored --test-threads=1`.
  `cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp`
  produced a matching pair. Verified the compiled test's source
  against crates/code/acp/tests/tui_mouse_scroll_recovery_e2e.rs via
  cmp. `ASTER_TUI_BIN=<pair>/aster ASTER_ACP_BIN=<pair>/aster-acp check-current --test-threads=1`
  passed 1/1 for mouse, scroll, clear, resize and SIGCONT recovery.
- `cargo fmt --all -- --check`, `git diff --check` and
  `cargo clippy --locked -p aster-pager --all-targets --no-deps`
  passed. The two pre-existing viewer.rs warnings at 41 and 53 concern
  canonicalize on Windows. They are outside the mouse changes.
  `cargo check --locked --workspace --all-targets` passed.

### Explicitly not claimed

The geometry model is bounded. It does not prove Rust dispatch,
terminal font widths, or layouts with changing status rows. Click
fixtures use an in-memory clipboard and local approval state. The
PTY scenario does not exercise live approval or submission. No
exhaustive coverage of rich drafts, slash completion, all keyboard
paths, very small windows, Markdown combinations, native Windows or
Linux. No claim that every archived image has been inspected by eye.
No publication or issue closure.

## Round 33 — Markdown list boundaries and escaped parentheses

macOS arm64, Rust 1.97.1, macOS 26.5 SDK. The renderer searched
the whole list item for a delimiter. A later "A. B" could swallow
the initial numbered formula. Restricted recognition to the leading
token in an already parsed item. Preserved unmatched Markdown escapes
and stopped an inline formula at a blank paragraph or sibling list
item, including quoted siblings. Kept indented subtraction and
checked incremental punctuation. Focused regressions failed before
the changes and passed afterwards.

- `cargo test --locked -p aster-markdown` passed 525, two ignored
  doctests. `cargo clippy --locked -p aster-markdown --all-targets --no-deps`
  completed with existing question-mark and sort warnings.
- Temporary Rust audit of the 241 Markdown sources in the report
  recorded 275 nested parser paths plus four table alignments.
  All 11,152 split checks and 964 character-at-a-time versus whole
  input comparisons agreed at 36, 48, 80 and 120 columns (default
  style, no syntax highlighter for the comparisons).
- `python3 run.py <stage> <pair>` and supplementary runs used the
  paired binaries and local provider in real PTYs. The original
  capture driver mistook static IDs 350–355 for streamed ID 35.
  Corrected the driver to compare the full ID, then reran those six
  unchanged inputs at all widths on both versions. Only passing
  sessions were admitted. 272 per version, 544 total. The separate
  mouse, wheel, resize, clear and SIGCONT PTY regression passed 1/1.
- Pager library tests via `cargo test --locked -p aster-pager --lib -- --test-threads=1`
  passed 10,601 with four ignored. The same binary passed 4/4 with
  `app::leader_cluster --ignored --test-threads=1`.
- `python3 report.py` reopened 920 new records and matched the
  terminal rows to the original files. `node review.js` on the local
  HTML checked 460 pairs, 241 source jumps, path search and zoom.
  `node verifywheel.js` checked 720 archived records. Download and
  loopback copies matched target/aster-tui-review-33.html, SHA256
  dcb505a7f175084faeabfc5254c1b1482504320aa499d239fdfc662cdc2df16b.
  Reviewed the narrow completed-response body crops on seven sheets,
  68 pairs. Case 314 wraps a URL to the bullet column. Case 318
  has uneven quoted continuation indentation. These remain open.

### Explicitly not claimed

No all-width visual sign-off on the 460 pairs. The 1,558 groups
and 61,675 records include historical runs and regression fixtures.
They do not give a denominator for all component states or clicks.
No new formal proof, remote provider, native Windows or Linux run,
release or issue closure.

## Round 34 — List indentation, quoted continuations and wrapped URL targets

macOS arm64, Rust 1.97.1, SDK 26.5. The previous round's workspace
check, fmt and pager Clippy finished successfully. The round 33 browser
pass checked dimensions and row references for 61,675 records.

Reproduced cases 314 and 318 from round 33. Continued list text
could land two columns left of the numbered body. A wrapped URL
could start at the bullet instead of the label. Failure-first tests
were list_continuations_align_with_body_without_changing_source and
list_wrap_keeps_labels_and_copy_columns. The parser now fills missing
indentation on existing soft and hard line prefixes and restores
the parent marker after nested items. Raw mode is unchanged. Pretty
wrapping uses styled marker spans, keeps the quote rails and reserves
two body columns before applying an indent. Selection and hyperlinks
exclude the newly drawn continuation prefix.

The two existing top-level URL tests expected continuation at column 3
(the bullet). First rerun showed column 5. Changed both expected
positions to the body column and checked the actual cells in each
clickable fragment reconstruct the complete URL. Added numbered,
task and quoted variants. Kept viewport, shared ID and width checks.

- `cargo test --locked -p aster-markdown` passed 526, two ignored
  doctests. The temporary round 33 audit on all 262 Markdown inputs
  recorded 283 nested paths and four alignments. No mismatches in
  11,974 delimiter split checks or 1,048 streamed versus complete
  comparisons at 36/48/80/120 columns.
- `cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp`
  produced matching BUILD_ID values ending in
  5de812b50eec356983590d5334eea76db26fdbe9:aarch64-apple-darwin.
  The separate PTY mouse, wheel, clear, resize and SIGCONT test passed.
- `python3 run.py <stage> <pair>` used the same 21 local-provider
  scenarios for 84 real PTY runs each on baseline, intermediate
  and final builds. The intermediate pass still showed an unindented
  second wrap of a quote in 406 and an orphan closing parenthesis
  in 412. Kept existing indentation when wrapping source continuations
  and moved the final path component with its closing parenthesis.
  `python3 align.py old final checked` found 82, 4 and 0 issues
  respectively in 84 targeted position comparisons plus two closing
  punctuation checks per build. These counts include scrolled states.
- The first renderer fixture incorrectly assumed the default Unicode
  word separator would split only at the slash. It already permits
  a break between ideographs. Checked its actual break independently
  and added a forced hard split with the ASCII-space separator.
  `cargo test --locked -p aster-pager-render --lib -- --test-threads=1`
  then passed 1,227. The pager filter `markdown_indent_tests overlay_
  quote_bar wrapping --test-threads=1` passed 211.
- `cargo test --locked -p aster-pager --lib -- --test-threads=1`
  first passed 10,604 with four ignored and failed
  timeout_kills_the_whole_process_group. Its marker appeared after
  the timeout. It passed 1/1 in isolation with the same binary.
  No timeout or process-group code was changed.
- `cargo check --locked --workspace --all-targets` and
  `cargo clippy --locked -p <crate> --all-targets --no-deps`
  succeeded for aster-markdown, aster-pager-render and aster-pager
  (Clippy scoped per crate). Existing warnings include mermaid.rs,
  parse.rs sorting, prompt_images.rs, and pager views. None cited
  changed expressions. The macOS linker warned about compact unwind
  size. No claim of a warning-free build.
- `python3 staged.py` reconstructed all 260 new paired screenshots
  from the original PTY rows and independently verified 72 pending
  captures. Reviewed all 130 body pairs using 22 sheets at 36, 48,
  80 and 120 columns. Tab spacing in 304 and deliberate additional
  spaces in 411 are preserved. Revisited round 33 via `node archive.js`
  and inspected 137 distinct before/after body crops for the 460
  pairs, grouping within an input by terminal cell position, symbol
  and style after excluding timestamps and trailing background.
- Found two further open issues. At 48 columns, 351 splits short
  table headers into nearly single-letter continuations. In 352
  the code padding precedes the quote rail, moving it right by two.
  Reproduced on this build with `python3 run.py old pair34verified`
  in the next fixture set (48/48 PTYs). The 12 inputs have their
  own pending panel. They do not count as accepted fixes.
- The final pager binary passed 10,605 tests with four ignored
  using `--test-threads=1`, including the status-line case.
  The same binary passed 4/4 using
  `app::leader_cluster --ignored --test-threads=1`.
  `cargo fmt --all -- --check` and `git diff --check` passed.
- Offline Chromium `node recheck.js` and `node qa.js` verified
  all 130 pairs, 262 source jumps, all 72 pending views and
  zoom. Re-drew 61,935 archived records with no missing rows or
  dimension errors. Downloads, target and loopback copies of
  aster-tui-review-34.html matched SHA256
  54e82c82562e0c96bcd1ff946fa7108cd882dd89eb95461ea01db56ac84434ef.

### Explicitly not claimed

Body comparisons do not review every surrounding widget. Short inputs
can have identical before/after scroll states. The two open items
above, every combination of components and actions, all Markdown,
other operating systems and terminal fonts, live providers, a proof
of the changed Rust, release and issue closure remain unclaimed.

## Round 35 — Four-column headings and code inside quotes

macOS arm64, Rust 1.97.1, SDK 26.5, default package features. Reused
the twelve pending inputs from round 34 plus 511 (indented quote with
a long command and a literal vertical bar). At 48 columns case 351
split all four English headings. In 352 the code rail moved two cells
and disappeared on the padding rows. The first regression run exposed
table padding copied after a literal bar. The second exposed a mismatch
between the original rail style and the style with a card background.

The grid now trades side padding for intact headings when they fit.
Code wrapping uses the styled quote prefix and skips table detection.
Padding rows carry the rail and exclude it from selection. The tests
check compact and padded grids, Chinese link columns, literal bars,
nested and indented rails and exact selected text.

- Ran cargo test --locked -p aster-markdown (527 passed, two ignored
  doctests), cargo test --locked -p aster-pager-render --lib (1,227),
  and cargo test --locked -p aster-pager --lib -- --test-threads=1
  (10,606, four ignored). The same test binary passed all four with
  app::leader_cluster --ignored --test-threads=1.
- cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp
  yielded matching aster-cli-pair-v1:a8e05ea024cd85315828a844942f26215c689863:aarch64-apple-darwin.
  The unchanged tui_mouse_scroll_recovery_e2e driver passed 1/1 with
  ASTER_TUI_BIN and ASTER_ACP_BIN pointing at that pair.
- Temporary PTY driver python3 run.py fixed pair35fixed passed 52/52
  against a local provider at 36x16, 48x22, 80x30 and 120x40. Baseline
  pair34verified passed 48 plus 4. python3 rails.py found misplaced or
  missing rails on 158/158 visible quoted code background rows before
  the change and 0/160 afterwards, including both scroll positions.
- bash audit.sh on 275 inputs covered 285 distinct nested paths and four
  alignments. No mismatch in 12,863 delimiter splits or 1,100 character
  stream versus batch comparisons of lines and link metadata.
- python3 report.py checked 156 screenshots against original PTY rows.
  Reviewed 78 before/after body pairs on 12 sheets. node review.js and
  node qa.js in offline Chromium checked the 78 pairs, 275 source
  jumps, zoom, 13 tabs and all 62,091 archived record dimensions and
  row references. Downloads, target and loopback copies of
  aster-tui-review-35.html matched SHA256
  4a7ac90358f1fda7af23d24559b6741788f04a117df05a5d727101f34b4e490c.

- cargo fmt --all -- --check, git diff --check and
  cargo check --locked --workspace --all-targets passed.
  cargo clippy --locked -p PACKAGE --all-targets --no-deps passed
  for aster-markdown, aster-pager-render and aster-pager. No warning
  identified in the changed expressions. Existing compiler warnings
  and the macOS linker compact unwind warning remain.

### Explicitly not claimed

36-column cases 507, 509 and 510 still stack English letters in narrow
cells. At 48 columns 510 still isolates the last letter of confirmation.
Check the fallback against the six-column border and token preservation
contract before changing the allocation. Body crops exclude surrounding
chrome and stop at column 80 on wide terminals. No exhaustive visual
or interaction coverage, native Linux or Windows run, proof of the
changed Rust, live provider run, release or issue closure is claimed.

## Round 36 — Narrow table fallback, text wrapping and source lookup

On macOS arm64 (Rust 1.97.1, SDK 26.5, default package features),
used the round 35 CLI pair for the previous behavior. At 36 columns
507, 509 and 510 read vertically. At 48 columns 510 ended in an
isolated n. The first two new tests failed on these inputs. A first
attempt broke the six-column border contract at width 30. Retained
that test unchanged. The new rule uses labelled fields when even a
compact heading row cannot fit and the average space per column is
under five terminal cells, counting gutters and divider. Otherwise
compact columns try to share one or two heading rows before allocating
remaining width to long values. Single-character numeric tables retain
their grid.

The cell word separator now uses grapheme boundaries. A trailing
single grapheme from a hard split can share the preceding fragment
without crossing a word boundary. Case 525 revealed another bug after
the initial fixes. A six-cell joined emoji plus text wrapped to two
rows even when the whole value fit. The new link regression returned
two fragments before the fix. Single-line values fitting their
display budget now bypass textwrap. The same test checks an explicit
HTML line break.

- cargo test --locked -p aster-markdown passed 531 with two ignored
  doctests. cargo test --locked -p aster-pager-render --lib passed 1,227.
- cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp
  produced paired aster-cli-pair-v1:9f56d601b566814977b7fb89cd3cfd420293f422:aarch64-apple-darwin.
  The unchanged tui_mouse_scroll_recovery_e2e driver passed 1/1 with
  ASTER_TUI_BIN and ASTER_ACP_BIN pinned to that build.
- Temporary provider PTY driver python3 run.py old pair35fixed and
  python3 run.py updated pair36final passed 52/52 each. Four sizes
  (36x16, 48x22, 80x30 and 120x40), with wheel captures at 36 and
  48, give 78 pairs. Five inputs revisit the previous set and eight
  are new. python3 checkfinal.py checked field order and labels,
  quoted rows, underlined links, word balancing and header height.
- The Rust syn inventory scanned 714 files in aster-pager/src.
  Its 299 distinct (file, owner, name, buffer type) entries match
  round 32. The report connects 214 first-pass captures, 59 later
  captures, six disambiguated methods, 17 intermediate buffer probes,
  two parent views and one empty default implementation. These are
  historical evidence categories. There is no visual pass count
  inferred from the number of Rust signatures.
- bash audit.sh on 288 archived Markdown groups including repeat
  inputs found 294 nested paths, four alignments, 13,978 delimiter
  split comparisons and 1,152 streamed versus batch comparisons of
  lines and link metadata with no mismatches.
- Inspected the 78 body pairs across 12 sheets. After the final
  emoji fix, compared table rows by symbol, column and style, omitting
  the gray timestamp and scroll markers. Reopened the changed body
  crops for 351 and 525 and all four before/after Ratatui captures
  for 525. In 507, 509 and 510 the 36-column render now shows each
  field horizontally. In 510 and 524 the 48-column word splits into
  confir and mation. At width 48 the six-column header occupies two
  rows rather than six. Long values still require multiple lines.
- A separate raw PTY recording for 525 at each size contained the
  complete joined emoji. The VT100 screen parser separates the rocket
  from the person. Following text can overwrite the second symbol.
  Preserved those original screenshots, including their limitation.
  The offline report adds the actual Rust Buffer rendered from the
  Markdown output at budgets 19, 31, 63 and 103 before and after
  the final fix. These isolated component images show the joined glyph
  and the adjacent Chinese text on one line at all four widths.
- python3 final.py verified 156 PTY and eight component screenshots
  against the source rows. Offline Chromium node final.js, routes.js
  and qa.js checked 78 pair selectors, 288 source jumps, all eight
  buffer zooms, signature filtering and 298 clickable evidence links,
  13 tabs and 62,247 archived frame references and dimensions.
  The Downloads, target and loopback copies of aster-tui-review-36.html
  matched SHA256
  fc8cc0dc6ab3d3ad9a97ddbe8c16ccf002a3e4dc5abf177eb5b697918cdb236b.
- cargo test --locked -p aster-pager --lib -- --test-threads=1 passed
  10,606 with four ignored. The same executable passed 4/4 with
  app::leader_cluster --ignored --test-threads=1. cargo fmt --all
  -- --check, git diff --check and cargo check --locked --workspace
  --all-targets passed. cargo clippy --locked -p aster-markdown
  --all-targets --no-deps passed. The suggestions in mermaid.rs and
  the unchanged sort_by expression in parse.rs predate this diff.
  The linker compact unwind warning remains.

### Explicitly not claimed

The 298 click checks exercise report navigation only. The six overloads
are indexed by implementation type, but neither this nor the historical
screenshots verify all current component states, compositions, product
buttons or margins. No claim of native terminal font behavior for 525,
native Linux or Windows tests, live providers, a formal proof of the
changed code, release or issue closure.

## Round 37 — Queue row padding and action targets

On macOS arm64, Rust 1.97.1, SDK 26.5, default features, the previous
queue painted adjacent labels over a full-width message. A click one
cell left of edit hit the closing bracket of Send now. The empty queue
still returned row 42 for an old action coordinate. Both regression
tests failed before the fix with cargo test --locked -p aster-pager
--lib -- action_gutters_are_blank empty_queue_drops_last.

Reserve whole labels in cancel, send, edit priority order. Use spare
cells for a blank message boundary and then for separate labels.
Paint the spaces to hide the text below them. The compact exact-fit
test still requires all three actions. Discard stale targets and
hover state when syncing an empty queue.

- cargo test --locked -p aster-pager --lib -- views::queue_pane
  passed 41. The width regression covers 38 through 120 with and
  without Send now, including every button cell and preceding gap.
  The resulting lib executable with --test-threads=1 passed 10,608
  with four ignored. Running app::leader_cluster --ignored
  --test-threads=1 separately passed 4/4.
- cargo fmt --all -- --check, cargo check --locked --workspace
  --all-targets, git diff --check and cargo clippy --locked
  -p aster-pager --all-targets --no-deps passed. No Clippy diagnostics
  on the two queue files. Unrelated warnings include holding a lock
  across await in headless/missing_sidecar_tests.rs and future
  incompatibility warnings for block and proc-macro-error2.
- cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp
  produced matching aster-cli-pair-v1:b55ba12d0cb1773cfb9e669fc498fa8829de87ef:aarch64-apple-darwin
  IDs. The unchanged tui_mouse_scroll_recovery_e2e driver pinned to
  that pair passed 1/1.
- Temporary PTY fixture python3 run.py old pair36final and fixed
  pair37fixed used the same synthetic stream, three queued prompts,
  four dimensions and nine click paths. The first fixed run completed
  22/36. All 14 failures timed out waiting for START before interaction.
  Retrying those cases unchanged passed 14/14. python3 verify.py
  validated both versions against bracket coordinates and resulting
  rows. On all four sizes the cell left of edit now preserves all
  three prompts. This relative probe moves with the button.
- python3 report.py reopened 360 PTY snapshots. Offline Chromium
  review.js checked 180 pair selections and zoom. Inspected hover
  and post-click crops for all 36 paths side by side on four sheets.
  routes.js checked 298 evidence links. qa.js exercised 13 tabs,
  4,498 comparisons and 62,607 frame references. Downloads, target
  and localhost copies of aster-tui-review-37.html matched SHA256
  2c20189a8472da9d6042e0ae58c7c3f1df60cba9af450c585af37f861c2b3dec.

### Explicitly not claimed

At 36 columns the active row retains only AA before its buttons.
At 80 and 120 columns the overlaid actions still clip ASCII text
without an ellipsis. Follow up by budgeting the action area before
truncating the styled message. No claim of full visual acceptance,
all interaction states, live providers, native Linux or Windows tests,
formal verification, release or issue closure.

## Round 38 — Queue preview widths, multiline hints and resizing

On macOS arm64 with Rust 1.97.1, SDK 26.5 and default features, the
previous active queue row at 36 columns showed AA without an ellipsis.
On wider rows the overlaid labels hid both the truncation marker and
the additional line count. At a zero-cell budget the styled preview
still produced a ten-cell suffix. Both new tests failed with cargo
test --locked -p aster-pager --lib -- queue_reserves_text narrow_queue_never.

Use the no-wrap layout to resolve the target before rebuilding previews.
Bind actions to the reserved cells, use the remaining columns for
the row's own prefix and styled message, and paint at those same
rectangles. Use one cell inside the default left border. A multiline
count needs room for a four-cell preview and the optional bash prefix.
The underlying text remains available for editing and copying.

- cargo test --locked -p aster-pager --lib -- views::queue_pane passed
  43. The resulting lib executable with --test-threads=1 passed 10,610
  with four ignored. Running app::leader_cluster --ignored
  --test-threads=1 separately passed 4/4.
- cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp
  produced matching aster-cli-pair-v1:39ae9dd33b2314ad57fbbfc64e3460619913e08a:aarch64-apple-darwin
  IDs. The unchanged tui_mouse_scroll_recovery_e2e driver against this
  pair passed 1/1. Rust syn scan of all 714 pager source files matched
  all 299 distinct signatures in the round 36 inventory.
- Temporary PTY fixture python3 run.py old pair37fixed and fixed
  pair38fixed ran the same four widths with long ASCII, long Chinese,
  two Chinese characters and three lines of pasted text. The first
  runs finished 12/16 and 15/16. All five failures timed out waiting
  for START before queue actions and passed unchanged on retry.
  python3 check.py verified 112 current snapshots, including hover
  restoration, shrinking or growing, restoring the original size and
  opening the editor for the first queued prompt.
- Inspected all 112 before/after queue crops across four sheets.
  In the 48-column multiline prompt the active row now reads
  AA … (+2 lines) before Send now. At 36 columns the short 验证
  preview shows 验… and restores both characters when the actions
  move to the next row. At 80 and 120 columns the long ASCII
  messages have an ellipsis before the gap.
- python3 report.py verified 224 snapshots against original rows
  after reloading the HTML. Offline Chromium review.js verified
  112 pair selections and zoom. routes.js checked all 298 links.
  qa.js checked 13 tabs, 4,502 comparison selections and 62,831
  frame references and dimensions. Downloads, target and localhost
  copies of aster-tui-review-38.html matched SHA256
  3823a85cb215f9c976e27feb65c2e7781eb9e249d0ad0319182d8eb4b40104cf.
- cargo clippy --locked -p aster-pager --all-targets --no-deps passed
  without findings on the two queue files. Warnings elsewhere
  include await_holding_lock in headless/missing_sidecar_tests.rs.
  cargo fmt --all -- --check failed only on unrelated edits to
  crates/code/acp/src/document_read_tests.rs at 807, 814 and 819.
  Left those changes intact. rustfmt --edition 2024 --check --config
  skip_children=true on both queue files and git diff --check passed.
- cargo check --locked --workspace --all-targets passed.
  Replayed round 37 click probes against pair38fixed. Of 36 cases,
  22 completed on first run. The 14 remaining cases all timed out
  before START on the first retry, then seven completed on the next
  run. At concurrency two, five of seven completed. The last two
  passed serially. The provider, timeouts, binary and checks remained
  fixed. verify.py confirmed all 36 final targets and outcomes.

### Explicitly not claimed

No claim of consistent startup latency. At 36 columns the full button
set leaves just three preview cells. During editing a tall composer
can reduce the queue viewport to one row. These 112 pairs do not
verify every layout, component combination, native terminal or button.
No claim of formal verification, release, issue closure, native Windows
or Linux execution or live provider testing.

## Round 39 — Filter spacing and plan footer controls

On macOS arm64 with Rust 1.97.1 and the macOS 26.5 SDK, the source
scan across 714 Rust files still found 299 render signatures. Independent
records for PickerState::render_search_filter and render_plan_footer
bring cumulative direct evidence to 281. Another 17 entries have
intermediate buffer evidence and one has an empty default implementation.

A resize test reproduced an invisible Chinese query at eight columns.
The filtered prompt now contracts when the query and cursor need room.
A lone truncation mark gives way to query text. An initial unconditional
short prompt broke the wide focused session picker and was corrected.
In Terminal, 16 visible filter cases lacked a hover change. The reverse
style now includes the internal space before f. A separate one-cell gap
between search and filter stays inert. The plan footer was unchanged.

- python3 cap.py end and the two audit_direct39 probes captured the
  real renderers in a temporary instrumented source copy. python3
  validate.py end compared 2,250 picker pairs (1,375 changed) and 4,176
  unchanged plan states, including geometry and hover checks.
  python3 endhover.py found 92 visible changes and 33 absent controls
  with no change per theme across six themes.
- Two audit_click39 probes and python3 events.py endclick checked
  113,112 character cells in 6,552 picker ranges, 1,512 inert gaps
  and 2,016 plan approval edge clicks. Copy used an isolated receiver.
  The capture and report scripts were temporary local audit tools.
- python3 publish.py reloaded the offline HTML and compared 6,426
  cases, 8,676 image references and 10,080 event records to source.
  Node scripts endorse.js, routes.js and qa.js exercised the local file,
  including all 298 linked signatures, 13 tabs and 4,502 comparisons.
  Inspected before/after search sheets, six-theme samples and the 144
  idle AsterNight plan sizes and modes. The plan buffers matched the
  earlier inspected set. The Downloads copy and loopback response
  matched target/aster-tui-review-39c.html byte for byte, SHA256
  d6fc9e2cbeb742e6e201673a73349f190146d8c8dd39fc62f3691f0c39c015d8.
- cargo test --locked -p aster-pager --lib -- views::picker::
  views::session_picker_surface focused_search_is_marked passed 47.
  cargo fmt --all -- --check and targeted rustfmt passed.
- Reused the resulting pager test binary with --test-threads=1.
  10,612 passed and four ignored leader_cluster tests passed separately
  with app::leader_cluster --ignored --test-threads=1.
- cargo clippy --locked -p aster-pager --all-targets --no-deps and
  cargo check --locked --workspace --all-targets exited zero. Existing
  collapsible conditions in picker.rs at 2840 and 3123 remain outside
  the edit. Workspace warnings include block and proc-macro-error2
  future incompatibilities.
- cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp
  succeeded. Both --build-id results matched. With ASTER_TUI_BIN and
  ASTER_ACP_BIN pinned to that pair, check-current --test-threads=1
  passed the unchanged tui_mouse_scroll_recovery_e2e test (1/1).

### Explicitly not claimed

At 11 to 12 columns a returning filter label reduces the visible Chinese
query from two characters to one. At eight columns quit can occupy its
own line. A large pending count can reduce to a plus sign. Save and cancel
in writing mode have hover and layout evidence only in this round.
The audit does not establish human review of every state, full history
reachability in every terminal, exhaustive interaction or combination
coverage, native Linux or Windows behavior, live provider behavior,
formal verification, release or issue closure.
