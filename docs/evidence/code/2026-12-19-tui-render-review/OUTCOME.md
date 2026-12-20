# Aster TUI rendering checks, 19 December 2026

## Round 40 — Search text under resize

Host: macOS arm64, Rust 1.97.1, macOS 26.5 SDK. The sibling test
uses real picker rendering and checks the suffix as the row grows
from 8 through 48 columns. The first attempt varied the filter hit
area with the query and displaced the caret inside a grapheme test.
Two of 48 targeted tests caught those regressions. The final change
contracts the prompt in the existing viewport and keeps the previous
filter geometry. The shortest prompt at six available cells has no
space after the slash.

- python3 checkwidth.py base and python3 checkwidth.py end compared
  660 transitions across six themes. Lost visible query text fell
  from 24 cases to zero with the caret at the end.
- python3 cap.py end, two audit_direct39 and two audit_click39 tests
  on temporary source copies exercised the real renderer and handlers.
  python3 validate.py end compared 2,250 picker pairs (558 changed)
  and 4,176 identical plan states. python3 endhover.py verified 92
  visible and 33 absent filter cases per theme. python3 events.py
  endclick checked 113,112 cells across 6,552 control ranges, 1,512
  inert gaps and 2,016 approval action edge clicks. Copy was isolated.
- python3 publish.py reopened 11,700 image references and 10,080
  event records. node endorse.js, routes.js and qa.js exercised the
  standalone file after fixing missing metadata on the new parent
  records. All 1,512 parent pairs and 8,676 other new images opened.
  Rechecked 298 source routes, 13 tabs and 62,831 older image references.
  Inspected search and popup/floating comparison sheets. Parent baselines
  are round 30 and include changes through round 40. Search row
  baselines are round 39. The Downloads copy and HTTP response matched
  target/aster-tui-review-40.html, SHA256
  d20c0f32e8ca974d0821a8d842fabda46da0f00733e6e1410f7809625e69ec1c.
- cargo test --locked -p aster-pager --lib -- views::picker::
  views::session_picker_surface focused_search_is_marked passed 48.
  The resulting test binary with --test-threads=1 passed 10,613,
  and app::leader_cluster --ignored --test-threads=1 passed four.
- cargo fmt --all -- --check, cargo clippy --locked -p aster-pager
  --all-targets --no-deps and cargo check --locked --workspace
  --all-targets passed. Existing warnings include two collapsible
  conditions in picker.rs outside these edits.
- cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp
  passed. The --build-id values matched. With ASTER_TUI_BIN and
  ASTER_ACP_BIN pinned to this pair, check-current --test-threads=1
  passed the unchanged tui_mouse_scroll_recovery_e2e test (1/1).

### Explicitly not claimed

No proof for every cursor position, every combination, all historical
messages or every terminal. The offscreen button checks do not drive
an OS clipboard. The scripts above are temporary local audit tools.

## Round 41 — Independent buffer probes and stale gutter styles

The source scan (rg --files on aster-pager/src piped through the
existing temporary syn visitor) found 715 files. Comparing the TSV
to round 39 shows only the new test module. The 299 signatures are
unchanged. 281 had earlier direct records and the remaining 17
non-empty helpers now also have direct invocation evidence. For
ListItem::render, an implementation inheriting the default method
preserved the original non-empty buffer at three widths and all
four selected/focused combinations. No visual pass is attributed
to the empty method.

The scrollback group header, unused accent column and timestamp
gutter all call fill_bg_spaces. The pre-change probe left reverse
video on spaces after replacing the text. Resetting the style before
applying the requested background prevents this. The sibling test
checks reverse video and underline removal in a nonzero-origin,
two-row gutter with highlighted neighbors.

- python3 cap.py direct and python3 cap.py fixed compiled temporary
  copies with module-local probes. REVIEW_FRAMES pointed at separate
  image directories for aster_pager-audit audit41_ --test-threads=1.
  Baseline 15 passed, final 16 passed including the default method.
  python3 verify.py compared 2,946 buffers per run. All 48 reversed
  gutter cases changed across six themes and eight widths. Another
  40 normal cases changed foreground metadata. All final gutter
  probes contained plain spaces with no modifiers. Changes in the
  two slash command painters were confined to clock text. The check
  compared geometry, styles and surrounding text, and parsed the
  changing time separately. It also compared the two painters.
- python3 render.py round-tripped 1,506 cases and 3,042 images,
  including 96 original gutter results. node check.js verified all
  17 new source links, image selection and dimensions, and zoom.
  node routes.js checked the existing 298 index buttons. Inspected
  26-column samples of all 17 helpers, narrow and 48-column excerpts,
  and all six theme comparisons of the reversed gutter. At 26 columns
  a timestamp can leave slash commands split across multiple rows.
  The default-theme button and dropdown examples start at 18 columns.
- Downloads and loopback copies matched target/aster-tui-review-41.html,
  SHA256 49e1e353b429a00a8c0be84cbe65e96bbe242e656e64b334f4fd6af0695f7e74.
- cargo test --locked -p aster-pager --lib -- scrollback::wrappers::entry_renderer::
  views::picker:: views::session_picker_surface focused_search_is_marked
  passed 81. The resulting test binary with --test-threads=1 passed
  10,614. app::leader_cluster --ignored --test-threads=1 passed four.
- cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp
  produced a matching pair. The pinned check-current --test-threads=1
  PTY test on this pair passed 1/1.
- cargo fmt --all -- --check, targeted rustfmt, cargo clippy --locked
  -p aster-pager --all-targets --no-deps, cargo check --locked
  --workspace --all-targets and git diff --check passed. The same two
  picker warnings remain at 2844 and 3127. No new gutter lint surfaced.
  Existing warnings include compact unwind and future incompatibilities
  in block and proc-macro-error2.
- node parent.js explicitly opened the collapsed round 40 section
  before replaying its 8,676 image and 1,512 parent pair checks. The
  original round 40 driver timed out waiting for the collapsed section
  to be visible. node qa.js checked all 62,831 historical references.

### Explicitly not claimed

These are cumulative source-level records, not a complete re-render
of all historical evidence on one build. Direct buffer probes and
canvas checks do not establish a visual pass for every composition.
The 17 helpers have different test matrices. For example, provider
tabs exercise the first two active indices and button glyphs use the
default theme. No exhaustive Markdown, mouse, clipboard, scrollback,
native Windows/Linux, live provider or formal verification claim.
No release or issue closure.

## Round 42 — /model selection and narrow labels

On macOS arm64 with Rust 1.97.1 and SDK 26.5, the welcome view
dropped the rendered provider and item rectangles. All 174 comparable
provider clicks kept the previous selection. An intermediate fix still
missed 192 scrollbar edge clicks because the paint area extended past
the panel. The final layout clips items to the panel and routes clicks
using the actual rendered rows. Dismissal clears cached hit areas.
Plain truncated model labels retain the suffix so adjacent options
stay distinguishable at 18 columns.

### Reproduction and verification

- A temporary instrumented copy used AppView::draw, completed_buffer
  and handle_input with 14 models each for alpha, beta, community and
  远程. The matrix used all six themes and 18x12, 26x16, 32x20, 48x22,
  64x24, 80x24, 100x32 and 120x40 windows, starting on each provider.
  The 192 welcome cases recorded 174 corrected switches, 3,858 tab
  cells, 7,470 gaps, 2,688 hover checks, 768 scrollbar checks,
  192 wheel inputs and 192 selections. The other 18 cases could not
  show both comparison targets. In a separate pass the welcome,
  conversation and dashboard hosts matched 4,032 visible tab edge
  clicks and 8,544 item edge clicks against selected indices and
  inserted model names. The two passes overlap.
- Local audit commands included python3 cap.py labels and python3
  cap.py hosts, audit42_ and audit43_ with --test-threads=1 --nocapture,
  python3 render.py labels and node inspect.js on the offline file.
  The temporary instruments are outside the product. Reopened
  aster-tui-review-42.html in Chromium and compared the row data to
  366 earlier, 942 updated and 1,152 cross-host captures. Checked
  27,918 recorded actions, zoom, 298 earlier source links and the
  previous 17 helper groups. Compared narrow and wide crops, theme
  grids, hover and wheel states. No page errors or HTTP dependencies
  in the browser check. Download and loopback copies matched SHA-256
  64eb2f66c9fc311a682372e6d9c2ab1a7acab509799dba29cd81d694ccc2bcfa.
  The syn survey gained a test file and retained 299 signatures.
- cargo test --locked -p aster-pager --lib -- welcome_slash_
  views::slash_dropdown:: failed_create_keeps_the_slash_menu_on_welcome
  passed 18. The same library test binary with --test-threads=1
  passed 10,617 with four ignored. Running app::leader_cluster
  --ignored --test-threads=1 passed all four.
- cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp
  produced matching source identities. With ASTER_TUI_BIN and
  ASTER_ACP_BIN pinned to this pair, the unchanged previously built
  tui_mouse_scroll_recovery_e2e harness passed 1/1. Compared its
  source to the current test before execution.
- TLC 1.7.4 completed all 16 existing Tui, Core and Acp models with
  their checked-in configurations and 215,700 total distinct states
  summed across runs. For each model in specs/tla/{Tui,Core,Acp}*.tla
  used java -XX:+UseParallelGC -Xmx768m -cp tla2tools-1.7.4.jar
  tlc2.TLC -workers 1 -metadir "$out" -config "${model%.tla}.cfg" "$model".
- cargo clippy --locked -p aster-pager --all-targets --no-deps
  completed with warnings. In files changed this round the reported
  collapsible match and Option simplifications are outside the edited
  hunks in agent_view/mod.rs and prompt_widget/mod.rs.
- cargo fmt --all -- --check, cargo check --locked --workspace
  --all-targets and git diff --check passed. Workspace warnings remain.
- python3 unique.py compared the visible row strings at the recorded
  option coordinates to the fixture suffixes. All 4,272 option rows
  across 576 menus retained their numeric suffix. No menu contained
  duplicate rendered option labels.

### Explicitly not claimed

The paired binaries include local workspace inputs. They are not a
release build from a clean commit. The PTY test exercises one macOS
scenario. The model menu captures use an in-memory terminal, synthetic
providers and a finite set of viewport sizes. No claim of a visual
review of every historical frame, every Markdown combination or every
button, live provider access, Windows or Linux execution, or a proof
that TLC models cover all implementation behavior. No GitHub release
or issue closure.

## Round 43 — Welcome menu, hit areas and short screens

The starting gate used byte lengths for both centered targets and a
fixed width for Refresh. On an 18-column screen a long tier moved
the entire action off screen. Import dismissal included the space
before the opening bracket and missed the closing bracket. Rendering
the import shortcut at 12 × 8 panicked on subtraction in menu.rs.
A zero-height path bar was still painted over the first menu row.

The gate now allocates the refresh control first, clips strings by
display width and derives the targets from the painted cells. The
version row omits the duplicate tier on this screen. Short menus
drop shortcut text before the action label and retain the import
dismiss control when at least six menu columns fit. Very short
screens trade decorative gaps and the version row for menu rows.
When there are still too many actions, navigation reveals the selected
page. Empty hit areas keep off-page actions out of pointer dispatch.
The zero-prompt consent layout keeps its original legibility budget.

### Render and input audit

- macOS arm64, Rust 1.97.1, macOS SDK 26.5, default features. Used
  temporary capture builds of the pager sources with AppView::draw,
  completed_buffer and handle_input. The 12 sizes were 8×6, 12×8,
  14×10, 18×12, 23×14, 26×16, 32×20, 48×22, 64×24, 80×24,
  100×32 and 120×40. All six themes used five tier fixtures plus
  import, ordinary, access-gated and login menus.
- python3 cap.py before, python3 cap.py baseline and python3 cap.py
  wheel compiled temporary probes. Ran the audit_gate43_ tests with
  --test-threads=1 --nocapture. The first baseline menu run stopped
  at the overflow. The diagnostic baseline recorded failed draws
  individually. None were counted as screenshots. The final run
  used normal panic handling. The 360 original gate cases contained
  150 incomplete refresh actions and 306 displaced targets. Of 288
  original menu cases, six panicked and 60 had a displaced dismiss hit.
- python3 spacing.py wheel and python3 render.py checked 61,728
  individual column actions across 1,728 control or menu rows.
  Actual ScrollDown events reached all 30 additional pages. Checked
  144 Down keys for expected item indices and visible hit rectangles.
  The intermediate 8×6 layout still lost every action in 24 menu
  cases. The final pass covered every expected menu index, including
  all four menu types at that size. Measured the shortcut gaps and
  checked that visible model-independent menu labels retained their
  identifying text. Compared small-screen, wide, gated and login
  images and the six-theme contact sheet for paginated menus.
- Reopened the offline HTML using Chromium. node check.js verified
  678 selectable states, 1,320 image sources, click records, zoom
  and no remote requests. Compared all embedded rows with capture
  files. node recheck.js verified the previous 192 /model groups
  and node routes.js resolved 298 source routes. Byte-compared the
  loopback and Downloads copies of aster-tui-review-43.html.
  SHA-256 498325bf68ecfd1cbf26223127c4395e496ef3cac6e9a481be474602161f2868.
- The syn scan found 717 pager source files and the same 299
  Buffer/Frame signatures. The new index lists 242 function or
  method records with explicit MouseEventKind references. This
  includes tests. Aliases, macro bodies and dynamic dispatch are
  outside this index.

### Verification

- cargo test --locked -p aster-pager --lib -- welcome_ views::welcome::
  passed 231 tests. The first short-layout change failed the existing
  unreadable-consent test at 40×10. The restored consent rule passed
  the original test without changing it. Clippy identified direct
  indexing in the new page handling and it was replaced with iterators.
- Ran the checked-in WelcomeMenu.tla with
  target/aster-formal-tools/temurin/Contents/Home/bin/java
  -XX:+UseParallelGC -Xmx512m -cp target/aster-formal-tools/tla2tools-1.7.4.jar
  tlc2.TLC -workers 1 -metadir "$out" -config "$e/WelcomeMenu.cfg"
  "$e/WelcomeMenu.tla". TLC completed from index zero with 46,080
  states generated, 18,000 distinct and depth 5. The bounded model
  covers widths 1 to 120, one to five menu rows and actions, optional
  import, page reachability, selected row visibility and exact hit
  indices. It does not prove equivalence to Rust.
- cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp
  yielded the same pair ID for both binaries, with source digest
  ff32c151c496b9b3dd0142f4f6647fcfb4e8edb4. One PTY run found
  HISTORY-LINE-001 before it could find the follow pill. The harness
  now waits for both within the same five-second deadline. Compiled
  crates/code/acp/tests/tui_mouse_scroll_recovery_e2e.rs using rustc
  --edition 2021 --test and the workspace portable_pty, vt100, tempfile
  and serde_json rlibs. With ASTER_TUI_BIN and ASTER_ACP_BIN set to
  that pair, check43 --test-threads=1 passed 1/1.
- The first full library run on the earlier menu build lost the ACP
  response channel in supervised_sidecar_retires_child_before_replacement.
  It passed in isolation. The final build's first library run passed
  10,621 and lost the same channel in
  supervised_sidecar_restarts_hung_child_on_heartbeat_timeout. Both
  failures were in the replacement prompt RPC. Repeating the full
  target/debug/deps/aster_pager-7428ea249a8f823e --test-threads=1 run
  passed 10,622 with four ignored. Running app::leader_cluster
  --ignored --test-threads=1 passed all four. No retry, supervisor
  policy or deadline changes were made to those tests or the product.
  The cause of the intermittent failures remains unproven.
- cargo fmt --all -- --check, cargo check --locked --workspace
  --all-targets, git diff --check and cargo clippy --locked -p
  <package> --all-targets --no-deps for aster-pager and aster-acp
  passed. Existing warnings remain, including future incompatibility
  notices for block and proc-macro-error2. No final Clippy diagnostic
  referenced the edited welcome, app view or PTY test files.

### Explicitly not claimed

The 648 cases and 30 subsequent menu pages are a bounded welcome
matrix. The shorter menus require paging. The 61,728 cells are not
a count of distinct buttons. Screenshots reconstruct the terminal
buffer, and the action probes did not open URLs, sign in, import
settings or quit the client. No exhaustive review of all component
combinations, Markdown or live providers, native Windows or Linux
run, proof that the ACP channel issue is resolved, clean release
build, GitHub publication or issue closure is claimed.

## Round 44 — Inline Markdown breaks in quotes and lists

On macOS arm64 with Rust 1.97.1, the two new cases failed before
the change and passed after it. A pretty inline break now keeps the
quote rails and aligns continuation text with its item body. Source
mode, inline code and the table path retain their separate behavior.
The renderer keeps the rails styled separately from the padding.

- `cargo test --locked -p aster-markdown --lib inline_break_` passed
  2/2. `cargo test --locked -p aster-markdown` passed 533, with two
  doc tests ignored. `cargo clippy --locked -p aster-markdown
  --all-targets --no-deps` passed with existing suggestions in
  mermaid.rs and the table sort in parse.rs. Workspace checks
  `cargo fmt --all -- --check`, `cargo check --locked --workspace
  --all-targets` and `git diff --check` passed. Existing warnings remain.
- `cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp`
  passed. Both --build-id values were
  `aster-cli-pair-v1:5ef1e1f6c5528138d8bb5b3981e911cce91e873a:aarch64-apple-darwin`.
  The previous round's standalone mouse recovery test executable
  with ASTER_TUI_BIN and ASTER_ACP_BIN set to that pair passed 1/1.
- Temporary local drivers `python3 direct.py` and `bash audit.sh "$r"`
  exercised 20 contexts times eight bodies and 468 total inputs
  including archived and grouped examples. Verified rail positions
  and non-space source text. The 24,846 delimiter normalization
  splits and 1,872 streaming versus batch comparisons at widths
  36, 48, 80 and 120 showed no differences in the checked outputs.
- `python3 run.py before "$past/pagespair"` and
  `python3 run.py after "$r/pair"` each passed 80/80 with a local
  mock response. `python3 verify.py` checked six continuation strings
  across 120 views per build. 298/314 visible occurrences were
  misaligned before and 0/311 after. Wrapping changes visibility.
  Separate runs of `python3 wheel.py back "$r/pair"` passed 40/40.
  `python3 reach.py` found the initial prompt and first two answer
  lines together in all 40 narrow views after 64 wheel notches,
  compared with none after eight in the initial runs.
- `python3 render.py` re-read 800 embedded buffers against the
  original rows. Chromium ran `node check.js` on the local HTML,
  cycling 320 selections and checking zoom without page errors
  or web requests. Reviewed nine comparison sheets. File
  `target/aster-tui-review-44.html` matched the Downloads copy
  and loopback response, SHA-256
  `7148d9db6f4ae899879fdf48fa16487ecc09f6ac2bdd124066712688202160c5`.

### Explicitly not claimed

These are cell reconstructions. Deeply nested lists at 36 columns
can split long words. The scroll checks use a single grouped response
and do not establish reachability for arbitrary restored histories.
No proof of the Markdown parser, exhaustive application coverage,
other operating systems, live provider verification or release is
claimed for this round.

## Round 45 — Message timestamps and isolated list markers

The original hover drew a 19-column label over a 10-column gutter.
At 30 columns, the new regression test lost 容 at column 9. The
renderer now uses the expanded label only when it fits beside the
first content line. Separately, the PTY baseline placed a long first
word below its bullet or quote rail. Pretty wrapping now separates
the styled initial prefix from the body and uses the available body
width for both initial and continued rows.

- On macOS arm64, Rust 1.97.1, ran
  `cargo test --locked -p aster-pager --lib timestamp_hover_keeps_message_text_visible`
  before the fix and confirmed the failure. With the timestamp
  change the scrollback suite passed 1,103 tests.
- `cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp`
  produced the same --build-id on both executables,
  `aster-cli-pair-v1:1450372ff6fec78a3d03f687b6d3af7b92ada6b0:aarch64-apple-darwin`.
  The standalone round 43 mouse recovery test passed 1/1 with
  ASTER_TUI_BIN and ASTER_ACP_BIN set to the new pair.
- Temporary PTY driver `python3 run.py before "$previous/pair"`
  captured 19/25 initially. Six long replies required scrolling up
  to expose ABC before moving the pointer. Those reruns passed 6/6.
  `python3 run.py after "$r/pair"` passed 25/25. At widths 30, 36,
  48, 80 and 120, `python3 cells.py` compared nonblank body cells
  by terminal column before hover, on hover and after leaving.
  Overwritten replies dropped from ten to zero. Five short replies
  still expanded. All ten quote/list samples now show the first
  word and timestamp on the same row, up from zero.
  `python3 repeat.py repeat "$r/pair"` passed 80/80 round 44 cases.
  `python3 verifyrepeat.py` found zero bad offsets across 309
  visible continuation strings.
- Checked a temporary TLC model using Temurin 21 and tla2tools 1.7.4
  with `java -XX:+UseParallelGC -Xmx512m -cp "$jar" tlc2.TLC -workers 1
  -metadir "$out" -config "$opt.cfg" MessageClock.tla`. Width ranges
  from 0 through 120, the reservation is ten at widths of at least
  20 and zero otherwise. The body ranges from empty to the available
  width. Hover toggles without changing the body. Always expanding
  on hover violated visibility at width 20 with a two-cell body.
  Requiring room for all 19 cells passed visibility and expansion
  when space permits, with 12,742 distinct states.
- Reopened all 150 captures against their stored rows in
  `python3 render.py`. Reviewed five comparison sheets and ran
  `node check.js` on 25 combinations including zoom, with no remote
  requests or page errors. `node routes.js` resolved 298 source
  entries. The syn scans of 717 files matched the preceding 299
  render signatures and 242 explicit mouse references.
  `target/aster-tui-review-45.html` matched Downloads and the
  loopback copy. SHA-256
  `bf7e501c08089674e623dd8ac9e1c0571e45189d68263914ef1dcb14c9305098`.
- After both changes, `cargo test --locked -p aster-pager --lib --
  scrollback:: --test-threads=3` passed 1,104 tests.
  `cargo fmt --all -- --check`, `cargo clippy --locked -p aster-pager
  --all-targets --no-deps`, `cargo check --locked --workspace --all-targets`
  and `git diff --check` passed. Clippy reported existing warnings,
  none referring to the four files changed in this round. The linker
  warned about the size of __eh_frame and Cargo flagged future
  compatibility of block and proc-macro-error2.
- `target/debug/deps/aster_pager-7428ea249a8f823e --test-threads=1`
  passed 10,624 with four ignored. The same binary with
  `app::leader_cluster --ignored --test-threads=1` passed all four.
  Both previously intermittent supervised replacement tests passed.

### Explicitly not claimed

The clock proof models widths, not Rust, terminal font shaping or
an end-to-end session. The PTY responses use a local fixture and
the captures reconstruct cells. A long word can still split across
rows. The tests do not prove absence of the previous intermittent
sidecar failure. These results do not cover all component
compositions, every mouse target, native Windows or Linux, or
establish release readiness for Core, ACP and the TUI.

## Round 46 — Shortcut navigation, detail height and mouse inventory

The agent's shortcuts popup showed a combined arrow label with no
action. At five sizes, clicking Down left the complete buffer
unchanged. Keyboard Down moved selection. Browse and detail now use
the existing individual UP and DOWN footer actions. Browse hides
the pair with fewer than two rows. Detail fits the title, key,
wrapped explanation and fixed actions before reserving scroll
controls. The scrollable form mutes unavailable directions.

The first implementation still gave the two-line Send explanation
16 rows at 36×16. A second implementation using equal outer margins
left nine rows in a 13-row viewport with one row of top padding.
The final change centers the required rectangle, allowing the top
and bottom margins to differ by one. Embedded views retain their
assigned pane.

- On macOS arm64, Rust 1.97.1, ran
  `cargo test --locked -p aster-pager --lib -- shortcuts_help --test-threads=1`.
  The intermediate arrow changes passed 80 tests. An intermediate
  attempt to clone a vector of non-Clone shortcuts did not compile.
  The final version uses the existing footer constructor, and 81
  tests passed. `target/debug/deps/aster_pager-7428ea249a8f823e
  --test-threads=1` passed 10,626 with four ignored. The same
  executable with `app::leader_cluster --ignored --test-threads=1`
  passed those four.
- Ran the local syn inventory on 717 pager source files. Resolved
  out-of-line module declarations, inherited test guards and test
  annotations, then checked the module and test name against the
  serial test log. The 242 explicit MouseEventKind records comprise
  32 ordinary functions, 26 test helpers and 184 tests. Manually
  traced MEK in BlockViewerPane and the imported scroll variants in
  delayed_scroll_batch_preserves_arrival_spacing_and_reversal. These
  add one ordinary method and one passing test. 180 of 185 tests
  ran. Three primary-selection tests require Linux.
- `cargo test --locked -p aster-pager --lib --features local-workspace
  -- welcome_workspace_ --test-threads=1` failed in aster-shell with
  41 errors including an absent gateway_bridge. The two workspace
  click cases were not executed. No workaround or feature change
  was applied. The index separately records all 34 literal
  clickable: false declarations in the inspected tree, including
  test data, disabled states, consent and other controls.
- Temporary HelpDetail model with Temurin 21 and TLC 1.7.4,
  `java -XX:+UseParallelGC -Xmx512m -cp "$jar" tlc2.TLC -workers 1
  -metadir "$out" -config HelpDetail.cfg HelpDetail.tla`. The
  equal-margin rule failed at height 13, two body rows and one
  padding row. The final rule passed 43,935 distinct states.
  Model ranges were height 12–40, body 2–45, top padding 0–1,
  one row of fixed actions plus a gap and 0–1 extra scroll rows.
  Checked positive visible height, bounded scroll transitions on
  enabled buttons, visibility of controls only on overflow, enough
  room without scrolling, and at most eight rows for a two-line body.
- `cargo fmt --all -- --check`, `cargo clippy --locked -p aster-pager
  --all-targets --no-deps`, `cargo check --locked --workspace --all-targets`
  and `git diff --check` passed. No final Clippy message referenced
  the changed shortcuts files. Existing warnings include future
  incompatibilities in block and proc-macro-error2.
- `cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp`
  produced the matching --build-id
  `aster-cli-pair-v1:d32a9ece9d42253864dda7d88d97f7d4a3cb1d8b:aarch64-apple-darwin`.
  The standalone round 43 mouse recovery test with ASTER_TUI_BIN
  and ASTER_ACP_BIN set to this pair passed 1/1.
- Temporary local PTY tools used a mock response, then opened
  shortcuts from an agent view. `python3 run.py before "$last/pair"`
  and `python3 run.py final "$r/finalpair"` passed 5/5 each at
  36×16, 48×22, 64×24, 80×30 and 120×40. Down clicks agree with
  keyboard Down at every size. Up restores the original buffer and
  Back restores the list. The Focus scrollback detail now needs
  scrolling only at 36×16. `python3 btn.py finalactions "$r/finalpair"`
  ran 13 clicks at each size, checking filter, section state, search
  entry and exit, detail and three close paths. The driver was
  corrected to select the expanded header after filtering.
- `python3 resize.py pre "$last/pair"` and
  `python3 resize.py post "$r/finalpair"` each passed one sequence
  with 12 snapshots. Send shrank from 16 rows to six at 36×16 and
  from ten to seven at 48×22. After shrinking to 19×10, the
  resize notice appeared and the Back control worked at 48×13.
  Inspected before/after contact sheets for the list, detail,
  resizing and return controls. At 19 columns, parts of the
  underlying session remain visible outside the notice.
- `python3 finalreport.py` re-read embedded cells for 132
  comparisons including repeated references. Chromium
  `node check.js` checked 120 main choices, 12 resize pairs,
  keyboard/mouse canvas equality, search, scope counts and zoom
  without page errors or remote requests. `node routes.js` passed
  all 298 prior screenshot routes. The loopback response and
  Downloads copy matched `target/aster-tui-review-46.html`, SHA-256
  `d9dc7624e95240834d7c9d09a59836987bb1a4c86ff677d5a4f896c2e0a72782`.

### Explicitly not claimed

The model checks idealized geometry and bounded arrow clicks.
It does not model wheel overscroll, embedded panes, keys, or
arbitrary text measurement. The PTY series did not exercise
dashboard or vim-specific actions, every text variant, live
providers or native Linux and Windows. Static references do not
prove runtime coverage of every button or composition. No complete
release verification, publication or issue closure is claimed.

## Round 47 — picker and settings footer actions

macOS arm64, Rust 1.97.1, default features. The paired debug build
from cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp
reported 5e38eecdad73f2deefb5a3eaedbcb4cb78f66b35 for both executables.
The local PTY fixture extends tui_mouse_scroll_recovery_e2e.rs and
uses synthetic sessions. At 64×24 the original arrows did nothing in
three dialogs while keyboard Down changed the selection or focus.

- cargo test --locked -p aster-pager --lib -- settings_modal modal_footer
  --test-threads=1 passed 206, including eight signed step clicks.
  After correcting single-session focus cycling, cargo test --locked
  -p aster-pager --lib -- --test-threads=1 passed 10,627. The same
  executable with app::leader_cluster --ignored --test-threads=1
  passed all four ignored cases. cargo fmt --all -- --check,
  cargo clippy --locked -p aster-pager --all-targets --no-deps and
  cargo check --locked --workspace --all-targets passed with existing
  warnings. The standalone fullscreen mouse recovery test passed 1/1.
- Temporary run.py before and after each completed 50 launches. Only
  three of ten routes opened the intended modals. run.py final on
  those routes passed 15/15. btn.py steps passed 5/5. verify.py
  compared whole terminal cell arrays, including style. Down matched
  the keyboard in 15/15. On return the command palette first-row
  background differed from its opening sample at 36, 80 and 120
  columns. The five image sheets showed 4–6 spare rows below one
  session. The settings footer still used four rows at 36 columns.
- Run target/aster-formal-tools/temurin/Contents/Home/bin/java
  -XX:+UseParallelGC -Xmx512m -cp target/aster-formal-tools/tla2tools-1.7.4.jar
  tlc2.TLC -workers 1 -metadir "$out" -config "$e/ModalFooter.cfg"
  "$e/ModalFooter.tla" with e set to this evidence directory.
  TLC generated 4,023 states, 3,427 distinct at depth 7, no errors.
- report.py reopened all 100 comparisons against raw PTY cells.
  node check.js exercised all selectors, canvas dimensions, zoom and
  offline loading. routes.js resolved 298 historical links.
  Downloads/aster-tui-review-47.html and HTTP /47.html compared equal
  to the local report, SHA256
  6cd0c80b0e4dc3d53438f5d8723562868e7e3ff98abb59c40db4ce766877d6c7.

### Explicitly not claimed

TLC checks four horizontal packing cases at widths 12–160, not height
truncation or Rust equivalence. The 24 remaining literal passive
declarations include instructions and tests. No full coverage claim
for argument pickers, editor states, unavailable commands, other
platforms, live providers, Core or ACP.

## Round 48 — session picker spacing

macOS arm64, Rust 1.97.1, default features. The /resume and dashboard
render paths now account for the search bar, divider, repository
headings, gaps between groups and collapsed session rows. Expanded
content and previews containing a snippet retain their existing space.

- cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp
  produced matching BUILD_ID c635d9f88a090bd8b138297432556a75dbc1eb7b.
  The first sizing change still left six rows on compact 36×16 terminals.
  A separate fit_body_rows call removes that compact-mode exemption for
  short session lists. At 156×40 the metadata-only preview used the
  same height as a long recap. Reserving seven rows for title,
  metadata and padding removed 18 unused rows.
- Temporary run.py before and run.py verifiedshots exercised one,
  two and three sessions at 36×16, 48×22, 64×24, 80×30, 120×40 and
  156×40. Both 18/18. verify.py verifiedshots confirmed Down matched
  the keyboard and Up restored the initial frame in all 18 cases.
  Six screenshot sheets showed 1–2 blank rows after the last single
  column item and three after the last preview field. The standalone
  full-screen PTY mouse recovery scenario passed 1/1.
- report.py re-read the embedded cells. node check.js verified all
  90 pairs offline, dimensions and zoom. routes.js resolved the
  historical 298 links. Downloads/aster-tui-review-48.html matched
  HTTP /48.html and target byte for byte, SHA256
  295fda9193960140c0d42246efbddb136cb1d6bcb58abebecb4839533fa0e9f0.
- The Round 47 TLC command with SessionList.cfg and SessionList.tla
  generated 43,860 states, 21,930 distinct configurations at depth
  one, no errors. Height 10–60, one to five footer rows, padding
  zero or one and 0–6 sessions across all possible group counts.
- cargo test --locked -p aster-pager --lib -- short_session_picker
  --test-threads=1 passed one rendering test including one session,
  two sessions under one heading and two headings. After the final
  changes cargo test --locked -p aster-pager --lib -- --test-threads=1
  first ran out of disk space writing an object. Removed obsolete
  temporary audit binaries, then the unchanged command passed 10,628.
  The rebuilt executable passed all four app::leader_cluster tests
  with --ignored --test-threads=1. cargo fmt --all -- --check,
  cargo clippy --locked -p aster-pager --all-targets --no-deps and
  cargo check --locked --workspace --all-targets passed with warnings.

### Explicitly not claimed

The grouped rendering test uses a Rust buffer. The PTY screenshots
cover the agent modal. Long snippets, expanded results and real
provider data are outside the captured cases. The bounded equations
are not a proof of the Rust implementation or keyboard handling.

## Round 49 — dashboard Open session arrows

macOS arm64, Rust 1.97.1, default features. SessionPickerRenderMode::Modal
uses the dashboard input path separately from the agent's /resume.
Before the change, both arrow cells had a passive hit with id 0.
Both clicks preserved the original image at all seven dimensions.
The new controls route through footer_key::event and the dashboard
picker handler. Arrows and Enter are removed when no result is selectable.

- Temporary probe.py before and probe.py after each built an instrumented
  source copy with the root test binary's dependency paths. The
  dashboard_footer_visual_probe used the existing click/search fixture,
  rendered the dashboard, clicked the arrow glyphs, and rendered after
  each click. The state went from list to search to list at 36×16,
  48×22, 64×24, 80×30, 100×28, 120×40 and 156×40. A local comparison
  of all rows found 7/7 restored the initial image after Up.
- report.py re-read the 42 embedded buffer images. Inspected seven
  before/after sheets. node check.js exercised 21 image pairs, zoom
  and local loading. routes.js resolved 298 earlier links. Byte
  compared Downloads/aster-tui-review-49.html, HTTP /49.html and
  target output, SHA256
  0826fe888af47870663cc526456a13b2b3ba70a916d2c5e78626207de31d742a.
- Re-ran the Round 47 TLC command after extending ModalFooter.tla to
  eight cases. 6,407 states generated, 5,215 distinct, depth 7, zero
  remaining. The original four-case counts apply to Round 47 only.
- cargo test --locked -p aster-pager --lib -- dashboard_picker
  --test-threads=1 passed 12. Running the resulting lib test executable
  with --test-threads=1 passed 10,628 with four ignored. Re-running
  app::leader_cluster --ignored --test-threads=1 passed those four.
  cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp
  yielded matching BUILD_ID 86e6df2f6effd6e44538c88f3a6fc89bf4605abd.
  The standalone fullscreen mouse scroll, click, resize and SIGCONT
  PTY recovery test passed 1/1 with this pair.
- cargo fmt --all -- --check, cargo clippy --locked -p aster-pager
  --all-targets --no-deps, cargo check --locked --workspace
  --all-targets and git diff --check passed. Existing warnings remain.
  The changed dashboard test and footer lines had no Clippy diagnostic.

### Explicitly not claimed

These seven dashboard comparisons are Rust renderer captures with
synthetic sessions, not independent live terminal tests. There are
23 literal passive shortcut declarations, including 14 navigation or
scroll labels and a shared helper requiring further review. No claim
of complete coverage for all modal combinations, Markdown, Vim,
native Linux or Windows, live providers, Core or ACP.

## Round 50 — clickable navigation and bounded scrolling

On macOS arm64, Rust 1.97.1, the previous MCP form failed
`cargo test --locked -p aster-pager --lib bounded_choice_keeps`.
A six-row body with twelve choices lost the selected last item.
The form now scrolls the selected option into view above a reserved
error line and fits its height to short lists. Empty directory,
document and memory lists suppress actions with no target.
Navigation follows the existing input handlers. Scroll controls
retain their positions at both ends with no disabled hit area.

- `cargo test --locked -p aster-pager --lib -- --test-threads=1`
  passed 10,633 tests. Running the same test binary with
  `app::leader_cluster --ignored --test-threads=1` passed all four
  remaining tests.
- `cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp`
  produced matching pair digest 854a74d8db10663cdf8c12f643e8eb738dc16da4.
  With ASTER_TUI_BIN and ASTER_ACP_BIN pointing to that pair, the
  round 43 fullscreen PTY recovery scenario passed 1/1.
- `tlc2.TLC -workers 1 -config ScrollFooter.cfg ScrollFooter.tla`
  checked 69,464 distinct states, 204,000 generated, zero remaining.
  Bounds covers 0–60 lines, 1–24 available rows and 1–3 row steps.
- The local offline file aster-tui-review-50.html has SHA256
  43b81edcfb0637eb6d51cb19a6d4e1d40597341320fc4eb9e8b05376e74a62b0.
  The gallery records 121 comparisons from 12 render paths, 105
  distinct image pairs. Agent and persona selections moved from
  zero to one and back at widths 36, 48, 80 and 120. At 36 columns
  the list retained its scroll position after returning. This extra
  image is included. A deduplicated persona frame was matched by
  full cell equality across tests. Chromium exercised all 12 groups,
  zoom and 298 prior routes. The Downloads copy and HTTP response
  matched the generated file byte for byte.
- `cargo fmt --all -- --check`, `cargo clippy --locked -p aster-pager
  --all-targets --no-deps`, `cargo check --locked --workspace --all-targets`
  and `git diff --check` passed. Existing warnings include identical
  outcomes for model provider tab changes in app/modals.rs at line
  770. This branch was outside the footer edits.

### Explicitly not claimed

The Rust buffer gallery uses synthetic data. Capture counts do not
establish complete interaction or page coverage. The scroll model
checks a bounded transition system and does not verify the renderer.
Remaining layout concerns include wide persona and usage dialogs,
empty memory panes and short workflow bodies. Nine passive literal
declarations remain, including one test and the keyboard-only trace
consent instruction. Dynamic disabled actions, other custom controls,
all Markdown combinations, native Linux and Windows, Core and ACP
issues 391–393 and release validation remain outside these results.

## Round 51 — shared Agents and Personas popup geometry

The first content-sized implementation failed two focused cases.
At 120×18 the scope hint below the final field fell outside a six-row
body. Switching tabs at 120×48 moved the body from y=21 to y=20.
Both tab layouts now reserve the taller list and wrapped footer.
The create form keeps the same height when reporting a validation
error, with spacing based on all four fields and the final hint.

- Rust 1.97.1, macOS arm64. `cargo test --locked -p aster-pager
  --lib -- --test-threads=1` passed 10,635 tests including both
  new cases. The same executable with `app::leader_cluster --ignored
  --test-threads=1` passed the other four.
- `cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp`
  produced the matching source digest a4418387f84e825f4089d0cf29838bf26866077e.
  The fullscreen PTY recovery test passed 1/1 with ASTER_TUI_BIN and
  ASTER_ACP_BIN set to the newly built pair.
- `tlc2.TLC -workers 1 -config AgentTabs.cfg AgentTabs.tla`
  checked 42,875 distinct states, 85,750 generated, zero remaining.
  The model bounds screen height to 16–64, list demand to 6–40 rows,
  tab buttons to 1–5 rows and form buttons to 1–2 rows. It checks a
  single tab strip, single divider and noncompact footer.
- Reopened aster-tui-review-51.html, SHA256
  50c47c629d93817d4ae86637ba17f5a1d80a103480d3d946a62a3353ea2f63d5.
  Checked 10 states at 36×16, 48×22, 80×30, 120×39 and 120×40.
  Of 50 before/after pairs, 37 changed. Both regular tabs provided
  11 body rows at 48×22 and 120×40. The latter previously used 25.
  Chromium checked pair dimensions, zoom and 298 prior routes.
  The HTTP response and Downloads file matched the source HTML.
- `cargo fmt --all -- --check`, `cargo clippy --locked -p aster-pager
  --all-targets --no-deps`, `cargo check --locked --workspace --all-targets`
  and the pager diff whitespace check passed. Clippy emitted other
  warnings but none for the two changed agent modal files.

### Explicitly not claimed

The paired images use synthetic data and an instrumented Rust renderer.
The model omits wrapped tab strips and embedded mode. Equal geometry
was checked for the sampled list tabs, not every possible filter,
form or plugin combination. Expanded details can exceed the viewport.
Native Windows and Linux, provider sessions, the pending Core and ACP
issues and complete product coverage are not established here.

## Round 52 — narrow usage content and empty memory searches

At 36×16 the allowance bar filled the entire line and hid the
percentage. A context error ended after the first letter of its
detail. Session value rows now map logical copy targets to their
visible wrapped portions. The memory picker drops the empty preview
when a query has no matches. It keeps its height while editing and
in fullscreen, then fits the empty result on returning to browse.

- The initial full serial pager library run passed 10,636 tests.
  All four ignored leader cluster cases passed separately. The PTY
  recovery case passed with the initial matching pair digest
  91464cdc4147036514c71124486d1e3557990304.
- Clippy rejected two direct indexes into the row-start table.
  Replaced both with checked access. Recompiled the instrumented
  renderer and ran `gallery52 usage_modal memory_modal` serially.
  Both runs passed 83 cases including the wrapped click test. All
  60 post-change cell buffers matched exactly across the correction.
  Combined final source verification follows in round 53.
- `tlc2.TLC -workers 1 -config WrappedCopy.cfg WrappedCopy.tla`
  checked 94,656 distinct states, 189,312 generated, zero remaining.
  A field of 1–12 rows starting at 0–16 was intersected with a
  viewport of 1–16 rows starting at 0–28.
- Reopened aster-tui-review-52.html, SHA256
  2bd188b89354ebc3502627f53dc974e5909e20121676e9d9c1501b3c2b8d7607.
  The 12 synthetic states at the same five sizes as round 51
  produced 60 comparisons, 20 changed. Inspected 24 contact sheets
  including the 36-column four-line error and 50% allowance text.
  Chromium verified dimensions, zoom and the 298 historical routes.
  Local and HTTP copies matched byte for byte.

### Explicitly not claimed

The model checks vertical hit ranges, not text shaping or clipboard
contents. Tall usage dialogs retain the 30-row cap. Loading, short
usage and short memory content can still leave substantial space.
The captures do not verify provider data or all drag selections.

## Round 53 — workflow detail and mouse event inventory

The 32×12 and 36×12 renders had zero phase and zero agent hit areas
in each of five detail states. Short detail views now fit a column
heading and visible rows ahead of spacer lines. Counts and numbering
yield to phase names at narrow widths. The first compact pass also
affected empty and multiple-run lists. Restored those 12 samples to
exact cell equality with the baseline. All ten short detail samples
have two or three phase hits and one agent hit. Strengthened the
existing 32×12 renderer test to check the Research phase and agent a2.

- macOS arm64 Rust 1.97.1. The final instrumented run passed 63
  workflow tests. `cargo test --locked -p aster-pager --lib --
  --test-threads=1` passed 10,636, with four ignored cases passed
  separately using the same binary and `app::leader_cluster --ignored
  --test-threads=1`. This includes the checked access from round 52.
- `cargo fmt --all -- --check`, `cargo clippy --locked -p aster-pager
  --all-targets --no-deps`, `cargo check --locked --workspace --all-targets`
  and `git diff --check` passed. Other warnings remain. No Clippy
  diagnostic was found for the changed workflow or usage lines.
- `cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp`
  produced matching digest bb4d6126fe99aaa8f19413c099c99b6419746fbe.
  The round 43 PTY recovery case passed 1/1 with this pair.
- `tlc2.TLC -workers 1 -config WorkflowRows.cfg WorkflowRows.tla`
  checked 97,222 distinct states, 196,532 generated, zero remaining.
  The model checks selected-phase visibility under up/down movement
  with 5–40 body rows, optional status and 1–30 phases.
- Reopened aster-tui-review-53.html, SHA256
  19ffb5331e07f992bf3f9dc887ac4c3be58a6b1193ba3c89982c2a83d72b3bd9.
  42 comparisons cover seven states at 32×12, 36×12, 36×16,
  48×22, 80×24 and 120×40. 20 changed. Chromium verified zoom,
  dimensions and the 298 historical routes. Both distributed copies
  matched the generated HTML. The frozen macOS index records 308
  passed tests out of 314 identified, 182/187 with direct event
  references and 126/127 with same-module helper calls.

### Explicitly not claimed

The source index covers 718 pager Rust files, direct mouse event
paths, two manually traced imports and local free-function calls to
the identified helpers. It is not a complete dynamic call graph.
A hit rectangle is not proof of executing an action. The workflow
fixtures preserve the roster across statuses and do not simulate
real transitions. Long names and status messages can be ellipsized.
No guarantee is made for bodies under five rows. No release or
issue closure was performed.

## Round 54 — reset confirmation and empty usage notices

On macOS arm64 with Rust 1.97.1, captured the 13 ActiveModal variants
in temporary instrumented copies of aster-pager with the gallery54 test.
The fixtures exercised 32×12, 36×16, 48×22, 80×24 and 120×40.
Twelve branches used draw_active_modal, with regular and compact sizing.
EditConfirm is inactive and was rendered in isolation with both values
of the blocked flag. At 32 columns, the reset prompt lost its default
value. At 120×40, a single no-session line occupied a 30-row popup.

Wrapped the question above the settings list and bounded the empty
session notice to 12 rows. Retained the 30-row cap for loading data.
Compared 65 original pairs and 20 before/after pairs in Chromium.
17 of the 20 repair pairs changed. The two 32×12 usage pairs and the
48×22 regular reset pair already fit. The generator compared every
decoded cell with the captured buffer. The browser exercised all 85
pairs, zoom and 298 prior routes, without external requests or JS errors.
The file in Downloads and the HTTP copy of aster-tui-review-54.html
matched SHA256 b39977a0e092acd8ff76f6fc34e07df6f0b6276f62003037c575cb002e9688f9.

Ran tlc2.TLC -workers 1 -config ModalRows.cfg ModalRows.tla using
the checkout's Temurin and tla2tools 1.7.4. No invariant violation
in 235,200 distinct states. Bounds cover 1–40 body rows, 1–20 prompt
lines, 12–60 viewport rows and margins 0–2 for both height caps.

For the round 53 event inventory, ran cargo test --locked -p aster-pager
--lib -j 5 -- with the four Linux filters below and --test-threads=1
on Linux arm64 in the rust:1.97.1-bookworm container. All four passed.

- modifier_click_on_file_link_opens_via_our_handler
- unmodified_middle_down_reads_primary_once
- nonqualifying_mouse_events_do_not_read_primary
- empty_primary_preserves_original_middle_event

### Explicitly not claimed

The frozen inventory accounts for 308 macOS tests and four Linux tests
out of 314. Two local-workspace tests remain blocked by aster-shell
compilation. No physical mouse or system clipboard was used. This does
not cover every interaction, combination or platform. Fixtures cannot
prove reachability. TLC checks row arithmetic, not Rust equivalence or
text shaping. A question taller than the entire body still truncates.
The filter hint at narrow widths and excess space in tall pickers and
empty memory views remain open for review.

### Round 54 final checkout checks

- cargo test --locked -p aster-pager --lib -- no_session_notice narrow_reset_prompt --test-threads=1 passed 2/2. The tests click the last painted cell of the four reset shortcuts and the close shortcut on both empty session tabs. They assert the resulting dispatch ID or close outcome.
- cargo clippy --locked -p aster-pager --all-targets --no-deps initially rejected slicing and indexing the wrapped prompt. After switching to split_off, Clippy passed with unrelated warnings. Recapture in the instrumented copy reproduced all 20 repaired buffers cell for cell.
- cargo fmt --all -- --check, cargo check --locked --workspace --all-targets and git diff --check passed. Cargo reported future incompatibility warnings for block and proc-macro-error2.
- cargo test --locked -p aster-pager --lib -- --test-threads=1 passed 10,638 with four ignored. Running the same test executable with app::leader_cluster --ignored --test-threads=1 passed all four. The narrow picker resize and filter hit-region tests also passed. The trailing f in the filter label is a separate shortcut.
- cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp succeeded. Both --build-id values were aster-cli-pair-v1:28c6f2a368e9fb218ca3a0f6f66ba5a6d173c99f:aarch64-apple-darwin. With ASTER_TUI_BIN and ASTER_ACP_BIN set to this pair, the round 43 fullscreen PTY harness passed 1/1. This check does not establish a clean release build.

## Round 55 — memory notices

On macOS arm64 with Rust 1.97.1, compared four capability combinations,
six disabled reasons, a save failure and explicit fullscreen. Each ran in
regular and compact layout at 32×12, 48×22, 80×24 and 120×40. The
temporary gallery55 test called render_memory_modal with synthetic state.
At 32×12, a status could displace /dream and several disabled notices
ended mid-sentence. Three reasons advertised an unhandled s key and
the unknown reason recommended a disabled t key.

Measure wrapped Markdown at the painted width, reserve one status row,
and use a shorter notice when necessary. Shortened the scope explanation
after comparing the 48×22 fullscreen samples. At 120×40 the empty popup
with both capabilities went from 34 to 16 rows in regular layout and 40
to 14 in compact layout. Explicit fullscreen kept all 40. An initial test
assumed the last sentence would be on one row. It now verifies the entire
index clause across wraps.

- cargo test --locked -p aster-pager --lib -- --test-threads=1 passed
  10,642 with four ignored. Running that binary with app::leader_cluster
  --ignored --test-threads=1 passed the other four.
- cargo fmt --all -- --check and cargo clippy --locked -p aster-pager
  --all-targets --no-deps passed with existing warnings.
- cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp
  produced a matching aster-cli-pair-v1:0e082abebcb073dde3004348db7f742317b27070:aarch64-apple-darwin.
  The round 43 PTY test passed 1/1 with ASTER_TUI_BIN and ASTER_ACP_BIN
  set to the pair.
- tlc2.TLC -workers 1 -config MemoryNotice.cfg MemoryNotice.tla passed
  37,632 distinct states for viewport heights 12–60, footers 2–4, padding
  0–1 and measured rows 1–32. Checked status transitions and fullscreen.
- Verified every decoded cell in 96 before/after pairs. Reviewed contact
  sheets, exercised all pairs, zoom and 298 prior routes in Chromium.
  The SHA256 for the identical HTTP and Downloads copies of
  aster-tui-review-55.html is
  0c1e9d6fdc77e87ce369d36995e44ccfae6c4b850f0a4ed6d2d3315b6b0c1ede.

### Explicitly not claimed

TLC checks geometry for a measured row count. It does not prove the
Markdown parser or the Rust code. The frame matrix does not prove
request dispatch, permission handling, arbitrary size support or a
complete product audit. A transient pending toggle still advertised its
reverse action at this point.

## Round 56 — pending memory action

The waiting screen still advertised a reverse toggle although handle_browse
ignored it. Captured before, pending and rejected transitions in both
directions with and without a listing. Used gallery56 in an instrumented
copy of memory_modal.rs, regular and compact, at 32×12, 48×22, 80×24
and 120×40. Used a non-clickable progress label while the request is
outstanding and removed instructions to issue the unavailable command.

The 96 before/after pairs comprised 72 distinct visual pairs. Checked
the decoded cells against the source buffers and reviewed the contact
sheets. The 32 pending pairs changed. Every pending screen retained
fullscreen and close, and all other 64 pairs were cell-identical.
Chromium exercised the new pairs, zoom and all 298 earlier routes.
HTTP and Downloads copies of aster-tui-review-56.html matched SHA256
bd67af1c621ec48e5487f0d1ae60eec6827874159bd9038c102ab1b832568b84.

- cargo test --locked -p aster-pager --lib -- --test-threads=1 passed
  10,643 with four ignored. The same executable with app::leader_cluster
  --ignored --test-threads=1 passed all four. The new parent modal test
  dispatched both toggles from the painted label, verified absence of
  reverse toggle hits, switched fullscreen on and off, applied a failed
  result, checked the original action was clickable again, then closed.
- tlc2.TLC -workers 1 -config MemoryToggle.cfg MemoryToggle.tla checked
  22 distinct states. The model covers the pending guard, fullscreen
  changes, failure rollback and re-enabling the original action.
- cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp
  returned matching aster-cli-pair-v1:f0a57ac8896674fdce43471b0c4749b16235abbd:aarch64-apple-darwin.
  The round 43 PTY test passed 1/1 on this pair.

### Explicitly not claimed

The parent test injects an error result. It does not exercise persistent
storage or real network latency. The finite model does not prove the
renderer. The 96 cases overlap the previous empty-state samples and are
not additive coverage credits. The two local-workspace tests remain
blocked. No release or issue closure is established by this evidence.

### Native follow-up for rounds 55 and 56

- Both revisions passed cargo fmt --all -- --check, cargo clippy --locked
  -p aster-pager --all-targets --no-deps, cargo check --locked --workspace
  --all-targets and git diff --check. Clippy emitted existing warnings.
- cargo test --locked -p aster-acp --test shipped_tui_e2e --
  --test-threads=1 used the round 55 pair via ASTER_TUI_BIN and
  ASTER_ACP_BIN. 62 passed, 2 ignored, 0 failed in 346.72 s.
- With the same test executable and both variables pointing to the
  round 56 pair, --ignored --exact
  goal_setup::goal_setup_deadline_returns_control_and_preserves_the_goal
  --test-threads=1 passed 1/1 in 124.15 s. The filters
  shipped_tui_launch_resume_and_visible_commands,
  palette_rows_keep_the_declared_handler_description,
  session_controls::resume_command_opens_and_restores_the_selected_session
  and terminal_lifecycle:: passed 15/15 in 116.70 s with --test-threads=1.
- The 15 cases overlap the earlier suite. No full 64-case pass on one
  revision is claimed. The live DeepSeek case shipped_bound_goal_real_llm
  requires ASTER_CONFIG_FILE, which was unset. It was not run.

## Round 57 — model picker and compact modal comparisons

On macOS arm64, Rust 1.97.1, a 32×12 picker with twelve providers
wrapped into six tab rows and displayed zero models. The new layout
keeps the active tab in view, pages hidden rows by mouse and clears
tab targets on entry into effort selection. In the 120×40 two-provider
single-model case the popup shrank from 32 to 10 rows in both modes.

Six branches reread compact mode from scrollback, overriding the
capture input. All 30 affected round 54 comparisons were identical.
CommandPalette, ArgPicker, SessionPicker, DocPicker, DocViewer and
RememberNoteReview now use the caller's mode. The corrected 30/30
comparisons differ. The report flags the old samples.

- Temporary capture commands bash run initial and bash run retake
  executed gallery57 with --nocapture --test-threads=1. The final
  three focused regression tests passed. python3 report.py checked
  decoded frames against the capture rows. The 138 pairs comprise
  30 mode comparisons, 100 model comparisons across five sizes
  and two modes, and eight click transitions including 32×10.
  Reviewed comparison sheets and retakes. Chromium check.js reported
  no errors across 28 groups. routes.js traversed 298 historical entries.
  Downloads and HTTP copies matched aster-tui-review-57.html, SHA-256
  fb76a5562facd36a780add16dd42cbb5981cadccf71b7efe9351a596ebb482e4.
- cargo test --locked -p aster-pager --lib -- --test-threads=1
  passed 10,645 with four ignored. Rerun with --ignored passed 4/4.
  cargo fmt --all -- --check and cargo clippy --locked -p aster-pager
  --all-targets --no-deps passed with existing lint warnings.
- cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp
  produced matching --build-id values
  aster-cli-pair-v1:e975dd69c525240a4215b4ab2130eb326c7575d4:aarch64-apple-darwin.
  The tui_mouse_scroll_recovery_e2e PTY test passed 1/1.
- java -XX:+UseParallelGC -Xmx512m -cp "$jar" tlc2.TLC -metadir "$out"
  -workers 1 -config ProviderTabs.cfg ProviderTabs.tla with TLC 1.7.4
  generated 87,204 states and explored all 32,736 distinct states.
  The model checks active-row visibility, progress to adjacent hidden
  rows and space for three body rows for popup heights 10–40, footer
  heights 2–3 and 1–32 wrapped rows.
- cargo check --locked --workspace --all-targets passed with warnings.
  With ASTER_TUI_BIN and ASTER_ACP_BIN set to this pair, the round 56
  shipped_tui_e2e executable passed 16/16 in 123.25 s with
  --test-threads=1 shipped_tui_launch_resume_and_visible_commands
  palette_rows_keep_the_declared_handler_description
  session_controls::resume_command_opens_and_restores_the_selected_session
  terminal_lifecycle:: shipped_tui_xai_key_keeps_acl_model.

### Explicitly not claimed

The bounded model takes wrapped rows as input and does not prove Rust
text measurement or every tabbed view. The gallery counts are not a
component completion percentage. The two local-workspace cases, live
DeepSeek, the full shipped suite on this pair, non-macOS native runs,
issues 391–393 and publication remain unverified in this round.

## Round 58 — short usage dashboard and terminal click semantics

On macOS arm64 with Rust 1.97.1, a session with fields at 24×8 had
no visible body or tabs. At 32×10 its tab controls disappeared. This
dashboard can use one body row because it has no picker search field.
Short labels retain the six footer actions. A short session body uses
inline values without the duplicate heading and preserves copy payloads.
Page and wheel steps now respect the visible height.

- The temporary gallery58 harness ran via bash run initial and bash run
  final on copied sources. It recorded six states in two modes at 24×8,
  32×9, 32×10, 32×12, 36×16, 48×22 and 80×30. All 84 before/after
  pairs were reviewed, 40 differed. An intermediate 24×8 pass displayed
  the field label alone, prompting the inline value change.
- The first PTY observation returned during an incomplete repaint and
  was discarded. A loopback session with terminal replies and sustained
  reads confirmed footer Tab changed from Session info to Context usage
  after resizing to 32×12, 32×10, 24×8 and 80×30.
- Extending the existing PTY test reproduced an unconfirmed model
  completion. Typing the next command yielded Unknown model:
  mock/alt/session-info. A terminal trace showed the slash row populated
  the prompt while the status bar still showed mock/gpt. The regression
  now checks prompt completion, sends Enter and checks the active model
  on the status row. It then checks a one-row dashboard, consecutive
  wheel navigation and footer and hidden-tab clicks.
- python3 report.py checked decoded cell rows. Chromium check.js visited
  14 groups, including three PTY Tab comparisons and two model completion
  comparisons, and verified canvas sizes and zoom. routes.js walked 298
  earlier entries. All five PTY comparisons were visually reviewed.
  aster-tui-review-58.html SHA-256
  b81ba29ea1911bd401c15d1d3debe65838d25368bb89ead7604f751301736828
  matched the Downloads and HTTP copies.
- cargo test --locked -p aster-pager --lib -- --test-threads=1 passed
  10,646 cases. The four ignored leader cluster cases also passed with
  --ignored --test-threads=1. The capture helper is excluded.
- cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp
  produced a matched pair with --build-id
  aster-cli-pair-v1:f446924a910ad8e0da2431d903e0080a29db14e9:aarch64-apple-darwin.
- java -XX:+UseParallelGC -Xmx512m -cp "$jar" tlc2.TLC -metadir "$out"
  -workers 1 -config UsageViewport.cfg UsageViewport.tla with TLC 1.7.4
  generated 51,660 states and explored all 9,928 distinct states without
  error. The model checks for at least one body row and tab row and
  continuous forward/backward movement for a 40-line document, 8–30
  rows of popup height and 1–3 wrapped tab rows.
- With ASTER_TUI_BIN and ASTER_ACP_BIN pointing to this pair, cargo test
  --locked -p aster-acp --test tui_mouse_scroll_recovery_e2e --
  --test-threads=1 passed 1/1 in 7.62 s after the completion correction.
  cargo fmt --all -- --check, cargo check --locked --workspace
  --all-targets, cargo clippy --locked -p aster-pager --all-targets
  --no-deps, the equivalent Clippy command for aster-acp and git diff
  --check passed. Existing warnings remain. The source copies matched
  the final modal files after removing the temporary gallery function.

### Explicitly not claimed

The viewport model assumes a footer of 1–5 rows that leaves three
inner rows. It does not prove arbitrary shortcut packing, text width,
or another modal. The PTY comparisons retain text only and show the
bottom ten rows for model completion. Neither picker selection by one
click in the slash completer nor coverage of all terminal combinations
is claimed. The previous mouse index remains a historical snapshot.
This run does not establish local-workspace support, live provider
behavior, other native platforms, resolution of 391–393 or release.

## Round 59 — agent and persona controls, extensions, feedback

On macOS arm64 with Rust 1.97.1 the 24×8 persona list initially
painted six footer rows and no entries. The create form lost Scope,
the trace question clipped two choices and the extensions resize
notice lost its last letter. A source-copy run of the new tests
before the fix failed both narrow_persona_list_and_form_keep_clickable_rows_after_resize
and trace_click_moves_highlight_without_granting_consent.

- The tabbed renderer now honors the form's four required rows. Agent
  controls use their short keys under pressure. The persona fields
  use the rows painted by the last render for focus and the visible
  scope value has a separate toggle rectangle. The extensions fallback
  keeps the existing 36×12 minimum and prints a shorter notice.
- Trace choices accept pointer selection without deciding or sending.
  Enter remains the confirmation action. A trace step begins on
  FeedbackOnly. Short windows spend the spare footer row on content.
  Measured prompt and disclosure wrapping determine trace form height.
  Inspection of the first retake found an incomplete retry message,
  clipped draft guidance and excessive empty space below the trace
  choices. A later retake also exposed a clipped empty persona label.
- java -XX:+UseParallelGC -Xmx512m -cp "$jar" tlc2.TLC -metadir "$out"
  -workers 1 -config TraceSelection.cfg TraceSelection.tla with TLC
  1.7.4 generated 103,321 states and explored 984 distinct states.
  The model varies the first row from 0 through 40, visible choices
  from zero through three and pointer rows from 0 through 43. It
  checks that a decision change requires confirmation.
- The first error-state gallery showed selected-looking load failures
  and an ellipsized workflow notice with no actionable item. A 36×16
  comparison also exposed a regression where an outer margin replaced
  the full consent disclosure with a shorter line. Reclaimed that
  margin and added a two-mode full-disclosure check.
- An intermediate run failed workflows_tab_empty_shows_placeholder.
  The dedicated notice renderer had lost the existing workflow label
  cache. Restored the label and marked it non-selectable. The original
  cache assertion stays in place. The new test checks that notice
  wrapping leaves no item targets after a populated list.
- bash run initial and bash run release captured 210 original states
  and 324 final buffers through temporary gallery59 tests on source
  copies. After removing capture instrumentation all six touched
  pager sources matched the checkout. The seven capture helpers are
  excluded from product test counts. The final focused run had 262
  product tests plus seven helpers, all passing.
- python3 report.py checked reconstructed rows. There are 210
  before/after pairs at 24×8, 32×10, 36×12, 36×16, 48×22, 80×24
  and 120×40 across 15 scenarios and two modes. 76 pairs changed.
  Another 36 compare empty and failed data on six extension tabs,
  nine exercise trace clicks, six change draft selection by key and
  six click the form scope. Total 267 comparisons, 225 distinct
  visual pairs. Reviewed all sheets, then the changed retakes.
  Chromium check.js exercised 49 groups with dimension and zoom
  checks, no page errors and no HTTP requests. routes.js checked
  298 historical entries. SHA-256 for aster-tui-review-59.html
  782a76b9517aaa3f8676ce2bcc16f367fd008d690768c3e5a98d30620123aa00
  matched the Downloads and loopback HTTP copies.
- cargo test --locked -p aster-pager --lib -- --test-threads=1 passed
  10,651 cases. All four ignored tests passed separately with
  --ignored --test-threads=1. cargo fmt --all -- --check, cargo clippy
  --locked -p aster-pager --all-targets --no-deps and cargo check
  --locked --workspace --all-targets passed with existing warnings.
- cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp
  produced a matched pair with build ID
  aster-cli-pair-v1:dc55ddcf604501bfe6202ac56616b9d29788a5f2:aarch64-apple-darwin.
  With ASTER_TUI_BIN and ASTER_ACP_BIN pointing to the pair,
  target/debug/deps/tui_mouse_scroll_recovery_e2e-719817c32a4cd6ff
  --test-threads=1 passed 1/1 in 14.59 s.
- An additional PTY attempt timed out waiting for the persona form.
  A temporary variant of the same fixture entered /personas, /agents,
  /hooks, /plugins, /skills, /workflows and /feedback. All seven
  produced the Code backend unavailable message.

### Explicitly not claimed

The local mock session did not exercise the seven dialogs through
these commands. There was no live feedback submission. The model covers
trace choice and confirmation only. The gallery does not establish
arbitrary text lengths, every combination, local-workspace support,
other native platforms, resolution of 391–393 or release.

## Round 60 — Settings viewport and footer interaction

On macOS arm64 with Rust 1.97.1, the original 24×8 settings dialog
used its entire interior for shortcuts. The active setting and close
shortcut were absent. At 32×10 only one setting remained. The footer
now shortens labels under height pressure while retaining action IDs,
reserves space for the selected row and drops the idle search bar at
two rows. The chevron column already contains its own leading space.
Counting it twice clipped the exact-fit label in an intermediate PTY
run. The test timed out on Compact mode before the alignment fix.
A focused test then reproduced the clipped group text "Show contextua".
The group label and the last visible line of an incomplete expanded
description now indicate missing text with an ellipsis.

- cargo test --locked -p aster-pager --lib settings_modal --
  --test-threads=1 passed 199 cases. The defaults integration test
  originally seeded and expected page_flip_on_send=true despite the
  new opt-in default. Seed from UiConfig and independently require false
  for both the registry and the current value.
- From this directory, using the pinned tools in target/aster-formal-tools,
  java -XX:+UseParallelGC -Xmx512m -cp tla2tools-1.7.4.jar tlc2.TLC
  -workers 1 -metadir <temp>/model -config SettingsFooter.cfg
  SettingsFooter.tla checked 35,600 distinct static cases, 71,200
  generated, no invariant failures. Browse width 18–106, height 8–32,
  compact, locked, Vim and toggle flags. Checks cover button widths
  and body space including the tip threshold.
- cargo test --locked -p aster-pager --test settings_e2e --
  --test-threads=1 passed 279/279 after the cache correction (previously
  278/279). target/debug/deps/aster_pager-7428ea249a8f823e
  --test-threads=1 passed 10,653 cases, four ignored. All four passed
  separately with --ignored --test-threads=1.
- cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp
  produced matching build IDs on both executables
  aster-cli-pair-v1:5a31b7a57a60440f7fdbd4fc25ed975bb785e265:aarch64-apple-darwin.
  With ASTER_TUI_BIN and ASTER_ACP_BIN set to this pair, rustc
  --edition=2024 --test on tui_mouse_scroll_recovery_e2e.rs (support
  module path made absolute, Cargo-built externs) followed by
  native --test-threads=1 passed 1/1 in 8.81 s. The real PTY uses a
  loopback model fixture. It opens settings after the dashboard, resizes
  to 24×8, clicks down, wheels up over Fullscreen and clicks F2/Esc.
- Temporary PTY capture variants recorded 14 original, 6 intermediate
  and 84 final captures used in the offline report. Five sizes covered
  50 SGR footer clicks. Seven sizes covered initial view and wheel.
  The 14 final settings and wheel dialogs matched the intermediate
  cells exactly. The click series changed six dialog rows across six
  screens. Inspected those comparisons individually, including search.
  Reopening the embedded rows matched the source captures. Chromium
  checked 17 groups, 92 distinct comparisons, zoom and 298 historical
  entries without page errors or network requests on the new gallery.
  SHA-256 of aster-tui-review-60.html matched Downloads and loopback
  ee9cd181496d895313daddb7c914c062d54799fbc62e79d59787620bc1650ccb.
- cargo fmt --all -- --check, cargo clippy --locked -p aster-pager
  -p aster-acp --all-targets --no-deps, cargo check --locked --workspace
  --all-targets and git diff --check passed. Existing warnings include
  settings_e2e.rs:1752 where max(0) on an unsigned value is redundant.
  The follow-up is to remove that redundant call in the unrelated test.
- cargo test --locked -p aster-pager --lib --features local-workspace
  -- welcome_workspace_ --test-threads=1 stopped at 41 aster-shell
  compile errors including missing crate::gateway_bridge.

### Explicitly not claimed

The report replays terminal cells with browser fonts. It does not
measure native terminal pixels. Short windows still cannot display
all description text at once. Reset was cancelled. The model is limited
to the finite sizing inputs above. Two optional workspace interactions,
the seven unavailable backend commands from round 59, all combinations
of settings, complete Markdown and TUI coverage, native Windows/Linux
checks, closure of issues 391–393 and a published release remain unverified.

## Round 61 — Settings registry, clipped choices and numeric controls

On macOS arm64 with Rust 1.97.1, the screen mode picker selected
Fullscreen but rendered only Minimal at 80×24. At 24×8 the chooser
and integer editor could show only a footer. Moving to the last child
of contextual hints could leave the first child on screen instead.
The focused resize regression failed at 80×24 before the fix. An
intermediate layout also broke the height-two title and gap test.
The final version retains that gap, shortens the footer under pressure,
keeps room for choices ahead of optional descriptions, falls back to
one-line descriptions for oversized choices, and follows group focus.
Wheel events over visible entries in clipped choosers use the keyboard
navigation path. Full lists and events outside choices keep their
previous behavior.

- cargo test --locked -p aster-pager --lib settings_modal --
  --test-threads=1 passed 202/202. cargo test --locked -p aster-pager
  --test settings_e2e -- --test-threads=1 passed 279/279.
  target/debug/deps/aster_pager-7428ea249a8f823e --test-threads=1
  passed 10,656 tests and --ignored --test-threads=1 passed 4/4.
- cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp
  produced the pair with matching --build-id values
  aster-cli-pair-v1:ab5a16cd2a26c810ec77a061fb1f5ac198516898:aarch64-apple-darwin.
  With ASTER_TUI_BIN and ASTER_ACP_BIN pointing at this pair, the
  rustc --edition=2024 --test build of tui_mouse_scroll_recovery_e2e.rs
  using the same support path adjustment and Cargo dependencies as
  round 60 passed 1/1 in 7.94 s. A separate temporary fixture captured
  the same arrow and filter sequence with the round 60 and current
  pairs. It also clicked SSH wrap from on to off and wheeled up one
  item on the new pair. The six PTY comparisons use isolated state.
- A temporary Rust runner linked to the settings_e2e dependency set
  enumerated SettingsRegistry::defaults() with voice, REPORT_EVENT_TYPES
  and auto_mode_gate enabled. All 44 top-level keys and 8 group children
  were exercised at 24×8, 32×10, 36×12, 48×16, 80×24 and 100×36.
  Checked value-column clicks against Enter for 264 focused cases
  and each child click against Space for 48 cases. The earlier run
  without release events omitted voice_capture_mode. With the full
  fixture, 44 enum and 21 child focus hit rectangles were missing
  before the change and zero after. These checks do not detect
  oversized hit rectangles or guarantee readable text.
- From this directory, using target/aster-formal-tools, java
  -XX:+UseParallelGC -Xmx512m -cp tla2tools-1.7.4.jar tlc2.TLC
  -workers 1 -metadir <temp>/model -config SettingsChoices.cfg
  SettingsChoices.tla passed 23,504 distinct static states, 47,008
  generated. This model checks focus and bounds for 1–8 available
  rows, 1–4 choices of height 1–5 and an eight-child group.
- The browser opened aster-tui-review-61.html offline. Verified
  432 registry comparisons and six PTY pairs, row reconstruction,
  canvas sizes, zoom, 298 historical entries and no page errors or
  external requests. Inspected all six PTY comparisons, chooser and
  editor contact sheets and selected individual comparisons.
  Downloads and loopback copies matched SHA-256
  12f2b460aec204b3d4af8dfd7fa346c3fb8ae5dfef93bcbb1ff704c54964ee9b.
- cargo fmt --all -- --check, cargo clippy --locked -p aster-pager
  --all-targets --no-deps, cargo check --locked --workspace --all-targets
  and git diff --check passed. Existing Clippy findings include the
  loop at settings_modal/state.rs:495 that can use while let and the
  redundant max(0) at settings_e2e.rs:1752. Neither line changed here.

### Explicitly not claimed

At 24×8, a two-line setting can consume all description space when
expanded. The default_selected_permission browse value is invisible
with a 30-cell hit width starting at column 2 in a 24-cell window.
At 100×36 several short choosers have excessive unused height. These
are follow-ups. The registry fixture does not establish all enum
values, feature combinations, text lengths, native pixels or a visual
sign-off on every pair. Other native platforms, optional workspace
paths, complete TUI coverage, issues 391–393 and release remain open.

## Round 62 — Settings spacing, values and choice activation

On macOS arm64 with Rust 1.97.1 and default features, ran
`cargo test --locked -p aster-pager --lib -- settings_value_fits short_settings_choosers --test-threads=1`.
Both tests failed before the fix. A 30-cell value starting at column 2
exceeded a 20-cell list. At 100×36 the screen mode picker left a large
gap below its last choice. The initial fix missed compact mode after
a PTY resize. Extended the test to both modes and used fit_body_rows
for short enums, groups and integer editors except the width preview.
The enum renderer reuses the measured choices. Labelled footers retain
their original spacing because tightening all separators caused a real
24×8 Session Info wheel event to skip Shell version.

- The registry runner linked to the settings_e2e dependencies and used
  SettingsRegistry::defaults(), voice, REPORT_EVENT_TYPES and auto mode.
  It captured 44 top-level keys in browse and expanded states, 20 opens
  and 8 group children at each of 24×8, 32×10, 36×12, 48×16, 80×24
  and 100×36. The first four sizes used compact mode. Compared 264
  value clicks with Enter and 48 child clicks with Space. Across 696
  pairs the 39 missing description areas and 4 overflowing value hits
  fell to zero. Narrow labels and values can still show ellipses.
- The supplemental runner used Up and Down to focus each of 74 choices
  in 17 selectors. For each size in both modes the focused hit rectangle
  was visible, a first click on that choice preserved it and a second
  click returned the same outcome and mode as Enter. All 888 cases passed.
  This covers default model fixtures and does not exercise a live provider.
- An additional sweep checked 44 expanded settings at widths 24–36
  and heights 8–12 with both compact and Vim flags varied independently.
  All 11,440 cases had visible description text, a nonempty value hit
  within the list and no footer overlap.
- From this evidence directory ran
  `java -XX:+UseParallelGC -Xmx512m -cp "$t/tla2tools-1.7.4.jar" tlc2.TLC -workers 1 -metadir "$z/modelfinal" -config SettingsFooter.cfg SettingsFooter.tla`
  with the repository TLC tools and a temporary output directory.
  TLC found no error in 35,600 distinct configurations (71,200 generated).
  This checks browse footer wrapping and at least three available body
  rows for the bounded dimensions and flags in the model.
- Built with `cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp`.
  Both binaries reported fe04c73204e5103ed1162eb2899484968268b266
  for aarch64-apple-darwin. A temporary PTY scenario with isolated
  state and a loopback service passed 1/1 in 9.44 s. It clicked Down,
  Right and Enter at 24×8, resized to 100×36, opened the group and
  numeric editor, shrank to 24×8 and clicked F2/Esc to close.
  With ASTER_TUI_BIN and ASTER_ACP_BIN pointing to this pair, ran
  `tui_mouse_scroll_recovery_e2e.rs` via `rustc --edition=2024 --test`
  with Cargo-built dependencies and an absolute test support path.
  The unchanged mouse, resize, clear and SIGCONT scenario passed
  1/1 in 7.83 s after the earlier labelled-footer regression.
- `cargo test --locked -p aster-pager --test settings_e2e -- --test-threads=1`
  passed 279 tests. `cargo fmt --all -- --check` and
  `cargo clippy --locked -p aster-pager --all-targets --no-deps`
  were rerun. Existing findings include the while-let suggestion in
  settings_modal/state.rs:495 and redundant max(0) at settings_e2e.rs:1752.
- Offline aster-tui-review-62.html contains eight PTY pairs, 696
  registry comparisons (154 changed) and 444 normal versus compact
  choice comparisons. Reconstructed and compared source rows from
  the embedded data. Inspected the changed pairs and choice contact
  sheets and all eight PTY comparisons. Chromium exercised 70 groups,
  all 1,148 new pairs, dimensions, zoom and 298 historical routes.
  The new gallery had no page errors or network requests. The local
  HTTP response and Downloads copy matched SHA-256
  ede48fdce25afd293519ec1d3ae1ef3c13ffac17544a57cf7105412cdf06aaec.
- Grouping by setting, choice and size found 31 of 444 cases where
  compact mode showed fewer choices. These include theme (6 at 32),
  hunk_tracker_mode (3 at 36), auto_dark_theme and auto_light_theme
  (5 each at 48), render_mermaid (3 at 48), screen_mode, permission_mode
  and plan_mode (2 each at 48), and keep_text_selection (3 at 80).
  The focused choice remained visible. Review description, shortcut
  and wrapping costs together before changing the layout.
- `cargo test --locked -p aster-pager --lib -- settings_modal modal_window usage_modal --test-threads=1`
  passed 293 tests. The resulting aster_pager-7428ea249a8f823e test
  binary passed 10,658 tests with --test-threads=1 in 104.11 s and
  the remaining four with --ignored --test-threads=1 in 7.05 s.
  Formatting, Clippy, `cargo check --locked --workspace --all-targets`
  and `git diff --check` passed.

### Explicitly not claimed

No coverage claim for all UI combinations, long dynamic lists, native
terminal pixels, native Linux or Windows execution, or optional
local-workspace builds. The active ACP backend hides
default_selected_permission. Its values were verified in the component
fixture. Contact sheets support spacing review only. They cannot
establish every glyph or interaction. The bounded model does not
prove picker behavior. Issues 391–393 and publication remain open.

## Round 63 — Compact picker space and click persistence

On macOS arm64, Rust 1.97.1 with the default features,
`cargo test --locked -p aster-pager --lib -- compact_picker_keeps`
failed before the change. Theme at 32×10 displayed one choice instead
of two. The earlier 444 comparisons were matched by setting key,
focused index and dimensions. In 31 cases across nine selectors the
compact setting showed fewer choices. The layout now reserves choice
labels before wrapping descriptions and allocating the optional tip.
The one-row fallback uses the same layouts for paint and mouse hits.

- TLC initially found a counterexample with ten body rows before
  optional tip allocation, one choice, four description lines and no
  continuation lines. A real default_model render at 36×15 after the
  initial change dropped all four lines to display the tip. The header
  needs two choice rows even with one entry. The corrected tip budget
  reserves both, and a second regression test checks the description.
- With the repository's Temurin and TLC tools, ran
  `java -XX:+UseParallelGC -Xmx512m -cp "$t/tla2tools-1.7.4.jar" tlc2.TLC -workers 1 -metadir "$z/modelfinal" -config CompactPicker.cfg CompactPicker.tla`
  here with a temporary output directory. TLC found no violations
  in 124,124 distinct configurations (248,248 generated). The abstract
  input is 4–34 available rows after chrome and shortcuts, 0–10
  description lines, 1–26 choices, seven aggregate wrap costs and
  either tip policy. It checks the reserved rows and the minimum
  number of choices that fit, including the overflow indicator.
- `cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp`
  produced paired BUILD_ID a2c81f09865f4ac9aae8c5e8915b69d25c4a7e02
  on aarch64-apple-darwin. With ASTER_TUI_BIN and ASTER_ACP_BIN set
  to this pair, the unmodified tui_mouse_scroll_recovery_e2e scenario
  ran via `rustc --edition=2024 --test` with Cargo-built dependencies
  and the support path made absolute. It passed 1/1 in 10.02 s.
- Two additional temporary scenarios using the same PTY setup,
  temporary HOME and ASTER_HOME and a loopback mock service passed
  individually in 15.14 s and 9.56 s. The first exercised the 24×8
  footer and actual resizing to 48×16, 32×10, 80×24 and 36×12.
  Earlier harness attempts typed into a closed dialog and assumed
  Hunk tracker was discoverable on the ACP connection. The corrected
  scenario reopens Settings between searches and records the no-match
  page for that query. Only the component runner covered that selector.
  The second scenario verified the temporary config file after clicking
  Minimal once, cancelling, double-clicking Minimal and selecting
  Fullscreen followed by a click on Enter. The first two operations
  kept the original value. The other two wrote minimal and fullscreen.
- A temporary Rust runner expanded the comparison to widths 24, 25,
  28, 30, 32, 35, 36, 40, 44, 48, 50, 56, 64, 72, 80, 96 and 100
  and every height from 8 to 24. It found 139 further differences
  in 21,386 pairs, all in the 26-choice language picker at height 12.
  At 48×12, for example, the longer legend used three rows and left
  four options where the standard mode showed five. Compact pickers
  now shorten a multi-row legend if the options still require scrolling.
  A new test covers the six affected widths at a late list position.
- `java -XX:+UseParallelGC -Xmx512m -cp "$t/tla2tools-1.7.4.jar" tlc2.TLC -workers 1 -metadir "$z/footmodel" -config CompactPickerFooter.cfg CompactPickerFooter.tla`
  checked 83,096 distinct configurations (166,192 generated) without
  errors. Content widths 20–66, heights 8–24, both preview and consent
  settings and 1–26 choices were modeled. The footer checks include
  keeping at least four body rows and using no more rows than the
  short legend when the labels alone do not fit.
- `cargo test --locked -p aster-pager --lib -- settings_modal modal_window --test-threads=1`
  passed 260 tests. The resulting aster_pager-7428ea249a8f823e
  binary with --test-threads=1 passed 10,661 tests in 109.06 s and
  --ignored --test-threads=1 passed another 4 in 6.80 s.
  `cargo fmt --all -- --check` and
  `cargo clippy --locked -p aster-pager --all-targets --no-deps` passed.
  The pre-existing while-let and redundant max(0) suggestions in
  settings_modal/state.rs:495 and settings_e2e.rs:1752 remain.
- Ran the round 26 syn visitor with `rg --files -0 -g '*.rs'` on
  aster-pager/src. The scan parsed 719 files. All 299 signatures from
  round 36 still matched on path, owner, method name and mutable
  Buffer or Frame parameter. Five new functions were identified
  including render_enum_choices and four shared modal helpers.
- `cargo test --locked -p aster-pager --test settings_e2e -- --test-threads=1`
  passed 279 tests. A temporary Rust runner linked to its Cargo
  dependencies checked all 74 focused choices in 17 selectors at
  six sizes, with both compact settings. Across the 444 compact
  comparisons, 184 changed and 171 exposed additional choices. The
  31 earlier shortfalls fell to zero. Standard-mode rows were
  unchanged. The 156 extra compact language cases all improved from
  four to six visible languages. The 21,386-pair sweep now reports
  zero shortfalls, focus rectangles outside the viewport or focus
  rectangles overlapping the footer. The two main capture matrices
  also compared double-click on the current item against Enter,
  including returned actions and final modes (888 + 312 cases).
- `cargo check --locked --workspace --all-targets` passed. The linker
  reported a large unwind section and Cargo reported future
  incompatibilities for block 0.1.6 and proc-macro-error2 2.0.1.
- The offline aster-tui-review-63.html includes 653 comparisons
  in 32 groups. Reconstructed the embedded rows from the serialized
  gallery and compared them to the original terminal cells. Reviewed
  PTY pairs and contact sheets for the changed states, language sweep
  and 36 additional parent comparisons. All 360 shortcut rectangles
  in the 72 parent renders were nonempty and within bounds. Chromium
  exercised the comparison buttons, zoom, five new source routes
  and 298 historical links. No new gallery network request or page
  error occurred. The Downloads copy and local HTTP response were
  byte-identical to the reopened artifact with SHA-256
  64f188fc8f7c9afc010260e9781555588a5a2de1ea35f74f4786b8a7bf84103b.
- Parent review exposed a blank memory notice at 24×8 in standard
  mode. A temporary memory_modal runner tested 900 renders (24–48
  columns, 8–16 rows, both compact settings and both memory states).
  It reproduced 18 missing notices at 24–32 columns and height 8.
  The three shortcut rows plus the footer gap and top padding leave
  one row, below the render_memory_content two-row minimum. Also
  review unused space on wide loading pages against the need to
  keep tab and footer positions stable when data arrives.

### Explicitly not claimed

The memory notice and wide loading cases are open. The function
inventory includes test helpers and the empty default implementation.
Parent routes identify callers without proving direct execution counts
or coverage of every state. Screens were redrawn from terminal cells.
Contact sheets do not establish per-glyph visual acceptance. No live
provider catalog, all-platform verification, optional local-workspace
build, full application proof, issue closure or publication is claimed.

## Round 64 — Memory notices and dashboard height

On macOS arm64, Rust 1.97.1, the previous pager produced 18 blank
notices in 900 cases (24–48 columns, 8–16 rows, standard and compact,
enabled and disabled). All failures were standard mode at 8 rows and
24–32 columns. A 100×60 dashboard with one short result reserved a
30-row window. Both focused regressions failed before the changes.

- Budget the memory body before decorative gaps. The first fix exposed
  a truncated "Press t to turn it" above a save error at 24×8.
  Shorten by complete messages, including pending and disabled states.
  A sibling test exercises 980 combinations of width, available rows,
  reason, direction and pending flag. A second checks status and three
  shortcut actions at 100 layouts.
- Dashboard sizing uses the wrapped rows and actual tab packing.
  Short loading, failure and result pages share a 16-row target.
  Long results can grow to 30. The no-session notice retains 12.
  The 30-row centering regression uses 40 summary lines. The original
  short fixture has its own exact 16-row centering and transition test.
- From this directory ran the repository Temurin with
  `java -XX:+UseParallelGC -Xmx512m -cp "$t/tla2tools-1.7.4.jar" tlc2.TLC -workers 1 -metadir "$tmp/$name" -config "$name.cfg" "$name.tla"`
  for MemoryNotice (91,584 generated, 40,704 distinct), UsageViewport
  (51,660 generated, 9,928 distinct), and DashboardHeight (108,000
  generated, 54,000 distinct). No violations. MemoryNotice now includes
  heights 8–60. DashboardHeight checks bounded standalone layouts with
  16–60 rows, one to five footer lines, one to three tab rows, one to
  40 wrapped lines, and both density settings. The scroll model uses
  a fixed 40-row source.
- `cargo test --locked -p aster-pager --lib -- memory_modal usage_modal modal_window --test-threads=1`
  passed 143 tests. `cargo fmt --all -- --check` passed.
  The resulting aster_pager-7428ea249a8f823e test binary passed
  10,664 with --test-threads=1, plus four with --ignored
  --test-threads=1. `cargo test --locked -p aster-pager --test settings_e2e -- --test-threads=1`
  passed 279. `cargo clippy --locked -p aster-pager --all-targets --no-deps`
  and `cargo check --locked --workspace --all-targets` passed. Existing
  warnings include the linker unwind section size, 42 pager library
  warnings and future compatibility of block 0.1.6 and proc-macro-error2
  2.0.1. No Clippy finding named the five changed view files.
- Temporary rustc runners linked to the settings_e2e dependencies.
  There were zero missing notices in the 900-case rerun. Of 384
  before/after pairs for 12 states, 16 sizes and both density modes,
  118 changed. The interim and final fix differed on 57. Checked
  hit bounds across 21,672 additional renders (0–42 columns, 0–20 rows,
  both modes and the same 12 states). This includes empty dimensions.
- For the 384 final frames the initial click probe expected every
  shortcut to be enabled. Inspecting render_shortcuts identified the
  disabled arrows at scroll boundaries. Only ids 24 and 25 were
  disabled (232 up, 152 down). Dispatched a left press on each cell
  using handle_modal_mouse. Of 1,728 footer areas, 1,344 returned
  their action and the other 384 returned Unhandled. Checked 10,040
  footer cells, 1,920 close cells and 6,256 tab cells. Tab checks
  distinguish an active tab from a change.
  Separately rendered 64 memory transitions and disabled reasons.
  Checked 1,696 footer cells in 160 areas (144 enabled, 16 updating
  indicators) and 320 close cells.
- `cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp`
  produced matching BUILD_ID 80c2cb5fe442a4dda27ec5df2c8738df53266909
  on aarch64-apple-darwin. With ASTER_TUI_BIN and ASTER_ACP_BIN set
  to these binaries, the repository tui_mouse_scroll_recovery_e2e
  scenario compiled via rustc --edition=2024 --test using Cargo-built
  dependencies and an absolute support module path passed in 6.80 s.
  An additional PTY run with the loopback fixture captured /session-info
  at 100×36. The backend returns a text response for /memory and
  rejects /usage. Those PTY frames are excluded from the gallery.
- Repeated the round 26 syn scan using rg --files -0 on aster-pager/src
  (719 files, 304 mutable Buffer or Frame signatures). The inventory
  matches round 63. The offline gallery includes 384 component pairs,
  four intermediate comparisons, one PTY pair and 32 density pairs.
  Reopened the serialized row table, matched the source cells and
  exercised 421 comparisons and zoom in Chromium. No network requests
  or page errors were seen. Checked 298 historical links and inspected
  19 sheets plus intermediate and PTY pairs. The 100×36 PTY retained
  its fields and reduced the blank area above the footer by four rows.
  The Downloads copy of aster-tui-review-64.html and the localhost
  response matched the artifact byte for byte. SHA-256
  2983a13b2a87a9c157734e925341e73630734d9952d8f15aab2aacdf3b7b9ee0.

### Explicitly not claimed

The 24×8 loaded context screenshot still shows only the repeated
Context heading and a gap before scrolling. Short results keep some
unused space to limit motion. Long results can move the footer.
Mouse routing checks do not prove every downstream operation. Cell
redraws and contact sheets do not certify every native glyph. No
complete application, cross-platform, issue closure or release claim.

## Round 65 — Context summary on short terminals

In the prior 24×8 loaded screenshot, the tab already named the page.
The two body rows held only "Context" and a gap. The PTY reproduced
both rows and required a click on the lower scroll arrow to see token
counts. Split the scrollback heading from the shared breakdown. The tab
now opens at the totals. The scrollback retains its title and gap.

- On macOS arm64 with Rust 1.97.1, `cargo test --locked -p aster-pager --lib -- context_info usage_modal modal_window --test-threads=1`
  passed 132 tests, including the new resize and first-row test.
  `cargo test --locked -p aster-pager --test settings_e2e -- --test-threads=1`
  passed 279. `cargo fmt --all -- --check` passed.
- Extended UsageViewport from a constant 40 lines to lengths 1–40,
  including content shorter than the viewport. Checked scroll limits,
  visibility of the last line at the end, and progress without skipped
  rows for steps 1, 3 and 10. With repository Temurin,
  `java -XX:+UseParallelGC -Xmx512m -cp "$t/tla2tools-1.7.4.jar" tlc2.TLC -workers 1 -metadir "$tmp/model" -config UsageViewport.cfg UsageViewport.tla`
  passed with 777,488 generated and 162,087 distinct states.
- Temporary rustc component runners compared 10 context states on
  six terminal sizes in both layouts. Of 120 pairs, 86 changed.
  All 12 end-of-detail offsets fell by two rows. The 100×36 detail
  now fits without scrolling. Loading and error frames stayed identical.
  Reran the prior 384-frame matrix, click probe and 21,672 edge renders.
  All 352 non-grid comparisons retained their cells and hit counts.
- The aster_pager-7428ea249a8f823e binary passed 10,665 tests serially
  and four more with --ignored --test-threads=1. Both
  `cargo clippy --locked -p aster-pager --all-targets --no-deps` and
  `cargo check --locked --workspace --all-targets` passed. The round
  64 warnings persist. No Clippy finding named the changed files.
- `cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp`
  produced matching BUILD_ID 254b0298f6b5235c6b179e67ead106df5649638d
  for aarch64-apple-darwin. The round 64 rustc --test PTY procedure
  passed the mouse scroll recovery scenario in 7.75 s. A separate
  loopback scenario took 13.35 s. At 24×8, the first down arrow
  switches tabs. The lower arrow scrolls the viewport. Both up
  gestures restored the original visible text. The initial page
  now displays 1.2k / 128k tokens and 0.94%.
- Reconstructed all new gallery cells from the serialized report,
  checked 137 comparisons, zoom and 298 older links in Chromium.
  Reviewed seven sheets and the native first screen and scroll pair.
  No page errors or external requests in the new gallery. The full
  aster-tui-review-65.html has SHA-256
  6b8c8a533e9ee33b445d4c0b9a75b16ea1a9774839e37f4ef6fc9fd16f9ac1a5.
  A separate self-contained HTML embeds 558 comparison PNGs from
  rounds 64 and 65. Decoded all images, checked dimensions, toggled
  zoom and restored each in Chromium at 390 and 1440 pixels.
  The 23,208,890-byte aster-tui-review-64-65.html has SHA-256
  4f29d868b6b9c9d72c62e2094c1400f9df10c6c3dba02e26e59c51640c32487b.
  Both Downloads copies and local HTTP responses matched their sources.

### Explicitly not claimed

The formal model covers bounded viewport movement. It does not prove
rendering or gesture dispatch. PTY input used a local fixture. The PNGs
are cell redraws. Visual sheet review does not certify every glyph,
dynamic composition, Markdown input or terminal emulator. Native Linux
and Windows, all issue fixes, end-to-end release qualification and
publication remain unverified.

## Round 66 — Selection and Markdown on short terminals

On macOS arm64 with the pinned Rust 1.97.1 toolchain, a 24×8 PTY
showed Commands with no visible result before and after a down click.
Keyboard Shortcuts also lacked a visible row. The component capture
showed footer text and search hints sharing cells. At the same size
the regular note review hid the Markdown body entirely and the document
viewer showed just the heading.

- Repeated the round 26 syn scan over rg --files -0 on the pager src
  tree. The 719 files and 304 mutable Buffer or Frame signatures have
  the same inventory as round 63. This includes helpers and duplicate
  names. The deltas here cover 12 active modal variants and five
  additional states. EditConfirm has no active dispatch draw arm.
- In isolated copies of the pager sources with the round 54 capture
  hook, ran the gallery66 test with --nocapture --test-threads=1.
  Rendered the same 17 scenarios at 24×8, 26×9, 28×8, 32×10, 32×12,
  36×16, 48×22, 80×24 and 120×40 in both densities. The selection
  occurred in the visible hit map in 98/144 populated picker cases
  before and 144/144 after. Loading cases are excluded from that count.
- For the 306 final base cases, dispatched mouse down at the center
  of 1,814 reported control rectangles on fresh fixtures, including
  138 disabled controls. Separately dispatched 1,728 key events.
  The report lists the action and outcome. Active search takes text
  input, whereas its filter click requests a filter cycle. A close
  button may dismiss a dialog while Escape returns to the list.
  Selected tabs, existing focus and list boundaries can leave the
  display unchanged. The 758 click comparisons show changed frames
  where a modal remained open. Action results are recorded before
  execution by the outer application. Config writes use a temporary
  fixture.
- Ran Temurin 21 java -XX:+UseParallelGC -Xmx512m -cp tla2tools-1.7.4.jar
  tlc2.TLC -workers 1 -metadir <temporary-directory> -config NAME.cfg
  NAME.tla from this directory. PickerBody found the original split
  at footer width 24, height 8. The 28×8 model selector capture
  confirmed that both provider tabs had disappeared. Tightening the
  separator through width 24 restores both tabs. With the note case
  included, PickerBody checked 403,326 distinct states, SettingsFooter
  35,600 and CompactPickerFooter 83,096. All three queues finished
  empty without invariant violations.
- Compared rectangle bounds and pairwise intersections for footer
  controls, close buttons and tabs. Zero were out of bounds, empty
  or overlapping. The 72 enabled mouse/key result differences occurred
  on search, filter and close in the two search fixtures.
- cargo test --locked -p aster-pager --lib -- modals picker model_config
  shortcuts_help settings_modal modal_window --test-threads=1 passed
  653 tests. The same lib test executable with --test-threads=1
  passed 10,668 tests in 93.19 s. Running the four ignored tests
  separately passed in 6.36 s. cargo test --locked -p aster-pager
  --test settings_e2e -- --test-threads=1 passed 279 tests.
- cargo clippy --locked -p aster-pager --all-targets --no-deps
  completed with warnings, including 42 library warnings. The
  duplicate Changed arms in app/modals.rs and picker test warnings
  predate this round. No new finding appeared in these edits.
- cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp
  first failed at the final link with errno 28. Reclaimed 4.4 GB
  of old temporary audit executables and paired test binary archives,
  preserving captures, then rebuilt successfully. The macOS linker
  warned about the dependency deployment target and unwind table.
- The two debug --build-id results matched
  aster-cli-pair-v1:55ed46e14366845447c51dcc6fb3312534381585:aarch64-apple-darwin.
  Used ASTER_TUI_BIN and ASTER_ACP_BIN for the checked pair.
  Compiled the repository tui_mouse_scroll_recovery_e2e with rustc
  --edition=2024 --test and Cargo dependencies using the absolute
  support module path. The native PTY test passed in 14.99 s.
  A second PTY replay passed in 12.74 s with 16 before/after comparisons
  of Commands and Keyboard Shortcuts before and after SGR Down clicks
  at 24×8, 32×10, 48×16 and 80×24. The fixture uses a loopback provider.
- cargo check --locked --workspace --all-targets, cargo fmt --all
  -- --check and git diff --check passed. Existing warnings include
  future-incompatible code in block and proc-macro-error2.
- Reopened the serialized row table against its captured sources.
  Chromium exercised 34 groups containing 1,080 comparisons and zoom,
  plus 298 historical routes. The separate PNG HTML decoded all
  images and toggled zoom at 390 and 1,440 CSS pixels. No page error
  or external request was observed. Compared 26 thumbnail sheets,
  enlarged changed cases on six additional sheets and checked selected
  pairs at original size. Rechecked the two 80×24 pairs affected by
  live counters after rebuilding the pair. Downloads and local HTTP
  copies matched the source files byte for byte. SHA-256 values follow.
  - aster-tui-review-66.html
    9b1d937cb2a3310072d89eb4ea73f167d78f2ac5e402e630e7efcaeb8df11368
  - aster-tui-review-66-png.html
    f5eb9427f7a1bdca5672f03ad087320061b66f40efca269fead23b079e42e4e1

### Explicitly not claimed

The bounded checks model key widths and available rows. They do not
prove rendering, event handling or every possible combination. A
thumbnail pass does not certify every glyph. The large compact loading,
short document and model configuration views still have substantial
blank space. The real PTY fixtures do not cover every external action,
native Windows or Linux, every Markdown input, live providers or a
release. The full scope of issues 391–393 remains separate.

## Round 67 — short content in tall windows

On macOS arm64 with Rust 1.97.1, size the document, note, loading,
shortcuts and model configuration windows using their actual wrapped
rows. Keep the shortcut search anchored as filtering changes the list.
The long catalog fixture uses a separate ACL file to isolate edits.

- cargo test --locked -p aster-pager --lib -- modals picker model_config
  shortcuts_help settings_modal modal_window --test-threads=1 passed 655.
  The resulting executable passed 10,670 serial tests and 4 more with
  --ignored --test-threads=1. The settings_e2e target passed 279 serial tests.
- cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp
  produced matching aster-cli-pair-v1:9f1cda7ac6b454fe728263195959306c219c66c3:aarch64-apple-darwin.
  rustc --edition=2024 --test on tui_mouse_scroll_recovery_e2e.rs with
  absolute support path and Cargo dependencies passed one native PTY
  recovery test. A separate loopback PTY run passed. Opening shortcuts,
  clicking down, filtering /scr and clearing kept the bounds fixed at
  120×40, 80×24, 32×10 and 24×8. At 120×40 the height fell from 40 to 22.
- cargo clippy --locked -p aster-pager --all-targets --no-deps and
  cargo check --locked --workspace --all-targets passed with warnings.
  No new matching diagnostic identified. cargo fmt --all -- --check and
  git diff --check passed.
- java -cp tla2tools-1.7.4.jar tlc2.TLC -workers 1 -config ShortModal.cfg
  ShortModal.tla passed with 270,900 generated and 135,450 distinct
  combinations of height, padding, controls, margin and row count.
- 22 scenarios × 9 sizes × 2 densities yielded 396 comparisons.
  54 windows shrank. None grew. At 120×40 compact, maximum interior
  blank runs fell from 28 to 2 for documents and notes, 20 to 2 for
  configuration, 17 to 2 for loading and 19 to 1 for shortcuts. Long
  notes, documents and 60 models retained height 40. No overlap, blank
  or out-of-bounds target in 2,300 footer, tab and close rectangles.
  Dispatch unchanged for 2,072 enabled mouse and 2,214 keyboard events.
  90 mouse/key differences involved search behavior in three states.
- Chromium decoded 1,350 comparisons (396 base, 938 changed after click
  and 16 PTY) in 43 groups, including zoom, 390/1440 px and 298 historical
  routes. Inspected 385 new or changed pairs on 13 sheets with selected
  enlarged checks. The other 965 had identical cells to the prior round.
  Verified Downloads, target and loopback bytes for aster-tui-review-67.html
  (0a8624dc8292f059533d08d00c7c5d4552ffd6a8423097000b21aa9e4cb7de30)
  and aster-tui-review-67-png.html
  (9201cf45936742edb21e756cacf79e0a2fdfc4450ac827dedd02431f51e7de51).

### Explicitly not claimed

TLC checks a bounded height calculation. The footer inventory excludes
body controls. Thumbnail inspection cannot certify individual glyphs.
These checks do not establish all-component coverage or release readiness.

## Round 68 — model configuration body clicks

In the paired macOS arm64 loopback PTY at 100×32, the original
/config screen, + Add provider and + Add model had identical cell
buffers after SGR clicks. Only footer and close events were handled.
Record provider, field, tools badge and model header targets during
painting. Left button down calls the corresponding draft action.
Clear the targets on input or repaint and disable them during editing.

- Rust 1.97.1 cargo test --locked -p aster-pager --lib -- modals picker
  model_config shortcuts_help settings_modal modal_window --test-threads=1
  passed 657 tests. This includes checking disjoint visible rectangles
  for widths 24 through 120, a subsequent 5×3 resize, repeated clicks
  without repaint and unchanged ACL bytes. The same binary passed
  10,672 serial tests and 4 with --ignored. cargo test --locked -p
  aster-pager --test settings_e2e -- --test-threads=1 passed 279.
- cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp
  produced matching aster-cli-pair-v1:633ab91baf866550e24c04f83cce2eb1e41a1a5b:aarch64-apple-darwin.
  The native PTY recovery test from round 67 passed in 7.82 s.
  Separate loopback runs showed provider-2, then model-1 in edit mode.
  At 120×40 verified Codex draft selection, first tools badge off,
  URL edit and unchanged cells when clicking add during that edit,
  escape, heading add and resize to 36×16. No save was requested.
- cargo clippy --locked -p aster-pager --all-targets --no-deps and
  cargo check --locked --workspace --all-targets passed with warnings.
  Nested edit cursor conditionals predated this change. No new
  diagnostic identified on the added hit handling. cargo fmt --all
  -- --check and git diff --check passed.
- Temurin 21 java -cp tla2tools-1.7.4.jar tlc2.TLC -workers 1 -config
  ModelBody.cfg ModelBody.tla checked 53,550 generated and 16,065
  distinct states for disjoint badge and field spans and invalidation.
- Reviewed 11 PTY screenshot pairs individually. Chromium replayed
  both galleries without external HTTP requests or page errors,
  zoomed at 390 and 1440 px and verified 298 historical routes.
  The Downloads, target and loopback bytes matched for
  aster-tui-review-68.html
  (5caceea57595cab5c9781854f3752df764896fdff8a879b41bcfd9de6e600ab3)
  and aster-tui-review-68-png.html
  (e2b8a2910c13dcf16f4e563796ac9d1dcfb9924c9eb5cdbeed154dbf06cdb201).

### Explicitly not claimed

The model assumes measured cell widths and does not prove terminal
output or persistence. The PTY uses synthetic accounts and a local
service. Temporary paths and ports vary. At 36 columns a long URL was
silently clipped. The click tests do not cover every other modal.

## Round 69 — clipped configuration values and missing edit cursor

At 36×16 the original PTY showed the same clipped URL prefix at the end
of the value, after Unicode input, left, backspace and escape. There
was no cursor cell. The field now uses the shared LineEditor and its
grapheme viewport. Non-editing values use the pager truncation marker.

- macOS arm64 Rust 1.97.1. cargo test --locked -p aster-pager --lib --
  modals picker model_config shortcuts_help settings_modal modal_window
  --test-threads=1 passed 658. The executable passed 10,673 serial tests
  and 4 with --ignored. cargo test --locked -p aster-pager --test
  settings_e2e -- --test-threads=1 passed 279. cargo clippy --locked
  -p aster-pager --all-targets --no-deps passed with existing warnings.
  No diagnostic identified in the changed editor or its test.
- cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp
  produced matching aster-cli-pair-v1:c015fafaa54df4b1838ab95af1c6c687cfeec489:aarch64-apple-darwin.
  The round 67 native PTY recovery test passed in 7.83 s. The round 68
  add sequence passed in 4.03 s. The editor PTY replay took 6.12 s.
  Compared seven pairs at 100×32, 36×16 and 80×24. The end cursor was
  visible. After inserting 界 and e with U+0301, left then backspace
  removed 界 and preserved the accented letter. Escape restored the
  original URL, with an ellipsis at 36 columns and full text at 80.
- Temurin 21 java -cp tla2tools-1.7.4.jar tlc2.TLC -workers 1 -config
  ModelEditor.cfg ModelEditor.tla passed for 213,816 generated and
  106,908 distinct states. The bounded column model uses three origins,
  field widths 3..120, label widths 11 and 13 and 0..150 cells before
  the cursor. It assumes single-cell steps at the clipping boundary.
- Re-ran the round 26 syn visitor on 719 Rust files. All 304 mutable
  Buffer or Frame signatures including their owners matched round 63.
  Chromium checked seven pairs, zoom, 390/1440 px and 298 historical
  routes without page errors. Verified matching Downloads, target and
  loopback copies of aster-tui-review-69.html
  (c82bd74cbebe3880c73e52a2bdbe79c60446ddaa95bb1e9155a66faf4da026cf)
  and aster-tui-review-69-png.html
  (0150c315809c6f1acad7997f4f839831910adaa149246cdbfbd8d984991c53c4).

### Explicitly not claimed

The visitor includes helpers and excludes other kinds of rendering.
A signature match does not establish state or interaction coverage.
The column model does not prove Unicode segmentation. The PTY does not
exercise real account data, every grapheme, Windows or Linux.

## Combined checks after the ACP regression

cargo check --locked --workspace --all-targets passed with warnings.
The intermediate formatting check caught temporary tracing in
unattended_e2e.rs. After removing it, cargo fmt --all -- --check
and git diff --check passed.

## Round 71 — short modal and connector spacing

The 24×8 captures showed an empty memory preview and workflow list. Before the fix, `cargo test --locked -p aster-pager --lib short_terminal_keeps -- --test-threads=1` failed both new cases. Reserving height alone left one-letter workflow names (169 passed, one failed for workflows, memory_modal and modal_window). The picker now reserves three or four body rows, defers metadata on narrow lists and fits phase and agent information before the objective. The connector wait card gives the URL and copy control priority over whitespace and hints.

On macOS arm64, Rust 1.97.1, `cargo test --locked -p aster-pager --lib -- workflows memory_modal modal_window managed_connectors_wait extensions_modal --test-threads=1` passed 361. The same test executable passed 10,677 serially and 4 separately with --ignored. `cargo clippy --locked -p aster-pager --all-targets --no-deps` and `cargo check --locked --workspace --all-targets` completed with warnings. `cargo fmt --all -- --check` and `git diff --check` passed. Rebuilt CLI and ACP matched BUILD_ID 7c4f51b578d26034143b22b2418837830c1810e7. The native tui_mouse_scroll_recovery_e2e test passed once against that pair.

`java -XX:+UseParallelGC -Xmx512m -cp tla2tools-1.7.4.jar tlc2.TLC -workers 1 -config ShortPanels.cfg ShortPanels.tla` checked 124,740 generated and 62,370 distinct states without errors. The six cases cover the key-only footer branch, 20–64 columns, 8–18 rows, 0–2 padding and 0–6 initial footer rows.

Round 26's syntax visitor found 304 mutable Buffer/Frame signatures in 719 files, five more than round 36. The final rescan matched. Checked 298 historic routes and ten new direct trace links including all five additions. Temporary instrumented source copies ran 14 gallery71 probes per revision with --nocapture --test-threads=1. Reviewed 252 paired full buffers (14 contexts × nine sizes × two compact settings), 76 changed and 176 unchanged. Selected content checks across 162 cases went from 59 missing to zero. Reopened both offline artifacts, checked serialized rows, PNG decoding and browser widths 390 and 1440 after fixing long-name overflow.

- aster-tui-review-71.html SHA256 dd9b632e284a2d72454711696eb934076424164f839c7f8001a2cc159e296f89
- aster-tui-review-71-png.html SHA256 0dd6b7f5e36ce19487ae8a5bad8863481c843dd312a4d44d9e4a5b077ce7d49c

### Explicitly not claimed

The model bounds layout capacity only. Captured Rust buffers and helper traces do not establish interactive coverage. The Code backend rejected /workflows and /memory returned a zero-count text response, so neither populated dialog is verified through native commands. MCP input and shortcut detail remained clipped in short captures. No exhaustive state or cross-platform claim.

## Rounds 72 and 73 — MCP requests and keyboard help

A real 24×8 AgentViewLayout gave the MCP card six rows. Before the change some prompts produced zero hit rectangles. The card now reserves actions and the focused row before spacing. Short forms compact the title when needed, preserve full checkboxes and abbreviate required markers. A height-only attempt passed 39 focused cases but still showed a single opening bracket at 24×8. The narrow column test covers that defect. Keyboard help had only a title or key above the footer. It now reserves room for the first help line and wraps again if the fitted width changed.

Isolated test copies ran gallery72 and gallery73 via `aster_pager-audit --nocapture --test-threads=1 gallery72` and the corresponding gallery73 filter, each passing one driver per revision. Captured full buffers after return. Compared every pair on contact sheets and enlarged selected narrow examples. MCP (ten contexts × eight sizes) changed 52/80. Both action rectangles were present in 57/80 before and 80/80 after. The intended field or option appeared in 22/48 before and 48/48 after. Keyboard help (six contexts × two densities × eight sizes) changed 21/96. Checked serialized rows, zoom, 298 historical links and all decoded PNGs at 390 and 1440 CSS pixels in Chromium. Downloads and local HTTP responses matched the source files.

- aster-tui-review-72.html SHA256 4a3eb6daabf4e2b0fb17a9bdd5b69666bb5bc77bc50fd9224d58a71323f015ff
- aster-tui-review-72-png.html SHA256 bf068f4a1daa551e704a1e3ea1b87340bebfc084182e7a737cefc599a884bdcd
- aster-tui-review-73.html SHA256 d30a663b82115f89f7b4093167e37e7ff7be7803f0361822575800eee5ed64e1
- aster-tui-review-73-png.html SHA256 80041912c5bad75c7fb2fe900f313a27495a2c56dedae6228bcce782313cb8ce

Ran `java -XX:+UseParallelGC -Xmx512m -cp tla2tools-1.7.4.jar tlc2.TLC -workers 1 -config NAME.cfg NAME.tla` with ElicitationRows (67,200 generated, 33,600 distinct) and ShortcutDetail (17,784 generated, 8,892 distinct). Both completed without errors. These check vertical capacity for 6–40 card rows and the scrolling four-line help case at 20–76 content columns and 8–20 rows respectively. The initial concurrent compiler, linker and workspace runs exhausted temporary storage. Removed obsolete review binaries and failed objects before retrying.

On macOS arm64 Rust 1.97.1, `cargo test --locked -p aster-pager --lib -- elicitation shortcuts_help modal_window --test-threads=1` passed 176 including a real handler dispatch from the painted second field, invalid submit and decline targets. The resulting binary passed 10,682 serially plus 4 with --ignored. `cargo clippy --locked -p aster-pager --all-targets --no-deps` and `cargo check --locked --workspace --all-targets` passed with warnings (including a pre-existing collapsible conditional in elicitation_view/state.rs:308). `cargo fmt --all -- --check` and `git diff --check` passed. The 304-entry syntax inventory matched again.

`cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp` yielded matching pair identity bc1e4d12333630c9f6526f47eeb68e8c8bad869c. The local PTY command probe passed. Running tui_mouse_scroll_recovery_e2e against those binaries first timed out waiting for SECOND-REPLY with HISTORY-LINE-095 and the bottom arrow visible. Three successive unmodified reruns passed in 7.88, 7.95 and 9.17 seconds. The initial failure is unresolved.

### Explicitly not claimed

No proof of scroll reliability under load, all button dispatch paths, successful external web consent, complete TUI state or Markdown coverage, native Linux or Windows, issue closure or release. Of 17 historical intermediate captures, 12 still lack subsequent full-parent trace links.

## Round 74 — wrapped tips, foreground contrast and announcement space

In the isolated pager, `aster_pager-audit --nocapture --test-threads=1 gallery74` passed three capture drivers per revision. The first critical fixture incorrectly requested a one-row banner. Discarded that comparison and used session_banner_height for both sides. The retained matrix covers 54 persistent and 54 temporary tips (six strings × nine widths), 16 welcome screens and 24 agent frames. The traced baseline missed the final text in 12 tips and three welcome screens. Another three critical messages were cut off by the duplicate hide command. Contact sheets exposed a separate failure: the 54 plain temporary tips and eight plain agent notices contained the expected text with identical foreground and background.

Both height and painting now use pager wrapping. Welcome uses the actual compact inset and reserves the hint column. Unstyled temporary spans inherit a visible foreground and styled spans retain their color. The critical command yields to a message preview while the hide button retains its target. Rechecked all 148 paired buffers including eight contact sheets and enlarged narrow examples. The final revision changed 87 pairs. The visible marker audit excludes equal foreground/background cells. Missing markers fell from 80 to zero. These checks cover selected text, not full visual acceptance. Three previously intermediate signatures now link to complete parent frames. Chromium decoded all PNGs at 390 and 1440 pixels, exercised zoom, 298 historical routes and 13 trace links. Both Download copies matched HTTP and source bytes.

- aster-tui-review-74.html SHA256 622752e95074f5b6503030a850ed64ad3a7816f83da65345a644c693180122c4
- aster-tui-review-74-png.html SHA256 82961f5c6b848c173e76a12b35d4a9114441a6cea8bee18e0f500fa70346b1e5

`java -XX:+UseParallelGC -Xmx512m -cp tla2tools-1.7.4.jar tlc2.TLC -workers 1 -config CriticalHint.cfg CriticalHint.tla` passed 57,596 generated and 28,798 distinct states for column budgets with widths 2–120, message widths 0–120 and both dismissibility states. The model checks hint and message capacity, not glyph painting.

On macOS arm64, Rust 1.97.1, `cargo test --locked -p aster-pager --lib -- tips:: welcome:: banner_draw_path ephemeral_tip announcements --test-threads=1` passed 240. The resulting executable passed 10,685 serially plus four with --ignored. `cargo clippy --locked -p aster-pager --all-targets --no-deps` and `cargo check --locked --workspace --all-targets` finished with warnings. The first formatting check found a multiline call in announcements.rs. Applied rustfmt before the combined rerun.

### Explicitly not claimed

The 304 signatures remained unchanged over 721 Rust files. Nine intermediate captures still lacked complete parent trace links. Narrow welcome screenshots revealed a cropped logo, addressed separately. No claim of exhaustive states, complete button dispatch, native PTY reliability, cross-platform verification or publication.

## Round 75 — stacked welcome, task list and dock

The final 24-column welcome capture from round 74 showed the right side of the logo missing. The stacked column now uses the actual art width as well as available height. The new test exercises the widths immediately below and at the compact and full boundaries (19, 20, 30, 31). The 16-column task pane previously showed only timing and actions. An intermediate pass still left only one name character and an ellipsis. The final overlay keeps the spinner, at least three label columns and complete action cells when they fit. It drops line counts and timing before the label. At the smallest fitting width it omits the gap. When even three name columns and the buttons cannot coexist, the background task overlay leaves out the action group.

The isolated gallery75 filter ran two baseline drivers plus the 16 round-74 welcome frames, and three final drivers. Compared 116 pairs (60 dock, 40 tasks, 16 welcome) across nine contact sheets and enlarged narrow examples. 27 changed, including elapsed time, task order and logo shimmer changes. In each revision 14/60 dock cases exposed a stop rect. All 84 painted stop cells matched the hit rectangles and the other cases exposed no stop rect. The direct dispatch test exercises every visible column and adjacent row activation. Verified 298 historic and 15 trace links, including new links to 24 dock and 40 task parent frames. Reopened all 116 PNGs in Chromium at 390 and 1440 CSS pixels. Downloads and HTTP bodies matched both offline sources.

- aster-tui-review-75.html SHA256 d0779cf54e9eb3b2e64adb0e010fef52cbe866d635458bdffcf0a8d3cd67286d
- aster-tui-review-75-png.html SHA256 3364baee0f2c37ee5a91a559432d7a5022285fa64dd60df2dad9e526d2333ac7

`java -XX:+UseParallelGC -Xmx512m -cp tla2tools-1.7.4.jar tlc2.TLC -workers 1 -config TaskOverlay.cfg TaskOverlay.tla` passed 116,160 generated and 58,080 distinct states. This checks column capacity for 0–120 available columns, buttons consuming 3 or 6 columns, 1–16 duration columns and 0–14 badge columns. The final syntax scan of 723 Rust files matched the previous 304 signatures.

On macOS arm64 with Rust 1.97.1, `cargo test --locked -p aster-pager --lib -- tips:: welcome:: banner_draw_path ephemeral_tip announcements dock:: dock_input tasks_pane:: --test-threads=1` passed 405 tests. Running the same test binary with `--test-threads=1` passed 10,687 with 4 ignored. Running it with `--ignored --test-threads=1` passed those 4. `cargo clippy --locked -p aster-pager --all-targets --no-deps` passed with warnings including the unchanged identical branches in tasks_pane.rs:542. `cargo check --locked --workspace --all-targets`, `cargo fmt --all -- --check` and `git diff --check` passed.

`cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp` produced matching BUILD_ID aster-cli-pair-v1:c6c18085b8bdeef7df7a7214311c9613379e43d8:aarch64-apple-darwin. The PTY command probe (session-info, usage, memory and 24×8 resize) passed in 9.04 seconds. Built crates/code/acp/tests/tui_mouse_scroll_recovery_e2e.rs using `rustc --edition=2024 --test` with Cargo dependencies and just the support module path adjusted. With ASTER_TUI_BIN and ASTER_ACP_BIN pointing at that pair, the test passed four consecutive times (11.36, 9.17, 7.92 and 7.29 seconds).

### Explicitly not claimed

Seven of the original 17 intermediate-only records still need complete parent captures. This does not establish exhaustive component combinations, Markdown coverage or button dispatch. The earlier intermittent SECOND-REPLY timeout remains unexplained. No other native platforms, full-system proof, issue resolution or release claimed.

## Round 76 — history selection and session header

The full-page AgentView.draw fixture exposed partial Dashboard labels at 6 and 8 columns. At 12 columns the button also occupied the right margin. AgentStatusBar previously clamped only the start position, then registered every item's nominal rectangle. Both callers (the session header and dashboard chips) now reserve each separator with its item, skip entries that cannot fit, and align the retained group on the right. The regression resizes one session through 14, 8, 6, 10, 11, 12, 13 and 14 columns. The first test incorrectly counted the 11 character label alone. The compact layout also reserves a column on either side. After correcting the test the 12/13 boundary passed.

Ran the isolated pager test build with `--nocapture --test-threads=1 gallery76`. The initial raw mouse probe did not exercise the production wheel route and was discarded. The final capture used AgentView.handle_scroll(-3, width/2, 6) followed by a redraw 50 times per width. At 12, 16, 22, 24, 26, 32, 48, 80 and 120 columns initial scroll offsets 63, 33, 26, 26, 25, 26, 24, 23 and 23 all reached 0. For the 27 copy and 18 enlarge targets the glyph, hover foreground and left-click action all matched. When disabled, neither target was registered. Cropped selection tops suppress the corner buttons.

Reviewed 96 pairs in 12 contact sheets, including 6 before/after header comparisons, and enlarged narrow examples. Traced render_char_buttons, fill_bg_spaces, SlashController::highlight_scrollback and paint_scrollback through the complete parent. Checked the 298 historic buttons and 19 trace links, including the four new ones. Reopened all 96 PNGs at 390 and 1440 CSS pixels in Chromium. The Downloads copies and HTTP responses matched the original files byte for byte.

- aster-tui-review-76.html SHA256 5c51e83070b3512c7a6d6ab3e412191e9b049a1b79b8e166d9411ce89e0a6621
- aster-tui-review-76-png.html SHA256 1cd2ef55a5dbdad35402582ef24c64666bac4c7def0fadf7128461df700082ba

`java -XX:+UseParallelGC -Xmx512m -cp tla2tools-1.7.4.jar tlc2.TLC -workers 1 -config StatusItems.cfg StatusItems.tla` passed with 123,904 generated and 61,952 distinct states for 0–120 columns and three items drawn from eight widths. The separate gallery76_bars test ran the real status renderer on the same 61,952 combinations at a nonzero origin and checked symbol coverage, hit geometry, separation and right alignment.

On macOS arm64 with Rust 1.97.1, `cargo test --locked -p aster-pager --lib -- agent_status:: header_tests:: dashboard:: selected_reply_buttons scroll_granularity_tests slash::highlight:: --test-threads=1` passed 892. The same test binary with `--test-threads=1` passed 10,688 with 4 ignored. With `--ignored --test-threads=1` it passed those 4. `cargo clippy --locked -p aster-pager --all-targets --no-deps` passed with warnings outside the changed files.

`cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp` produced paired BUILD_ID aster-cli-pair-v1:c9d4d45d2587fc86af1be16c71fcb8117e849df3:aarch64-apple-darwin with a linker warning on compact unwind size. The session-info, usage and memory PTY probe including a resize to 24×8 passed in 9.55 seconds. Built crates/code/acp/tests/tui_mouse_scroll_recovery_e2e.rs using `rustc --edition=2024 --test` with Cargo dependencies and the support path adjusted. ASTER_TUI_BIN and ASTER_ACP_BIN pointed at that pair. The recovery test passed in 11.42 seconds.

`cargo check --locked --workspace --all-targets`, `cargo fmt --all -- --check` and `git diff --check` passed.

### Explicitly not claimed

Three original intermediate records still lack complete parent traces (dropdown_chrome_items, reserve_chips and split_provider_tab_row). Extreme 6–8 column screens still have too little room for readable conversation content. No exhaustive Markdown, button or configuration coverage, OS clipboard confirmation, resolution of the earlier intermittent timeout, other native platforms, full-system proof, issue closure or release claimed.

## Round 77 — Dashboard titles, provider selection and Minimal dropdowns

The baseline gallery77 driver called render_dashboard on 10 terminal sizes (16×12 through 120×36) with 12 synthetic sessions. Five providers each advertised the same three display names. Only the first provider showed matches. The last provider had no selectable menu in all ten sizes. Of 219 attempts at painted tab columns, 115 returned DashboardAttach, 31 opened the location picker, 41 were unchanged and 32 changed the selection. These repeated clicks used the last painted geometry without intervening repaint.

The model picker now uses the catalog ID when the canonical display name is ambiguous. An exact ID wins over another entry's label. Dashboard reuses the prompt's click handling and shields the underlying rows and header with the painted panel rectangle. File search also caps the panel above its anchor. In the final gallery both first and last providers had tabs at all ten sizes. Moving to each painted tab column cleared underlying row, delete and location hover. All 442 clicks returned Changed with the intended provider index. A persistent test selects a duplicate name and verifies the provider-qualified command, plus inert borders and gaps.

The first screenshot pass exposed vertical one-character help at 16 columns. Narrow slash lists now prioritize labels when the description budget falls below eight columns. The first line and wrapped lines share a one-column gap. The final Dashboard gallery changed seven command-menu frames compared with the intermediate pass. The other 50 frames were cell-identical. The task-count comparison uses real task, monitor and scheduled-loop fixtures and compares normal and hover states, not two builds.

Minimal previously dropped the entire dropdown at 24×12. Cap the item count to the space below the prompt minus borders before synchronizing the visible window. Completion paint, hover, and click use the visible height. The initial Minimal run passed 107 of 108. The resume test compared every cell correctly but assumed an end cursor at x=13 even when the shared search bar selected its compact label. It now checks the original query at x=8 and both edge-fitting and horizontally scrolled cases at x=13, including complete emoji and combining graphemes.

The local mock PTY probe adapted crates/code/acp/tests/tui_mouse_scroll_recovery_e2e.rs with --minimal, verified no alternate screen, and captured slash, /mo, and Down at 88×34, 48×20, 32×16, 24×12 and 100×30. The last selection was /compact-mode at every size, compared with no visible selection at 24×12 before the fix. Linked the 15 real PTY comparisons to dropdown_chrome_items using the unique live.rs → overlay.rs → minimal/api.rs route and visible menu output. The other two links use instrumented render_dashboard traces through reserve_chips and split_provider_tab_row. The syntax rescan of 723 pager source files matched all 304 previous signatures. All 17 former intermediate-only rows have parent links. One empty implementation remains separate.

Reviewed the 65 pairs in eight contact sheets and enlarged narrow cases. Chromium checked the 298 original navigation buttons, 22 trace links, zoom, all 65 images and 390/1440 pixel layouts. Downloads and local HTTP bodies matched both files.

- aster-tui-review-77.html SHA256 222c84a80c4f953a5a91e1b79780f7d8eb833c32a5913033d2c1eea9d15b9e75
- aster-tui-review-77-png.html SHA256 c9ac8b5c9e7df6ae446f091ddfb900bceb566dc9f966f4e5119a6618f14aedda

`java -XX:+UseParallelGC -Xmx512m -cp tla2tools-1.7.4.jar tlc2.TLC -workers 1 -config DropdownViewport.cfg DropdownViewport.tla` passed with 203,840 generated and 101,920 distinct states. Scope covers the completion viewport's selected index, row mapping and bounds for 0–48 available rows and 1–64 entries.

On macOS arm64 with Rust 1.97.1 and Studio initialized, `cargo test --locked -p aster-pager --lib -- agent_status:: dashboard:: completion_dropdown:: model_provider model_dropdown slash::commands::model:: model_state:: --test-threads=1` passed 912 tests before the final help layout change. The recompiled instrumented gallery binary passed 887 focused tests after the change. `cargo test --locked -p aster-pager-minimal --lib -- --test-threads=1` passed all 108 after the cursor test correction. The initial Minimal dependency build was interrupted for disk pressure and the first CLI link failed with errno 28. Archived and byte-checked 108 temporary source snapshots, removed obsolete build intermediates and retried.

`cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp` produced matching BUILD_ID aster-cli-pair-v1:645b13c5d280280431720422bbdb4867d8fe7097:aarch64-apple-darwin with the compact unwind size warning. The Minimal PTY sequence passed in 13.99s. The repository's crates/code/acp/tests/tui_mouse_scroll_recovery_e2e.rs compiled via `rustc --edition=2024 --test` with Cargo dependencies and support path adjusted, using ASTER_TUI_BIN and ASTER_ACP_BIN for that pair, passed in 10.52s. `cargo clippy --locked -p aster-pager -p aster-pager-minimal --all-targets --no-deps` passed with existing warnings including model.rs:65 (collapsible if) and dashboard/state.rs:944 (sort_by_key). `cargo check --locked --workspace --all-targets`, `cargo fmt --all -- --check` and `git diff --check` passed.

The final uninstrumented `cargo test --locked -p aster-pager --lib -- --test-threads=1` passed 10,690 with 4 ignored. Running that same executable with `--ignored --test-threads=1` passed those 4.

### Explicitly not claimed

The 24×12 and 32×16 Minimal help footer still clips at the right edge. The 24×12 /mo and Down captures each reserve seven item rows but paint only five. Follow up on the full-width height calculation versus the narrower row budget after scrollbar reservation. No exhaustive Markdown or button/state coverage, other native targets, full-system proof, resolution of Core/ACP issues, commit or release claimed.

## Round 78 — Compact menus, list bounds and wheel history

macOS arm64 with the initialized Studio checkout, pinned Rust 1.97.1,
default package features. The real CLI and ACP used a temporary home,
a local mock service, portable-pty and vt100. Built using
`cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp`.
The first menu captures use the preceding round's executable. At
24×12 the five filtered commands occupied seven rows. The help that
triggered a scrollbar disappeared when the scrollbar took two columns.
Choose compact mode once using the smaller potential width. In the
first fix 25 and 26 columns still left a lone e in configure. The
minimum description budget is now ten cells. In compact mode the
rightmost cell of each item is selectable when the list fits.

The temporary Minimal PTY driver used the setup from
`crates/code/acp/tests/tui_mouse_scroll_recovery_e2e.rs` and sent slash,
mo, Down, Escape and Ctrl+U at 20 sizes from 12×10 through 100×30.
The 27–31 column comparisons start with the intermediate build
136f04ed4a720be1e871cb53b0989c6962bdc0eb. Other baselines used the
round 77 pair. The updated pair 9fedb8f2f3673a833ebde04afe94e336d7d9d67a
changed 45 of 60 comparisons. Counted blank rows between divider and
last nonempty footer across the captures. The total fell from eight to
zero. All 60 updated footers ended with a complete Esc or Esc cancel.
Inspected /resume and /mcps at six sizes. Sending command text and Enter
separately avoided capturing the pending input. The Code backend explicitly
rejects /mcps. These six pairs show that response alongside /resume.

For the fullscreen wheel check, sent SGR mouse wheel input over the
middle of a 95-line reply. Retained the changed screens in both directions.
At 88×34 used one notch per step. At 48×20 the first attempt stopped
after 200 steps and detected 60 unbroken markers. At 32×16 a single-line
wait timed out due to wrapping. Replayed the three narrower sizes with
two notches per step, a limit of 1,200 and wrapped text matching.
The timestamp separates HISTORY-LINE- and 001 at 32×16. Inspected both
rows together and counted distinct markers in the captured message
foreground on each individual screen, excluding timestamps. All 95
appeared in each direction at each size. Up/down captures numbered
183/178 at 24×12, 234/233 at 32×16, 107/105 at 48×20 and 73/70 at
88×34. The report uses the start, middle and end of each traversal.
The 1,183 recorded screens do not constitute 1,183 interaction cases.

The original session title clipped to Resume sess at 12 columns.
`cargo test --locked -p aster-pager-minimal --lib short_panels_respect`
failed because a small ceiling still reserved five rows. The intermediate
pair fcbe83f9e5917f2994f6fa55b9880cc563ec8d75 respected the ceiling but
lost the selected item at 12×4 and 16×5. The revised layout drops the
divider and then the secondary row before sacrificing the last list row.
A focused search at three available rows occupies the title position.

Temurin 21 with tla2tools 1.7.4 ran
`java -XX:+UseParallelGC -Xmx512m -cp tla2tools-1.7.4.jar tlc2.TLC -workers 1 -config NAME.cfg NAME.tla`
with isolated metadata directories. CompactPicker passed 93,120 generated
and 46,560 distinct states. MinimalList passed 191,100 generated and
95,550 distinct states. These are bounded geometry checks over column
budgets and vertical capacity.

`cargo test --locked -p aster-pager --lib -- --test-threads=1` passed
10,690 tests. Running the same test binary with `--ignored --test-threads=1`
passed its four ignored tests. After the list changes,
`cargo test --locked -p aster-pager-minimal --lib -- --test-threads=1`
passed 111 tests. The pager source inventory matched round 77 on
comparison of sorted scanner output across 723 Rust files.

The last pair reported matching BUILD_ID
`aster-cli-pair-v1:455a5b02eb65f08a48b1c7537a7e4ecfe4f84baf:aarch64-apple-darwin`.
Built the native `tui_mouse_scroll_recovery_e2e.rs` via
`rustc --edition=2024 --test` with the absolute support module path
and Cargo dependencies. Ran the resulting executable with the paired
ASTER_TUI_BIN and ASTER_ACP_BIN and `--test-threads=1`. One passed in
6.55 seconds. All eight final /resume captures had a selected item and
Esc. The 12×4 and 16×5 views now preserve the item above the footer.
The remaining non-panel scenarios used the builds identified above.

`cargo clippy --locked -p aster-pager -p aster-pager-minimal --all-targets --no-deps`,
`cargo check --locked --workspace --all-targets`,
`cargo fmt --all -- --check` and `git diff --check` passed. Existing
warnings include guards across await in headless/missing_sidecar_tests.rs
and future compatibility notices for block and proc-macro-error2.

Reviewed 90 screenshot pairs across ten contact sheets and enlarged
selected narrow examples. Chromium decoded 90 pairs at both 390 and
1440 pixels and checked zoom, 298 historical navigation controls and
22 source links. Reopened the embedded data and compared the rows to
the original JSON. Downloads and HTTP copies matched byte for byte.

- aster-tui-review-78.html SHA256 4d285f021b321d522e65ce22c6cda279ae0d303191257aedc42f54d1a31be094
- aster-tui-review-78-png.html SHA256 769dae0a6e689aa78d9758e88eb4ae918398d63afd93f7c97fc0a35cf20d85e6

### Explicitly not claimed

Minimal disables mouse capture by design. Footer hints refer to keys.
The fullscreen fixture used a single assistant reply and a local service.
The wheel checks do not establish long-session behavior with concurrent
streaming, all terminal emulators or every possible rendering. MCP
component tests do not establish live MCP panel access with Code.
At very narrow widths some status text and previous welcome content
are still clipped. No claim of exhaustive Markdown and button dispatch
coverage, native Linux or Windows execution, publication or issue closure.

## Round 79 — Minimal footer and Markdown width

macOS arm64, Rust 1.97.1, default features. The short Minimal footer
previously painted fragments of commands and split separators. At four
columns an incomplete help hint made the footer less useful. Budget the
whole field with its separator and use a shorter command or mode label
when available. The 19 idle and 19 shell pairs use real PTY cell captures
from builds 455a5b02eb65f08a48b1c7537a7e4ecfe4f84baf and
aee0b6e57fdf67a6d71a2e7a0ccc67a5e02e6e98.

The highlighted inline HTML test failed before changing the parser to
decorate the original inline range. The code fence width test failed at
six columns before using the actual available width. The first margin
rule split the word flowchart at 12 columns in an existing Mermaid test
(10,690 passed, one failed, four ignored). Reduce padding until at least
12 columns remain for code, or use the entire available width if narrower.
Check copy reconstruction and skip an empty first wrap range when an
indented literal token can start on the same line.

- `cargo test --locked -p aster-markdown --lib` passed 534 tests.
- `cargo test --locked -p aster-pager-render --lib -- --test-threads=1`
  passed 1,228 tests including indentation and copy round trips.
- `cargo test --locked -p aster-pager --lib -- mermaid_preview_waits_for_the_fence_and_refits_the_same_message narrow_fences_keep_every_code_character_inside_the_card --test-threads=1`
  passed both tests after the margin adjustment.
- For each model, from the evidence directory with a separate temporary
  state directory, `java -XX:+UseParallelGC -Xmx512m -cp "$TLA_JAR" tlc2.TLC -workers 1 -metadir "$STATE" -config "$MODEL.cfg" "$MODEL.tla"`
  used Temurin 21 and tla2tools 1.7.4. InlineFields explored 324,513
  distinct states, CodeCardWidth 402,402. Both bounded geometry checks
  completed without invariant violations.
- `cargo test --locked -p aster-pager --lib -- --test-threads=1` passed
  10,691 tests. Running that same executable with
  `--ignored --test-threads=1` passed the remaining four.
- `cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp`
  produced matching aarch64-apple-darwin IDs
  8eebfaf6bbf578d45dc9de58b1a18493fabf2f65. Using that pair and the
  local mock, the eight Markdown PTY inputs completed at 88, 48, 32
  and 24 columns by 46 rows. With ASTER_TUI_BIN and ASTER_ACP_BIN
  pointing to that pair, the rustc --edition=2024 --test build of
  crates/code/acp/tests/tui_mouse_scroll_recovery_e2e.rs (absolute
  support module path) passed one test with --test-threads=1 in 10.46s.
  This checks history movement, scrollbar, return to tail, context,
  resize and recovery on the local PTY.
- `cargo test --locked -p aster-pager-minimal --lib -- --test-threads=1`
  passed 113 tests.
- `cargo clippy --locked -p aster-pager -p aster-pager-minimal -p aster-pager-render -p aster-markdown --all-targets --no-deps`
  exited successfully with warnings. No diagnostic identified in the
  changed lines for this round. Separate findings include the table
  comparator in parse.rs at 2124 (consider sort_by_key) and guards
  across await in headless/missing_sidecar_tests.rs at 58 and 90
  (review test serialization before changing their lifetime).

- `cargo check --locked --workspace --all-targets` passed with warnings.
  `cargo fmt --all -- --check` and `git diff --check` passed.

The six-crate syn inventory contains 854 Rust files, 358 signatures
with mutable Buffer or Frame, 40 MouseEvent functions, 36 HitArea
fields, 60 control variants and 24 page or mode variants. Nineteen
HitArea entries link to passing action checks of varying depth. The
three queue actions use separate 80 by 6 mouse tests in app/mouse.rs.
The parser replay observed each of the 46 distinct explicit event or
tag paths with the same inputs, independently of the PTY captures.
Chromium opened both offline documents. The quick gallery decoded
70 pairs in ten groups at 390 and 1440 CSS pixels. The full report
matched the input cell rows and all 108 Markdown example links routed
to their groups. Reviewed contact sheets and enlarged selected pairs.
The local HTTP responses matched the Downloads files byte for byte.

- aster-tui-review-79.html SHA256
  d1ddccaec2344ec38c72dc8c5af4d9dc7a35f6747aabbfbd6be0b30355bfb32f
- aster-tui-review-79-png.html SHA256
  b69005a44060aefc4accc84becdda62939480e20627755df6b20aeddc923fc7b

### Explicitly not claimed

The inventory includes tests and default implementations. It does
not establish exhaustive state, overlay, platform or click coverage.
The other 17 fields include potentially inactive targets. Injected
coordinates cannot prove alignment. The models do not verify the
Rust programs. The clock can still narrow the text at 32 columns,
and the Minimal welcome can clip. A separate links replay emitted
all five complete woman-technologist sequences on the wire while
VT100 retained only the first emoji and joiner. Gallery cells cannot
prove native font rendering. No Windows or Linux execution, release
or issue closure is claimed for this round.

## Round 80 — Closing panes and identifying plugins

macOS arm64, Rust 1.97.1, default features. Two new tests failed
before the fix. After a task pane closed, its old close rectangle
survived the next draw. A child takeover kept its previous target
when the terminal shrank to 8 by 4. Clear the hit and hover state
when these controls cease to render, including child exit.
At 22 columns the plugin action could display Install twice without
the name, or truncate the retry description to Couldn't. Prefer the
name over fragments of the surrounding sentence.

- `cargo test --locked -p aster-pager --lib painted_close_target -- --test-threads=1`
  failed both tests before the fix and passed both afterward.
- `cargo test --locked -p aster-pager --lib -- painted_plugin_actions agent_view::cta:: --test-threads=1`
  passed 25 tests. The plugin test drives install, retry and dismiss
  at 22 and 80 columns, checks the visible name, resulting state and
  number of pending effects. No installation is executed.
- Temurin 21 and tla2tools 1.7.4 with
  `java -XX:+UseParallelGC -Xmx512m -cp "$TLA_JAR" tlc2.TLC -workers 1 -metadir "$STATE" -config PluginRow.cfg PluginRow.tla`
  explored 96,480 distinct states without invariant violations
  for two action widths, 0 through 200 columns and 1 through 240
  columns of name text.
- Isolated copies of the real pager test renderer produced 133
  panel comparisons and 63 plugin comparisons. The 7 blank child
  shrink states have separate recorded target transitions. Before
  remediation each of the 7 task exits and 7 child exits retained
  the old rectangle. The corresponding post-fix logs all show None.
  All 63 plugin pairs retained identical action geometry. The 42
  hover frames differed from their corresponding normal frames.
  Reviewed contact sheets and enlarged selected narrow layouts.
  Chromium decoded all 196 pairs at 390 and 1440 CSS pixels,
  exercised the full gallery, 108 Markdown links and 298 older
  routes. The HTTP responses matched the offline Downloads copies.
- aster-tui-review-80.html SHA256
  1cad703d63d90c5ac6c6e37ff77e85e58e9babaefb530b1479036a118620da2a
- aster-tui-review-80-png.html SHA256
  f01ee662506121be801e5f34ae9b4f357d444de5d059884ac7ccd1daeeb85f7f
- Re-ran the exact test binary from the plugin run with
  `--test-threads=1` and then `--ignored --test-threads=1`.
  10,694 regular and four ignored tests passed.
  `cargo test --locked -p aster-pager-minimal --lib -- --test-threads=1`
  passed 113. `cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp`
  produced matching pair ID 63a532bbfc05696b25990a0f9a0d98a8fb33c38c.
  The same PTY recovery test as round 79 passed in 8.58 seconds.
- `cargo clippy --locked -p aster-pager --all-targets --no-deps` and
  `cargo check --locked --workspace --all-targets` passed with warnings.
  No diagnostic found in this round's changes. Earlier headless
  test guard warnings remain.
- `cargo fmt --all -- --check` and `git diff --check` passed.

### Explicitly not claimed

Six more HitArea fields now have action evidence, for 25 of 36 fields
in the round 79 inventory. This does not measure all controls or states.
Rows too short to paint their pane may still have no close button.
The smallest plugin rows cannot display a full name alongside both
buttons. The model checks arithmetic only. No native Windows or Linux
run, live plugin installation, issue closure or release is claimed.

## Round 81 — Status actions, question scroll and history navigation

macOS arm64, Rust 1.97.1, default features. The goal overlay kept its
old hit rectangle after dismissal. The plan approval label reset hover
before reading it on every draw. At 40 by 16 the question scrollbar
had a single cell, whose only click mapped to the top. Use an endpoint
arrow in one cell and retain the drag path for longer tracks.
A focused test then caught a transient 32 instead of 31 after clicking
the bottom of a 32-option list. The fixed freeform row was included
in the scrollable extent. Exclude it consistently from track painting,
wheel bounds and click offsets.

- `cargo test --locked -p aster-pager --lib -- goal_close_retires_hover plan_feedback_status_retains_hover --test-threads=1`
  passed two tests. Adding the one-row test exposed the extra row
  before redraw (two passed, one failed).
- Temurin 21 and tla2tools 1.7.4 with
  `java -XX:+UseParallelGC -Xmx512m -cp "$TLA_JAR" tlc2.TLC -workers 1 -metadir "$STATE" -config QuestionEndpoints.cfg QuestionEndpoints.tla`
  verified 80,199 distinct states. The model covers a one-cell
  track with 2 to 400 option lines and every valid starting offset.
- With the extent correction, the same Cargo filter plus
  `single_row_question_scrollbar question_scroll` passed 3 tests.
  The resulting lib test binary with `--test-threads=1` passed 10,697
  tests and skipped four. All four passed with `--ignored --test-threads=1`.
- `cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp`
  produced matching IDs ending in c71d556f28bda5da359ba8517882616240a88596:aarch64-apple-darwin.
  Compiled the ACP tui_mouse_scroll_recovery_e2e.rs test via
  `rustc --edition=2024 --test` with the support module path resolved,
  set ASTER_TUI_BIN and ASTER_ACP_BIN to that pair and ran
  `--test-threads=1`. One native PTY test passed (6.91 s).
- `cargo check --locked --workspace --all-targets`,
  `cargo clippy --locked -p aster-pager --all-targets --no-deps`,
  `cargo fmt --all -- --check` and `git diff --check` passed.
  Warnings remain outside the changed lines.
- Chromium reopened 9 groups of 18 pairs each. The embedded PNG
  edition loaded 162 pairs at both 390 and 1440 CSS pixels.
  SHA256 for aster-tui-review-81.html is
  37bfcaed34b9c0b76109cf61e52869a1110a847ac5736da4b15ff583b7c09b63
  and for aster-tui-review-81-png.html is
  285e1fd94b77239fd0744f8e3153214c81263cd7ebe57fd5aa3fd6ebe84a155f.

### Explicitly not claimed

The 34 linked HitArea fields have varying evidence depths. No clicks
claimed for hit_credits or hit_subagent_close. Clipboard recording in
the isolated renderer replaces native delivery. This model does not
prove the Rust implementation or general history navigation. Native
Windows and Linux behavior and complete visual coverage remain open.

## Round 82 and 83 — constrained question layouts and plan status

At 40×16 the button covered the copy hint. At 32×14 it interrupted
the navigation label, and at 20×10 the plan approval status ended in
“pla”. Round 82 budgets complete shortcut groups before painting
the submit button and shortens the plan label together with its hit
rectangle. At 20×10 this exposed an action with no visible question.
At 32×14 the header still had zero selectable options. Round 83
reclaims both footer spacer rows first and gives the blocking card
priority if one option and its sticky input still do not fit. At
40×16 the original padded footer and single-line scroll control remain.

- Round 82 ran `cargo test --locked -p aster-pager --lib -- compact_plan_status single_row_question_scrollbar question_scroll --test-threads=1`
  with 2 passes. The same test binary passed 10,698 with four
  ignored, then all four with `--ignored --test-threads=1`.
  The paired build and PTY procedure from round 81 passed one case
  in 7.41 s. The pager Clippy command from round 81 completed with
  warnings. The tree advanced during the workspace checks.
- Round 83 added `compact_question fullscreen_question_panel` to
  the filter, with 5 passes. At 20×10 and 32×14 the painted
  single-cell control advanced from offset zero to 33 and 31
  respectively. The narrowest labels wrap across more visual lines.
- `java -XX:+UseParallelGC -Xmx512m -cp "$TLA_JAR" tlc2.TLC -workers 1 -metadir "$STATE" -config QuestionFooter.cfg QuestionFooter.tla`
  checked 229,600 distinct states with no errors for requested body
  sizes 1–20, available rows 0–40, widths 11–150, buttons 12 or 14.
- Each offline gallery was reopened in Chromium with 9 groups of
  18 comparisons at 390 and 1440 CSS pixels. Focused visual checks
  used approval hover and question initial and post-click pairs.
  SHA256 in full HTML then PNG HTML order, per round
  - 82 ffd948ad14d7b627c6089a6e052beb4485f8829c6f0cdd47a79c1b649851e9f4
    and 5ae46b7e7635f44c1c76d48aaa1c8f0bf202184163b39b1d7b5b0f1b389707cd
  - 83 d05dd72e4ab9ce1ce91f5317a2bfadeca0467f7f7eac6a20af1c0965e065628b
    and e63de732d9d1237465d978c4d40d5abdcef834e94f4b2fd8fe61ab685a0cedda

### Explicitly not claimed

The model covers allocation requests with enough intrinsic content
for an option and excludes final clipping by an undersized terminal.
The galleries repeat the same controls across revisions, with the same
clipboard substitution. They do not count as additional controls.
The freeform placeholder and goal summary still clipped in round 83.

The round 83 lib binary passed 10,699 regular and 4 explicitly
ignored tests in separate serial runs. The workspace all-target
check, formatting and diff checks started by the round 82 pipeline
completed successfully in the changing checkout.

## Round 84 — freeform answer and goal summary

Round 83 showed “Type yo” and “Type your answer he” on the fixed
freeform row. At 32 columns, the goal overlay cut both the executing
phase and elapsed time mid-word. Use shorter complete placeholders,
truncate filled previews to the cell width and drop redundant goal
labels when the full status and timing strings do not fit.

- macOS arm64, Rust 1.97.1. The isolated build caught a borrow where
  truncate_line consumes the line. After correction the two capture
  fixtures ran. The 20, 32 and 40 column screenshots show “Other”,
  “Type answer” and “Type your answer here”. At 32 columns the
  goal detail retains “Active · Executing” and “0 tokens · 0s”.
- `cargo test --locked -p aster-pager --lib -- compact_goal_detail compact_question compact_plan_status fullscreen_question_panel single_row_question_scrollbar question_scroll --test-threads=1`
  passed all 6. The elapsed time assertion checks for a numeric
  value to avoid relying on a test completing within one second.
- Replayed the round 79 syn scan across the same six crates and
  854 source files. Only five new HitArea clear calls differ.
  No changes to the 358 render signatures, 36 hit fields, 40
  mouse handlers, 60 control variants or 24 modal and mode variants.
- Chromium reopened both galleries. The standalone PNG document
  decoded 162 pairs in nine groups at 390 and 1440 CSS pixels.
  HTTP and Downloads copies matched the generated documents.
  SHA256 for aster-tui-review-84.html
  35161d9398fd0ad44a9b3028930f1162f4dbc18449bd2e7fa7775765f0609ac8
  and aster-tui-review-84-png.html
  713ccb671e0f969779c0f168b2f4bffaf6f347cb811a76844f9f4ff07a166eb6.
- Serial runs of the same lib test executable passed 10,700 regular
  cases and all four with `--ignored --test-threads=1`. The paired
  build and PTY procedure from round 81 passed one case in 6.99 s.
  Both BUILD_IDs ended in
  a7ef4dc3bc289af362edcf2d0a68355d139260fa:aarch64-apple-darwin.
  The Clippy and workspace all-target commands from round 81 passed
  with warnings, none pointing to the new lines. Chromium routed
  108 Markdown examples in the downloaded full document.

### Explicitly not claimed

No universal coverage percentage follows from these counts. Repeated
sizes, incidental redraws and loading traces do not establish that all
buttons and overlays have been exercised. The PTY test uses a local
provider and only checks its scroll, resize, mouse and recovery paths.
At 20 columns long option labels still wrap or use an ellipsis.

The round 84 `cargo fmt --all -- --check` and `git diff --check`
completed successfully.

## Round 85 — extension confirmation mouse paths

The initial direct-action probe used synthetic row indices. Its MCP
and plugin badges appeared on section headers. Discarded that gallery.
For delivery, rendered the original list first and clicked each painted
entry shortcut. The badge now follows alpha or my-plugin on row one.
No production change was needed for this fixture discrepancy.

- Used an isolated copy of the pager with the existing
  extensions_modal_confirmation_tests fixtures, modal footer click
  helper and cell recorder. Ran `aster_pager-audit --nocapture --test-threads=1 gallery85`
  with temporary HOME and REVIEW_FRAMES. One probe passed with 50
  sequences. The five cases cover MCP removal, local plugin uninstall,
  marketplace uninstall, source removal and hook removal at 36×16,
  40×18, 60×20, 80×24 and 108×36. Each used a fresh state for
  confirmation and cancellation. Opening never dispatched the action.
  Cancel dismissed 25 prompts without dispatch. The other 25 returned
  the expected typed action with the original target and pending row.
- Checked equality of the initial list and prompt in both branches.
  Chromium reopened 75 transition pairs in five groups. The offline
  PNG report decoded, zoomed and restored each at 390 and 1440 CSS
  pixels. Reviewed narrow pairs at full size including both corrected
  badge positions. HTTP and Downloads copies matched generated HTML.
- aster-tui-review-85.html SHA256
  25e4a51fdf831aa2f472d532fc8be0fcfee11551072b1b83454f8ea86336f9eb
  and aster-tui-review-85-png.html SHA256
  b9f2621c1de03afeccc098cf5ff01ade526d5ee7ee6834c504b10c66d50f23aa.

### Explicitly not claimed

Selection was set by the fixture. Actual removal, server replies and
secondary server prompts were not executed. This covers the four
ConfirmationAction variants for the listed paths, not every plugin
operation or platform. Some secondary metadata elides at 36 columns.

## Rounds 86 and 87 — extension lists and stable validation

The isolated capture ran `aster_pager-audit --nocapture --test-threads=1 gallery86`
on each revision with temporary HOME, a synthetic completion file
and the same 36×16, 40×18, 60×20, 80×24 and 108×36 screens.
Each run passed both probes. A fresh render supplied the last column
of each footer button, tab or filter target. The list fixtures cover
16 selection and data states across all six extension tabs. Four
forms exercise required field errors, cancellation, completion or
field navigation and valid submission. All 730 corresponding mouse
records matched, including coordinates and returned actions. The
80 closures are log-only. Of the remaining 650 comparisons, 80
had unchanged cells, so only the result log indicates the action.

The original renderer moved the field labels in all 20 invalid
submission cases. MCP at 36 columns also cut the URL placeholder
after an opening bracket. Fit the fields independently of validation,
reuse the first empty required label when there is no spare row,
and otherwise use the remaining space below the fields. Mark clipped
placeholders and validation text with grapheme-aware ellipses.

- macOS arm64, Rust 1.97.1. `cargo test --locked -p aster-pager --lib -- extension_validation narrow_form_viewport extensions_footer extension_footer --test-threads=1`
  first passed six and failed one (36×16 moved from row 5 to 4).
  All seven passed after the fix. The same executable passed
  10,701 regular tests with four ignored and all four when run
  separately with `--ignored --test-threads=1`.
- The paired build and PTY test from round 81 passed one native
  recovery test in 8.11 s.
- Temurin 21, tla2tools 1.7.4,
  `java -XX:+UseParallelGC -Xmx512m -cp "$TLA_JAR" tlc2.TLC -workers 1 -metadir "$STATE" -config ExtensionForm.cfg ExtensionForm.tla`
  checked 788 distinct states from 394 initial states, including
  toggling validation at 4–200 rows for one and two fields.
- Chromium opened both full documents. PNG editions decoded and
  zoomed at 390 and 1440 CSS pixels, with 650 and 120 comparisons.
  Examined narrow list and form pairs, including the error states
  of all four forms, field changes and completion. Compared every
  cell row for all 20 validation pairs. Only the error row changed
  on each repaired screen. HTTP copies matched Downloads.
- SHA256 in full HTML then PNG HTML order
  - 86 cf76bb6c2f790a1cc20c7a96626704d510e97465b7e6a437fafe7cbfb80cc2ea
    and f4741bc7d9418be5e5cfea5566c2ad98d44a9f483c7d0c0e25e2bf7e60a6e98d
  - 87 6e89ef3c3e2467f1f6d85b406ce2fdfe8b56845a61abe6f473587c9d64fddd94
    and d310038512b8ac7a77700dd96d507baf19a9fdcb377ea23a76fc195e67919322.

### Explicitly not claimed

The model assumes the first field is required as in these forms.
It checks vertical allocation, not the entire Rust or terminal stack.
The mouse tests do not execute external plugin operations. The pre-fix
round 86 gallery remains available for comparison. Native Windows and
Linux behavior and universal state combinations are not established.

Round 87 verification completed with matching CLI and ACP IDs ending
in 1a81bc7c0c9194140d6c41a3d9b468101f7dfa0d:aarch64-apple-darwin.
`cargo clippy --locked -p aster-pager --all-targets --no-deps` and
`cargo check --locked --workspace --all-targets` passed with warnings,
with no Clippy warnings pointing to the new lines. Both
`cargo fmt --all -- --check` and `git diff --check` passed.

## Round 88 — extension dispatch and list rows

Used the syn inventory of ButtonAction and ConfirmationAction from
round 84 for exhaustive matches on the action arguments in an
isolated copy of execute_modal_button_action and
confirm_extensions_modal_action. Logged variant names before dispatch.
`aster_pager-audit --nocapture --test-threads=1 gallery88` passed
four probes. Replaying rounds 85 and 87 preserved all 150 and 1,380
captured buffers respectively. Added 95 list-row clicks over five
sizes, including the Managed URL band and authentication intercept.
The test checks state and returned actions, without opening a URL.

22 of 23 ButtonAction variants and 4 of 4 ConfirmationAction variants
ran through mouse interaction. ToggleExpand appears as an executor
arm, with direct construction only in tests. Real row events go via
extensions_modal_expand_or_auth and extensions_modal_toggle_fold.
The Managed URL row reaches OpenManagedConnectors, whereas the
ctrl-o footer returns the action directly. These results are distinct
from the 36 HitArea fields and cannot be added to them.

Chromium checked all 26 branch links, then decoded and zoomed all 225
comparison pairs at 390 and 1440 CSS pixels. Inspected narrow examples
for each list type. The expanded marketplace row split the raw status
update_available mid-word. Height measurement used a fixed 13-column
label assumption, unlike actual word wrapping. See follow-up below.
HTTP and Downloads HTML matched local generated files. SHA256 for
aster-tui-review-88.html
b1b3c90c3d0791e6c369ceee57a7f96cd7bbf9516d37932c71c1f357fe3cb3ec
and aster-tui-review-88-png.html
cc9ce4210a83d98148076365f597e72e62f917e3a4c7dc08919c31651149ea5e.

### Explicitly not claimed

No live action for ToggleExpand, no server-side plugin operations,
no native cross-platform proof. These counts measure enum variants
at two function boundaries, not coverage of all effects or widgets.

## R89 — picker field height and plugin status

At 36 columns the market detail split update_available across lines and
pushed version information below the fold. The focused regression at 32
columns measured ten rows but painted nine (133 passed, one failed).
Picker measurement and drawing now share display-width label allocation
and word wrapping. The known status reads “update available”. A second
run exposed a test error treating a CJK continuation cell as whitespace.
The test now checks both glyph coordinates.

On macOS arm64, Rust 1.97.1, cargo test --locked -p aster-pager --lib --
expanded_field_measurement picker:: marketplace_ extensions_footer
--test-threads=1 passed 134. The same lib test executable passed 10,702
serially plus four separately with --ignored --test-threads=1.
cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp
produced matching BUILD_IDs. rustc --edition=2024 --test on the ACP
tui_mouse_scroll_recovery_e2e harness with the support module resolved
to the checkout passed one PTY case against that pair. cargo clippy
--locked -p aster-pager --all-targets --no-deps and cargo check --locked
--workspace --all-targets passed with warnings including existing nested
picker tab conditions. cargo fmt --all -- --check and git diff --check passed.

Isolated aster_pager-audit --nocapture --test-threads=1 gallery88 compared
1,720 buffers with identical action traces, 20 changed post-click buffers.
The field probe at 17, 18, 20, 24, 28, 32, 36, 42, 60 and 108 columns
matched measured and painted heights after the fix. Chromium checked
105 before/after pairs in nine groups and the standalone PNG report
at 390 and 1440 px. Enlarged samples included 0-0, 0-3, 0-5, 3-1, 6-1.
SHA256 for aster-tui-review-89.html
720ad55ba4d7f8e733744aa295aa7673eb9c32c90ba7b47898763aab804c0f3f
and aster-tui-review-89-png.html
a26ff76452facfbd1cf1c0004c0f2fa44e144b0a018f25ec0f22d00bd2abc753.

java -XX:+UseParallelGC -Xmx512m -cp "$TLA_JAR" tlc2.TLC -workers 1
-metadir "$STATE" -config PickerFieldRows.cfg PickerFieldRows.tla
checked 81,648 distinct states without errors.

### Explicitly not claimed

The model takes wrapped counts as input for three fields of 0–8 rows
and capacities 1–28. It does not prove Unicode wrapping or scrolling.
Very narrow fields can split words. No native Windows or Linux run.

## R90 — history, timeline and selection corners

A timeline jump at 60×16 and 72×18 painted the top selection corners
over the directory and Dashboard label. The new regression reproduced
“[Dashboar┐]” in the real frame. AgentView now clips corners and their
button row to the scrollback pane before drawing. The same guard at
the bottom protects the following pane.

On macOS arm64 with Rust 1.97.1, cargo test --locked -p aster-pager
--lib -- timeline_jump_preserves_dashboard_header timeline::
task_icon_mouse_tests:: --test-threads=1 went from 45 passes and
one failure to 46 passes. The isolated aster_pager-audit --nocapture
--test-threads=1 gallery90 exercised the AppView event path at 59×16,
60×16, 72×18, 96×28 and 144×42. An earlier AgentView-only probe bypassed
wheel routing. Back-to-back inputs also coalesced, so the comparison
uses synthetic arrivals 60 ms apart and 16 consecutive stable offsets
at each end. The final probe reads the ASCII Q number directly, avoiding
the spacer cells after wide glyphs. In both directions at each size it
asserted monotonic offsets and the full set Q000 through Q119. It checked
the first prompt and final response and recorded 16 clicks covering Up,
Tick and Down. No timeline was shown at 59 columns as designed.

All 1,252 recorded samples per build had matching navigation traces.
Fourteen samples had damaged headers before, zero after. Chromium checked
640 pairs in 12 groups, including 600 matched first appearances in each
direction. The quick report checked 40 pairs at 390 and 1440 px. Enlarged
comparisons included 0-0, 0-13 and 8-54. SHA256 for aster-tui-review-90.html
ef885bc93799d7ea3663405b61660d93fb03d9954dd56569ec287b99ce2d3ffd
and aster-tui-review-90-png.html
6cdb1a31f5f4c656a1c54c4fc28baf793cb317daf4a143b493f869b33f3af1af.

Using target/aster-formal-tools/temurin, java -XX:+UseParallelGC
-Xmx512m -cp "$TLA_JAR" tlc2.TLC -workers 1 -metadir "$STATE"
-config ScrollbackCorners.cfg ScrollbackCorners.tla checked 264,880
distinct placements without errors. The default Java launcher and
a partial temporary runtime were unavailable.

Serial runs passed 10,703 library cases and four with --ignored.
The paired build and PTY commands from R89 passed with matching
abe565de9cfda8147d82982ee3ca64ed0e59cb8f BUILD_ID components and
one passing PTY test in 7.87 s. The R89 Clippy, workspace, format
and diff commands also passed, with existing warnings.

### Explicitly not claimed

The TLC model checks corner placements at origins 0–4 and heights
1–42, not scrolling or the full Rust renderer. Static history and
synthetic timestamps do not prove live streaming or every emulator.
The header check was automated across all samples. Only selected
enlargements were manually reviewed. Repeated appearances are not
separate components. Linux and Windows were not run locally.

## R91 — parked card clicks, form wheel and short permission rows

AppView with scrollback focus reproduced ignored first presses across
five sizes. The old direct handler tests bypassed input ownership. A
new entry-path regression on the old binary failed with Fields instead
of Editing. The first filter used the source filename key_owner_tests
and missed that test. Using the module key_owner::tests and the exact
test name exposed it. The wheel regression then failed with offset zero
instead of two on the click-only build (103 passed, one failed).

A visible, unobscured left press in the prompt now returns a parked
card to its normal input handler in time for that press. The form wheel
moves the active option or field when rendering follows that cursor.
URL cards receive the signed scroll delta. Question freeform uses the
actual end of the rendered options rather than a three-row footer guess.
The blocking panel layout now reserves the permission and cancellation
cards. Cancellation preserves the choice rows before optional spacing.

The 24×10 permission probe initially returned the requested index even
though the screenshot showed “Allow once” on the coordinate that selected
reject. The height cap had subtracted space from fixed title rows that
still painted. Option hit testing now respects that minimum and the
prompt bounds. The new regression compares rendered labels with the
corresponding indices. Narrow reject hints omit text that cannot fit,
and validation errors give up indentation to show the minimum count.

Using the R90 TLC command with CancelTurnRows and PermissionRows
and their matching configs checked 3,432 and 50,160 distinct states
respectively without errors. Cancellation models four rows in panels
of heights 4–36. Permission models heights 1–16, 2–6 fixed rows,
0–10 detail rows and 1–6 options, including a row beyond the panel.

On macOS arm64 with Rust 1.97.1, the isolated aster_pager-audit
--nocapture --test-threads=1 gallery91 ran two probes. All 70 click
checks at 24×10, 36×14, 60×20, 80×24 and 108×36 passed. The final
probe checked that the clicked reject row actually read “No, reject”
and the independently located allow label mapped to index zero. Five
wheel paths reached the final multi-select option, which toggled on
and back off. The same binary passed 179 focused tests with filters
key_owner::tests:: task_icon_mouse_tests:: elicitation_view:: permission_view::.
The root cargo test --locked -p aster-pager --lib -- key_owner::tests::
elicitation_view:: task_icon_mouse_tests:: parked_card --test-threads=1
passed 107. Chromium verified the 93 pairs in 17 groups at 390 and
1440 px and rendered six contact sheets of the control areas for review.
All six were inspected, with the permission and error comparisons
also inspected enlarged. SHA256 for aster-tui-review-91.html
36d83db6bd966431a442146262530f7ad8782684a61a457ff3403d7e070d05da
and aster-tui-review-91-png.html
f53c14c6e00a4cd572c23d48cd5de1aad74000b4aa08fe66069a51cafc6979a6.

On the final revision, the same serial commands as R90 passed 10,708
regular and four explicitly ignored cases. The R89 paired build produced
matching 6af09fbd9ddee26811b1d173520530304948b36b BUILD_ID components.
The PTY check passed one case in 7.33 s. The same Clippy, workspace,
format and diff checks passed. Clippy issued 40 pager lib warnings and
50 lib-test warnings including 40 duplicates, none on the edited lines.

### Explicitly not claimed

The fixture checks local rendering, focus, selected indices and returned
actions. It does not authorize a real operation, stop a session, or
contact a provider. Text beyond narrow field widths can still ellipsize.
The models assume measured rows and do not prove all card types, profile
settings, or keyboard, terminal and operating system combinations.

## R92 — Dashboard actions and evidence index

On the R91 sources, isolated aster_pager-audit --nocapture
--test-threads=1 gallery92 passed one probe. Widths 24, 36, 60,
80, 108 and 160 with workspace controls enabled and disabled gave
26 painted action clicks with expected focus and returned action.
Ten combinations intentionally omitted the target. In particular,
OpenPrevious requires workspace support and enough remaining space.
Stop has no delete-confirm step for a running agent. Discarded an
initial synthetic pairing of those two states after checking
dispatch/dashboard.rs. The final Stop comparison uses regular and
workspace modes. Archive and Close compare normal and armed hints.

Chromium checked 44 pairs in six groups and the PNG document at 390
and 1440 px. Reviewed all three screenshot contact sheets. The first
index check exposed that R88 contains five sizes per branch. After
correcting the case offsets all 43 linked entries opened matching
captions with two canvases. SHA256 for aster-tui-review-92.html
6bed67953c7ac94f0947f97bfc5f41b1d9238302473b572f0a3a069638ce0eb1
and aster-tui-review-92-png.html
909c6a91b605d15e3133c179bcc5bfed3c943c1a2673a0085a5e4686e2294957.

### Explicitly not claimed

Of 60 source control variants, 40 have direct click or dispatch links,
three have footer evidence only and 17 lack independent click links.
The index includes focus states and action results. It is not an
inventory of all buttons or overall TUI coverage. No session or worktree
was created, no session was stopped, archived or closed. Narrow layouts
may omit secondary shortcut hints including cancel at 24 columns.

## R93 — permission editing and action evidence

On macOS arm64 with Rust 1.97.1 the 24×10 permission editor painted
and hit only choices 0 through 2. The new regression failed before
the change. Both paths now release the top margin and then the
separator when choices cannot fit. Compact previews preserve warnings.

- cargo test --locked -p aster-pager --lib -- permission_view::
  permission_scope_key_tests:: permission_mouse_tests::
  task_icon_mouse_tests:: --test-threads=1 passed 121.
- The resulting library test executable with --test-threads=1 passed
  10,709. The separate --ignored --test-threads=1 run passed four.
- TLC 1.7.4 -workers 1 -config CompactPermissionRows.cfg CompactPermissionRows.tla
  found no mismatch or lost fitting choice in 50,160 distinct states.
- cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp
  produced matching build ID 859b2da62d98028e5a5af71bf3593dfafe536617.
  The native tui_mouse_scroll_recovery_e2e harness passed one.
- cargo clippy --locked -p aster-pager --all-targets --no-deps and
  cargo check --locked --workspace --all-targets passed with warnings.
  No Clippy diagnostics pointed at either changed file. cargo fmt --all
  -- --check and git diff --check passed.
- Three isolated probes using the real render and input paths produced
  the new comparisons. Chromium checked all 58 source links and 85 pairs,
  image decoding and zoom at 390 and 1440 px. Reviewed six contact sheets.
  SHA256 for aster-tui-review-93.html
  9075bacee8912fc80464ea47cc9cc56ccc273df3c9e4ac085bd93efbf2731110
  and aster-tui-review-93-png.html
  6e216854c64761ea3c202ac49b05105d01f58d1838ad2ab342119688fe1c85af.

### Explicitly not claimed

58 of 60 enum variants have input, focus or action evidence. No production
producer found for ButtonAction::ToggleExpand or OverlayAction::Ignored.
No destructive Dashboard effects executed. This does not establish overall
component or click coverage. Long option labels can still clip. The plan
header edges and freeform Enter labels need correction. TLC covers the
bounded layout formula only.

## R94 and R95 — question submission and fullscreen gutters

On macOS arm64 with Rust 1.97.1, the R94 regressions initially failed
for both the plan window and the question card. In a 24×10 terminal the
plan header had a slash and closing bracket outside its corners. The
fullscreen viewer now clears both gutters below the preserved header.
Clicking Enter used to commit the draft and switch to navigation before
dispatching the key, so the same press immediately reopened editing.

R94 passed 170 focused tests but failed one of the full library tests
after removing all precommit handling. The failing test was
blanking_a_free_text_answer_unmarks_it_from_the_nav_buttons_too.
R95 retains precommit for navigation keys and leaves Enter to the normal
key handler. The question hints now share their action label and
prioritize Esc on narrow terminals. Permission labels mark truncation
with a grapheme-safe ellipsis.

- cargo test --locked -p aster-pager --lib -- key_owner::tests::
  permission_view:: question_view:: interactions:: line_viewer::
  task_icon_mouse_tests:: --test-threads=1 passed 287, including the
  previously failing test and checks for Chinese text and ACP notes.
- TLC 1.7.4 -workers 1 -config QuestionEnter.cfg QuestionEnter.tla
  checked 216 states. QuestionClick.cfg and QuestionClick.tla checked
  18 states. The always-precommit variant failed for Enter and the
  never-precommit variant failed for Next.
- cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp
  produced matching aarch64-apple-darwin IDs
  a442750c1472870da896f3e2769fc851a216ec11. With ASTER_TUI_BIN and
  ASTER_ACP_BIN set to the pair, the rustc --edition=2024 --test build
  of tui_mouse_scroll_recovery_e2e.rs with an absolute support module
  path passed one test in 11.95 s.
- Ran four isolated gallery probes per revision. All five widths
  submitted the typed notes in the accepted local ACP response.
  Chromium checked 25 pairs per revision and 58 previous links,
  zoom and image decoding at 390 and 1440 CSS pixels. Reviewed four
  contact sheets and enlarged 24×10 samples. Repeated the six-crate
  syn scan and compared it byte for byte with R93. Checked all six
  source list sizes in the reopened R95 document.

SHA256 of the offline documents

- aster-tui-review-94.html
  dfed2bf94c34f38334c4c1bdfa998f849544bcb092e647580a2734ccf741df54
- aster-tui-review-94-png.html
  d3521222bc4f3d782c6e7a8c10e38fdd55ec183424d31ce939b2ce9242270306
- aster-tui-review-95.html
  33d4b7f9b198edd97e86d75837dc91d61008e3c9703b69c5375f0f72d4d57a74
- aster-tui-review-95-png.html
  c1cf712503023a927ca669faf51cf66f52925ca3a6204ca33955e3401a8b8b2b

The final uninstrumented aster-pager library test binary passed 10,712
with --test-threads=1 and another four with --ignored --test-threads=1.
cargo clippy --locked -p aster-pager --all-targets --no-deps passed
with warnings. No diagnostics pointed to the five edited Rust files.
The separate headless/missing_sidecar_tests.rs await_holding_lock
warning still warrants review of test serialization.

cargo check --locked --workspace --all-targets passed with existing
warnings, including future compatibility warnings in block 0.1.6 and
proc-macro-error2 2.0.1. cargo fmt --all -- --check and git diff --check
passed.

### Explicitly not claimed

The Enter model only covers ordinary Enter without a completion popup
or newline modifier. The click model starts in input mode and covers
the final submit and draft-mark behavior. Neither proves Rust correctness
or actual model receipt. Local submission used a oneshot ACP channel.
The drawing index includes trait declarations and helper signatures.
R95 has 34 of 36 HitArea fields with varying levels of evidence and
58 of 60 enum variants with input or dispatch evidence. No blanket
claim about combinations, operating systems, or full TUI coverage.

## R96 — shared preview rendering

On macOS arm64 with Rust 1.97.1 and Studio initialized, four isolated
renderer regressions failed before the video and preview changes.
At width 20 a long title overwrote both corners and the play time
vanished. At 40 the CJK title left 9 and 13 dashes. A short preview
dropped the tail and omitted count. A nonzero bottom gap let the
preview escape the viewport. The metadata padding test then failed
on the first body cell showing F instead of space. Video geometry
now uses display columns, text and metadata have a one-cell inset,
and the preview recomputes omitted rows after allocating its gap.

- cargo test --locked -p aster-pager-render --lib -- --test-threads=1
  passed 1,233. The initial Clippy run rejected two slices. Replaced
  them with iterator take and skip and repeated library verification.
- cargo test --locked -p aster-pager --lib -- queue_pane::
  prompt_widget:: video_overlay --test-threads=1 passed 324. The
  library executable passed 10,712 regular and four ignored tests
  separately with --test-threads=1.
- TLC 1.7.4 -workers 1 -config PreviewLayout.cfg PreviewLayout.tla
  checked 141,750 states for gap, row bounds and omitted count.
- cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp
  produced matching build ID 3536d4c7b9f8ce32d8dbbfb12962e4862aea4245.
  The same native tui_mouse_scroll_recovery_e2e harness as R95
  passed one test in 8.20 s.
- cargo clippy --locked -p aster-pager-render --all-targets --no-deps
  passed with an existing warning in prompt_images.rs at 59.
  cargo check --locked --workspace --all-targets passed with warnings.
  cargo fmt --all -- --check and git diff --check passed.

Chromium reopened 116 pairs across 21 groups, verified both canvases,
PNG decoding and zoom at 390 and 1440 CSS pixels. Reviewed eight sheets
and enlarged three small cases. SHA256 for aster-tui-review-96.html
c2656d02155ee2a4f86b3186e969e2322a3ea997dd298fddde3b5c33d253a489
and aster-tui-review-96-png.html
1bcc202803eb88c38a743e82fbd02dbc32d0e394738ea28378ca2fa11764dd27.

### Explicitly not claimed

The video uses the playback stub. The image has metadata only.
No pixel delivery, playback timing, or actual game frame is claimed.
Four unchanged image pairs at 20 and 24 columns and two suppressed
HUD cases were excluded. The model covers the default minimum height
and the bounded layout calculation. The minimal package had a separate
short cancellation failure, investigated in R97.

## R97 — Short cancellation panels and minimal authentication

On macOS arm64 with Rust 1.97.1, the original minimal suite failed
inline_cancel_panel_stays_in_the_last_rows_of_a_short_frame. Two narrow
authentication regressions also failed before the fix. The shallow
cancellation grid now keeps option indices and follows selection.
Authentication reserves action text and measures graphemes in cells.

- cargo test --locked -p aster-pager --lib -- cancel_turn task_icon_mouse_tests:: --test-threads=1
  passed 83. The same library test executable with --test-threads=1
  passed 10,714 and with --ignored --test-threads=1 passed four.
- cargo test --locked -p aster-pager-minimal --lib -- --test-threads=1
  passed 115. TLC -config CancelTurnGrid.cfg CancelTurnGrid.tla
  exhausted 3,816 distinct states with no errors.
- Chromium reopened 96 pairs across 16 groups, including six contact
  sheets and zoom checks. Offline views at 390 and 1440 px loaded.
  SHA256 for aster-tui-review-97.html and aster-tui-review-97-png.html
  respectively
  428dac8090bb3c899c77ee6ec0413090248d785838fe847a6af7996509a0d7dd
  4443384fc4fbb727c57b9e0a36857618f0762f897be89606dee650e595324a6d

### Explicitly not claimed

The grid model checks bounded geometry. It does not validate native
terminal input or every possible translation. The review found clipped
task and warning text, investigated in R98.

## R98 — Task descriptions, expansion shortcut and feedback fallback

On the same platform, cargo test --locked -p aster-pager-minimal --lib
-- narrow_todos narrow_warning short_feedback --test-threads=1 failed
all three before the change. At 24 columns the collapsed list ended
in "ctrl+t to ex". At 20 columns a short feedback band hid Esc and long
warnings had no truncation marker. The todo budget now excludes the
glyph and gap and uses the same column truncation as warnings. Short
feedback bands choose a complete exit hint. The full minimal command
from R97 passed 118 tests after the change.

Five temporary capture probes ran before and after. The offline report
contains 24 before/after and 24 state comparisons across widths
20, 24, 32, 40, 60 and 80. Reviewed all three contact sheets. Chromium
decoded the 48 pairs at 390 and 1440 px, exercised zoom and checked
the canvas data. Both HTTP responses matched the local HTML.
SHA256 for aster-tui-review-98.html and aster-tui-review-98-png.html
respectively
a20c884cec45cad3ba421febb8d19145b3eaff4ab0f95a56ef13c23cc3b56c95
2d3d457e4d4dba82e55935c70f86a1cc32f236e236fe76e88055ef2b9c6e1f9e

### Explicitly not claimed

These captures redraw real terminal cells. Stacked status samples
exercise individual functions. The unused cells below the four-row
feedback sample are outside the component. This does not establish
complete page combinations, mouse coverage or native Windows/Linux
results.

### Shared R97 and R98 checks

Both rounds ran cargo build --locked -p aster -p aster-acp --bin aster
--bin aster-acp. Each pair matched on --build-id, with digest
839a852ca4255b053a60e68a5df64af0ba41714a for R97 and
6d2b648c75db335ae3b4ece9b8701179d248dcb4 for R98.
A rustc --edition=2024 --test build of tui_mouse_scroll_recovery_e2e.rs
using the workspace libraries and paired executables passed one native
fullscreen PTY scenario per round in 6.91 and 6.78 seconds respectively.
This exercises scrolling, clicks, clear, resize and SIGCONT recovery.
It does not test a live minimal-mode feedback submission.

Both rounds passed cargo clippy --locked -p aster-pager -p
aster-pager-minimal --all-targets --no-deps and cargo check --locked
--workspace --all-targets with existing warnings, including workspace
future compatibility notices for block and proc-macro-error2.
No new diagnostic identified for the changed lines. Both passed
cargo fmt --all -- --check and git diff --check.

## R99 — Plan review controls

An empty feedback field advertised Enter for approval. The actual
handle_plan_feedback_key and empty_enter_on_revise_prompt_does_not_approve
show that a approves and empty Enter leaves the review open. Preview q
calls abandon_plan. Commenting failed to display the draft. In a one-row
band the hint overwrote the preceding row and the remaining heading
appeared after the Chinese revision. The layout now prioritizes input,
then controls, then title. The previous preview and prompt key handlers
are unchanged.

- cargo test --locked -p aster-pager-minimal --lib -- plan::layout_tests
  --test-threads=1 failed three before the fix. The cell-text assertions
  now account for blank wide-character continuation cells. The full
  cargo test --locked -p aster-pager-minimal --lib -- --test-threads=1
  passed 121 on macOS arm64 with Rust 1.97.1.
- The paired build and PTY command from R98 passed with matching digest
  9a2faf97e764c5712ae9b0c479498b64d9c07482 and one scenario in 7.25 s.
  The same Clippy and workspace commands passed with existing warnings,
  no new plan diagnostic identified. Formatting and diff checks passed.
- The system Java stub could not find a runtime. Using the repository's
  cached Temurin 21 and tla2tools 1.7.4, tlc2.TLC -workers 1
  -config PlanStrip.cfg PlanStrip.tla completed 6,075 distinct states
  with no error.
- Six states by three heights by six widths produced 108 paired
  comparisons. Checked the preceding row in every final frame and draft
  cells for both nonempty Chinese inputs. Reviewed seven contact sheets
  and verified both HTML files, including PNG decoding at 390 and 1440 px.
  SHA256 for aster-tui-review-99.html and aster-tui-review-99-png.html
  respectively
  e519dfbbba2157bf333012557d78f80322ef8d9fb1ba7b4566321deaa05c2d6a
  404b7eef896df953797aaa21dfbbcce9b0083f90139e54b5aee1bf5a8f88ac55

### Explicitly not claimed

The gallery supplies focus, plan presence and comment presence directly
to the strip renderer, including in a temporary copy of the old body.
It does not create a live ACP review, simulate approval, or test mouse
actions. TLC checks the bounded row allocation, not Rust equivalence.
The fullscreen PTY check covers recovery, not this minimal strip.

## R100 — Scrolled choices and inline rejection

On macOS arm64 with Rust 1.97.1, the permission list showed the first
two choices with the fourth selected. In the middle of a list an inline
editor could paint Chinese text across two later options. The shared
renderer now follows the selected original index after removing optional
padding. Fullscreen remembers the first visible index across a click.
Both hosts permit multiline expansion only after the final choice.
Long permission titles reserve an ellipsis.

- cargo test --locked -p aster-pager --lib -- short_permission_panel
  permission_followup_does_not --test-threads=1 failed both before the fix.
  With permission task_icon_mouse_tests:: as filters, 267 passed.
  The same test executable with --test-threads=1 passed 10,716 and with
  --ignored --test-threads=1 passed four. A later test-only addition
  ran separately with double_click_on_scrolled_permission as the filter.
  One passed, confirming choice-10 after two mouse down events separated
  by a full redraw in a 40 by 14 terminal with 12 options.
- cargo test -vv --locked -p aster-pager-minimal --lib -- --test-threads=1
  passed 121. The R98 paired build and fullscreen PTY commands passed one
  recovery scenario in 6.91 s. The macOS linker warned about unwind size.
- Temurin 21 with tla2tools 1.7.4 and tlc2.TLC -workers 1 -config
  PermissionWindow.cfg PermissionWindow.tla exhausted 36,992 unique
  states with no error. The model checks selected item visibility,
  click inversion, stability after focus changes and editor boundaries.
- The capture probe used the same dependencies as the minimal test binary,
  after an initial mismatch with a different protocol build. Reviewed
  nine contact sheets of 144 before/after pairs, six widths by six
  heights by four focus and input variants. Checked every final selection
  marker, source number, status sentinel and later labels where they fit.
  Chromium reopened both reports, decoded images at 390 and 1440 px and
  exercised zoom and 58 historical control links. Local and HTTP bytes
  matched. SHA256 for aster-tui-review-100.html and aster-tui-review-100-png.html
  e143a09bbadf6ebab91f0406bd606c5191b5f26ab26370513dd5425e52a51769
  62f642c5a24af335b2bea3e3310f4991b332ab0fdd026a25a890fac03baf3eed

### Explicitly not claimed

The model assumes at least one available choice row and excludes title,
command and subagent wrapping. Captures use synthetic permission requests
in the minimal host. Mouse actions were sent to the fullscreen input
handler, without dispatch to an external tool. This does not establish
native mouse support in minimal mode or Windows and Linux runtime results.

### R100 build identifiers and checks

Both binaries reported aster-cli-pair-v1:aa183a213d4eb69f9b6af32bb96672d03cd86c7a:aarch64-apple-darwin.
The paired Clippy, workspace, formatting and diff checks listed for R98
passed with existing warnings. No new diagnostic identified for the
permission changes. Later dropdown edits overlapped the workspace
check and have separate verification.

## R101 and R102 — Suggestions and history on macOS arm64, Rust 1.97.1

The first completion capture showed no labels for five long paths.
Ignoring labels over 40 columns reduced the computed column to zero.
A first fix still yielded app….md at 20 columns with scrollbar and
description. The final renderer keeps the distinguishing suffix and
uses the label width when help cannot fit. At 40 columns the slash
menu started on the second line of a preceding command. The scroll
offset now lands on a command label and shows the complete selected
description when it fits.

A capped history row kept text from the clipped message after the
/transcript hint. Buffer styling left the cell symbols intact. The
renderer clears the row, preserves the hidden count and only appends
complete command text. This is independent of terminal history depth.

- cargo test --locked -p aster-pager --lib -- slash_dropdown
  completion_dropdown --test-threads=1 passed 37 initially and again
  after fixing the narrow scrollbar case. Each resulting library
  executable passed 10,719 tests with --test-threads=1 and four with
  --ignored --test-threads=1. The final run took 114.30 and 6.62 s.
- cargo test -vv --locked -p aster-pager-minimal --lib -- --test-threads=1
  passed 121 before the footer change and 122 after. The combined
  Clippy and workspace checks from R98 passed with existing warnings.
  No new diagnostic identified on the changed dropdown or footer lines.
  Both formatting and diff checks passed.
- The R98 paired build and PTY commands produced matching digest
  eac3a6b754d8a6a19e65e95b461b9a72e1a79450 and one pass in 7.46 s.
  Compilation overlapped source changes. The next clean invocation
  checks the final sources. No clean-build claim for this pair.
- Temurin 21 with tla2tools 1.7.4 and tlc2.TLC -workers 1 -config
  CommandMenu.cfg CommandMenu.tla checked 20,000 distinct states with
  no errors. The model varies four item heights, selection and viewport.
- R101 has 240 before/after pairs, 15 contact sheets. Checked labels,
  selected suffixes, top command names, anchor and status boundaries.
  File search used a real five-file directory and exposed stale offsets
  after expanding the viewport, tracked in R103.
- R102 has 48 capped history pairs and 36 live tail pairs, six sheets.
  Compared all live cells. One timestamp differed by one minute at
  width 80 in the five-row Chinese paragraph. Preserved both originals.
  Reopened the reports in Chromium, checked zoom, 58 historical links,
  PNG decoding at 390 and 1440 px, and HTTP equality to local files.

SHA256, ordered as full and PNG reports per round

- 101 full 82a8a61455daa211f813df4d076cd9567f1d05ce0f8c753a2787b81eb45eb388
- 101 PNG 3cafacc4b4b9da17ded133f69f8a7fca2a670f34d1c38c2ba96497a2e88f2b8e
- 102 full b2f740ba30c7bf714667ea4c4f234543160d54427b61c05dd31f09ec6ee9e404
- 102 PNG e01a143b775541cf83cfdc1df8cb97d8a422d6e46b2daf7b99e1eb69f67f7b54

### Explicitly not claimed

The menu model does not validate Unicode measurement or arbitrary
nesting. Live-tail comparisons do not simulate mouse scrolling.
R102 uses short test caps to exercise overflow. Joined emoji wrapping
uses fewer glyphs per line than expected in the sample and needs
separate investigation. No native Windows or Linux verification here.

## R103 — File search resizing on macOS arm64, Rust 1.97.1

A one-row list enlarged to five rows still showed only the last result.
The full-screen regression first failed with the list ending at y=6
and the input starting at y=5. Clamp the offset to the last full page
and cap the list by the area above the prompt. The regression exercises
8, 10, 12, 14 and 24 rows and clicks a file after growing.

- `cargo test --locked -p aster-pager --lib -- file_search task_icon_mouse_tests:: --test-threads=1` passed 99. The same binary passed 10,720 serially and 4 with `--ignored`.
- `cargo test -vv --locked -p aster-pager-minimal --lib -- --test-threads=1` passed 122. Two local capture probes exercised five temporary files and Ctrl+P search including Esc clear and close.
- `cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp` paired ID 70c5bdfe2750eee74ea498a001a9d24321c2ae36. The local PTY scroll recovery test passed once with these binaries.
- `tlc2.TLC -workers 1 -config FileSearchResize.cfg FileSearchResize.tla` explored 15,912 distinct states without invariant violations.
- Reviewed eight sheets with 108 resize and 18 palette comparisons.
  Chromium verified 298 historical buttons, 22 traces and 52 additional
  renderer links. The local 860-file scan found 359 mutable Buffer or
  Frame signatures, including declarations and test code.
- Offline HTML SHA256 bf64f9a47ce7aedb8f653c083a9402638a6242c1a8b8b4841c832fb29fe39703
- PNG HTML SHA256 0cf68411d8bf7117441466cdb12c691c3dd09987521871b208f8764eef5a1a98

### Explicitly not claimed

Browser navigation does not prove terminal clicks. The bounded model
checks viewport geometry with positive capacity and a valid selection.
No native Linux or Windows result or unbounded interaction coverage.

R103 static checks passed with existing warnings. Ran Cargo Clippy
with --locked -p aster-pager -p aster-pager-minimal --all-targets
--no-deps, cargo check --locked --workspace --all-targets, cargo fmt
--all -- --check and git diff --check.

## R104 — Joined emoji on macOS arm64, Rust 1.97.1

At 21 columns only five of eleven joined developer emoji fit the
first row. The test failed before the change. Measure joined two-cell
clusters as a single wide glyph in textwrap and translate the ranges
back to original UTF-8 offsets before slicing spans. Highlight offsets
use the width of the string prefix.

- cargo test --locked -p aster-pager-render --lib passed 1,234
  including developer, family and rainbow flag text and highlights.
- cargo test -vv --locked -p aster-pager-minimal --lib -- --test-threads=1
  passed 122. Two isolated probes captured 48 pairs. Verified identical
  ASCII, CJK and identifier rows, and 550 joined emoji at 20 columns
  took 55 rows instead of 110. Reviewed three sheets and checked
  Chromium navigation, decoding and zoom at 390 and 1440 px.
- cargo test --locked -p aster-pager --lib -- --test-threads=1 passed
  10,720. Running --ignored separately passed four.
- cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp
  yielded matching ID 1ae75db83fa2ad8958118eee96f826ebdc0f25a8.
  The native PTY scroll recovery test passed once.
- Temurin 21, TLC 1.7.4, tlc2.TLC -workers 1 -config JoinedOffsets.cfg
  JoinedOffsets.tla checked 18,750 distinct states, no errors.
- Full SHA256 f48e14108720bc722b6fa82050202a5b6ac1666f7e5b1470abe24a033a4e4a87
- PNG HTML SHA256 4f92c54a00f0dcc93565fbff35e4f6ff08f2cfc11b42acad63099fe96771594e

### Explicitly not claimed

The model checks offsets at grapheme boundaries for sequences of five
from a five-symbol alphabet. It assumes correct segmentation and does
not model textwrap or a terminal font. No OS clipboard or native Linux
or Windows result is inferred from the restored Rust strings.

R104 Cargo Clippy --locked -p aster-pager-render -p aster-pager
-p aster-pager-minimal --all-targets --no-deps and cargo check --locked
--workspace --all-targets passed with existing warnings. Clippy emitted
no diagnostic for the changed wrapping files. The first format check
reported a method chain in wrapping.rs. After rustfmt on that file,
cargo fmt --all -- --check and git diff --check passed.

## R105 — Minimal plan approval on macOS arm64, Rust 1.97.1

A local test build of the pager included the current minimal plan
module by path. The isolated review105_plan test passed once. It
used the existing make_exit_plan_ext_with_tool_call_id fixture and
the aster/exit_plan_mode handler, committed the plan twice and called
handle_minimal_input, height and render on the same agent. Captured
30 pairs with and without a plan at six widths. Checked height,
draft text, column advancement 0 to 2 to 4 and exact frame equality
after Esc. Reviewed both contact sheets. Chromium checked 30 pairs
at 390 and 1440 px, zoom, 298 earlier buttons, 22 traces and 52
additional renderer links.

- Full SHA256 dc165ec3e68491892d2cffb04a55a1a8b6109ea8a4beddd8b57e3e628c5f0e25
- PNG HTML SHA256 71cd6634a76728fd99f30f3a1b318cfcc2b1c18d86713f74c32e51153c27d949

### Explicitly not claimed

An in-process ACP extension does not test transport or an external
provider. The pictures show the decision strip, not the committed
scrollback body. No approval, quit, rejection or comments were sent.

## R106 — Cancel history preview on macOS arm64, Rust 1.97.1

The suite and an isolated rerun both timed out after a successful
resize, Page Down, /find and Esc. The old screen stayed at line 071.
A live viewport temporarily leaves follow mode to reveal a match.
Remember whether search opened while following. Canceling a preview
can now return to live output without changing the policy on manual
scrolls or accepted matches.

- cargo test --locked -p aster-pager --lib -- cancelling_a_search_preview
  link_click_tests follow_new_turn_scroll_policies --test-threads=1
  passed 96. Serial full pass 10,721 and --ignored pass four.
- cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp
  yielded matching ID 23732c8562e104131c2eecbb6f5bef0c13285ac2.
  The native PTY scroll recovery test passed. Using ASTER_TUI_BIN,
  ASTER_ACP_BIN and RUST_MIN_STACK=8388608 with the same binaries from
  cargo test --locked -p aster-acp --test shipped_tui_e2e --test
  tui_913_hermetic -- --test-threads=2, the history case passed alone
  and both suites passed (62 and 15, two ignored). The 120 s setup
  deadline case separately passed on the R104 pair. ASTER_CONFIG_FILE
  was unset for the real DeepSeek test.
- An isolated copy added vt100 screen dumps at the existing waits.
  The R104 pair reproduced the same timeout and R106 passed.
  Reviewed 11 comparisons on six sheets after translating the indexed
  terminal palette. Verified decoding and zoom at 390 and 1440 px.
- R105 temporary tracing recorded 33 of 39 pager MouseEvent functions
  across 10,720 passing tests. A separate six-input wheel direction
  probe passed, giving execution records for 34 of 40.
- Full SHA256 644a385a06475633d069b0b45c4731889deaf525d8c031d5280aae3194d03792
- PNG HTML SHA256 3adccf0ba7c04702cbf32a75e3a88ad7f345dcf01e62b879d2f14bc612d954a9

### Explicitly not claimed

The traces do not establish button coverage. Jump, Gboom, feedback,
agents, persona detail and rewind AgentView mouse handlers were absent
from the trace. The first search frame still showed no matches before
the scan returned. A PTY on macOS does not qualify all platforms.

R106 cargo clippy --locked -p aster-pager --all-targets --no-deps
and cargo check --locked --workspace --all-targets passed with
existing warnings. cargo fmt --all -- --check and git diff --check
passed. No new Clippy diagnostic located on the changed search code.

## R107 — Pending search and mouse routing on macOS arm64, Rust 1.97.1

R106 showed highlighted results alongside a false no-matches counter.
Use the generation of the pending scan until the current result
arrives. Invalid regex and empty queries retain immediate feedback.

- cargo test --locked -p aster-pager --lib -- search_bar_waits
  scrollback::search cancelling_a_search_preview --test-threads=1
  passed 37. Full serial tests passed 10,722 plus four --ignored.
- cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp
  produced matching ID 7905951d575bd71b4ba6c11a244520d6096ae785.
  Native PTY recovery passed once. The two R106 integration test
  executables with this pair passed 15 and 62 with two ignored.
- cargo clippy --locked -p aster-pager --all-targets --no-deps and
  cargo check --locked --workspace --all-targets passed with warnings,
  no new diagnostics located in the changed files. cargo fmt --all
  -- --check and git diff --check passed.
- Temurin 21 with TLC 1.7.4, tlc2.TLC -workers 1 -config
  SearchPreview.cfg SearchPreview.tla explored 629 distinct states
  without errors after correcting the model's counter type.
- Local gallery107 handled Jump, Gboom, feedback, agents, persona and
  rewind events at widths 40, 80 and 120. Retained the run with both
  the parent agents list and its persona detail. Confirmed all six
  missing handler entries. The two traces and the wheel direction probe
  now account for all 40 typed mouse functions. Inspected eight sheets
  for 18 event pairs and five PTY pairs. Chromium verified both files,
  image decoding, zoom, historical routes and widths 390 and 1440.
- Full SHA256 ec56f4867465a3d31ad85502c93d4b675e594051a71326ccbf4b079af64a752e
- PNG HTML SHA256 620fd1483d96b685170affb9038d4567c75dbefd2596f76c0887fcb1d4e96c2c

### Explicitly not claimed

Handler entry is not per-button coverage. The Gboom terminal graphics
layer is absent from the cell dump. Jump and rewind emitted selection
actions only. The model covers five query updates, bounded counts and
no unrelated scrolling. The R107 persona pictures exposed the parent
close control and footer behind the active detail.

## R108 — Persona detail ownership on macOS arm64, Rust 1.97.1

The R107 composite showed the parent close control above the detail
and its Esc close instruction below Esc back at 40 and 80 columns.
The input router only addresses the detail. Keep the parent state
but paint exactly one modal. The regression clicks the sole visible
close button twice, checking the state after each click.

- cargo test --locked -p aster-pager --lib -- persona_detail agents_modal
  task_icon_mouse_tests --test-threads=1 passed 102. Full serial run
  passed 10,723 and --ignored passed four.
- cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp
  produced matching ID 11a9bb5657542fcea7579102241c88e20a6697d9.
  Native scroll recovery passed once. With this pair and
  RUST_MIN_STACK=8388608 the previously built tui_913_hermetic
  executable passed 15/15 and shipped_tui_e2e passed 62 with two
  ignored, both with --test-threads=2.
- cargo clippy --locked -p aster-pager --all-targets --no-deps and
  cargo check --locked --workspace --all-targets passed with existing
  warnings. No diagnostics found in the changed render and mouse
  test files. cargo fmt --all -- --check and git diff --check passed.
- Repeated the R107 input probe. Compared the two sheets at 40, 80
  and 120 columns. Chromium checked six pairs at 390 and 1440 px,
  image decoding, zoom, eight topic shortcuts, the 298 historical
  buttons, 22 traces and 52 renderer links. HTTP and Downloads files
  were byte-identical. The six-crate scan still identified 860 files,
  359 drawing signatures, 40 mouse functions, 36 hit areas, 60 control
  variants, 24 page or mode variants and 63 Markdown references.
  Only method references changed since R103, now 1,714.
- Full SHA256 d52edb09ca2c73c5e8a32b1cd7bc607909e6dedec89f7f98f36fbd73362d944d
- PNG HTML SHA256 61b2bd9ce9cf38c000eddad723de9ae6df421a1eca10693c8d3a9d4c71468bcf

- cargo test --locked -p aster --bin aster -- --test-threads=4
  passed 58. On the R108 pair, the shipped_tui_e2e executable with
  --ignored --exact goal_setup::goal_setup_deadline_returns_control_and_preserves_the_goal
  --test-threads=1 passed once in 122.40 seconds.
- Python 3.12.16, python3 tests/<name>.py, 116 checks passed across
  workspace_dependencies (8), studio_checkout (1), cli_pair_delivery (23),
  cli_pair_identity (3), aster_cli_linux (28), cli_musl (2),
  cli_release_workflow (24), release_governance (20) and
  code_release_workflow (7).

### Explicitly not claimed

The inventory counts overlap. Neither execution traces nor PNG links
establish that every interaction sequence is correct. The live model
case, native Windows and Linux runs and
GitHub Actions release are outside this round.

## R109 — queue number clipping and button dispatch

On macOS arm64, Rust 1.97.1, the 28×10 and 28×24 full pager draws
left only a hash before the send button. With a longer ordinal the
same truncation can identify the wrong item. Clear incomplete ordinals
after list paint without moving any button. The regression checks
position 12 with one, two and three cells left.

- cargo test --locked -p aster-pager --lib -- queue_pane::
  task_icon_mouse_tests:: app::mouse:: --test-threads=1 passed 102.
  The resulting test executable with --test-threads=1 passed 10,724
  with four ignored. With --ignored --test-threads=1 all four passed.
- Rebuilt an isolated copy of the pager test crate with a capture
  helper. Ran gallery109 --nocapture --test-threads=1 before and
  after the change. Drew a local pending prompt containing Chinese
  and Latin text at widths 20, 24, 26, 28, 30, 32, 36, 40, 60, 80,
  120 and heights 10 and 24. Sent left-button presses to the first,
  middle and last cells of each visible label in a fresh agent.
  Verified all 213 post-change dispatches against the expected
  action and local queue/edit state. SendPromptNow 60, edit 54,
  cancel queued 66, CancelTurn 33. Excluded 17 hidden combinations.
  The separate painted_close_targets_retire_with_their_panes test
  covers the queue close button and preservation of the prompt.
- Temurin 21, tla2tools 1.7.4, tlc2.TLC -workers 1 -config
  QueueNumber.cfg QueueNumber.tla checked 4,800 distinct states
  (120 inner widths, five digit lengths and eight capability masks)
  with no invariant failure. The initial generic Model.cfg invocation
  had no such file and is excluded.
- cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp
  produced matching c8ec787c7928bf818228973ff8d492a9eb4abccf.
  Native fullscreen mouse/scroll recovery passed once. With this
  pair and RUST_MIN_STACK=8388608 the previously built
  tui_913_hermetic executable passed 15/15 with --test-threads=2.
- Chromium validated 73 pairs from cell data, decoded and toggled
  all 73 PNGs at 390 and 1440 CSS pixels with no external requests.
  Reviewed the affected rows of all pairs visually. Corrected stale
  introductory copy in the R106–108 panels. Compared Downloads and
  localhost responses byte for byte with the two offline files.
- aster-tui-review-109.html SHA256 5e673e05cb45be3d0af8e73380a6198592dc09f2d1c467f24ec70ef1e2836d13
- aster-tui-review-109-png.html SHA256 40540bede33804f699f47cf7ac4f05c717c352be2869268243d478fc694187cd
- cargo clippy --locked -p aster-pager --all-targets --no-deps and
  cargo check --locked --workspace --all-targets passed with existing
  warnings. No queue_pane.rs diagnostic in the Clippy log. cargo fmt
  --all -- --check and git diff --check passed.
- shipped_tui_e2e-5b36300a0da1dfd8 --test-threads=2 with the R109
  pair passed 62, failed zero and ignored two in 182.18 seconds.
  The mouse stop, Ctrl+C and send-now stalled-turn case and ordered
  queue drain both passed.

### Explicitly not claimed

The 213 probes exercise local input routing. They do not establish
remote completion for every action. The bounded model is not a proof
of Rust code or of the entire interface. In a ten-row terminal with
the queue focused, the status row is hidden. The deadline case was
run separately on R108 only. No live DeepSeek test ACL was supplied.
No native Windows or Linux verification or release in this round.

## R110 and R111 — short running queues

On macOS arm64 with Rust 1.97.1, the R109 matrix showed no stop
control at ten rows. A full pager draw at 40×7 panicked at (1, 7)
in PromptWidget::render_info_line via Buffer::set_stringn. Reserving
one row for the draft now bounds the borderless info line. The running
queue keeps both frame separators and a stop row. Under pressure,
shrink the history minimum to one, reduce queue rows to one, shorten
the prompt, then omit shortcuts. A changed queue viewport reveals
the focused item without re-centering every wheel draw.

- Isolated gallery110 --nocapture --test-threads=1 on copies of
  the pager crate used 1, 2, 3 and 5 prompts, 20, 40, 80, 120 columns,
  heights 7 through 16 and 24. Baseline panicked in 24 cases and
  omitted stop in another 24. Retained 152 real before buffers.
  All 176 final draws retained the selected ordinal, cancel label,
  stop and composer. Verified 528 actual left-button dispatches
  (start, middle and end of the stop label) against CancelTurn and
  the unchanged queue count. All 16 sheets visually inspected.
- The initial new regression expected the hit area without the
  intentional leading space. After checking turn_status.rs the test
  asserts the exact seven cells. cargo test --locked -p aster-pager
  --lib -- task_icon_mouse_tests:: views::agent:: prompt_widget::
  queue_pane:: --test-threads=1 passed 427. The same test executable
  passed 10,726 with --test-threads=1 and four with --ignored
  --test-threads=1. cargo clippy --locked -p aster-pager --all-targets
  --no-deps, cargo check --locked --workspace --all-targets,
  cargo fmt --all -- --check and git diff --check passed. Existing
  Clippy findings include some_filter on the unchanged info_rect_y
  expression and two manual_filter findings elsewhere in the widget.
  The macOS test linker warned about compact unwind table size.
- Temurin 21, tla2tools 1.7.4, tlc2.TLC -workers 1 -config
  RunningQueue.cfg RunningQueue.tla passed 360 distinct states for
  7–16 rows and all selected positions for one to eight prompts.
- cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp
  produced 6b3d50b1ecd321c31eedbd8a740aad4bc367379e for both binaries.
  The native fullscreen scroll and SIGCONT recovery test passed once.
  With that pair, RUST_MIN_STACK=8388608 and --test-threads=2 the
  tui_913_hermetic executable passed 15.
- A diagnostic copy of queue_drains_three_follow_ups_in_order_once
  added Up and six PTY resizes before releasing the held reply.
  An initial direct rustc probe mixed Tokio artifacts, failed on store
  verification and was discarded. Matched tokio and tokio_util to the
  built Core fingerprint. rustc --edition=2021 --test, then the
  resulting binary with queue_drains_three --nocapture --test-threads=1
  passed including the existing ordered request and store assertions.
  Verified selected row, stop and composer positions in all six VT100
  captures. Visual review caught unsupported indexed grayscale in the
  HTML canvas. Regenerated with xterm palette conversion and checked
  all six images again. Chromium verified all 176 and six images at
  widths 390 and 1440, zoom and restore, plus historical routes.
- Compared offline Downloads and localhost files byte for byte.
  SHA256 for aster-tui-review-110.html and -110-png.html respectively
  d0c90ebed16b90cd94e8608ae59b7df726753c49bd7acb0587ce016a1b8a32c7
  and ecc0a7729514e68e4f800ba7d08f424e6d4a62b185f52419f06d46e21825b040.
  For aster-tui-review-111.html and -111-png.html respectively
  31b7a80bd454d9d823183df51718f46a7cf367eb29c91fd18ff1ade9b11b1000
  and 0da56ab741bac98daa8b43a79e1def9b543f0e37861632b8eed783af7396d1d0.

## R112 — terminal frame boundaries

On the R110 pair the first shipped_tui_e2e --test-threads=2 run
passed 61, failed shipped_native_form_submit_cancel_and_reject and
ignored two. The recorded assertion showed a form title with no fields
and the old prompt below. The isolated unchanged test passed in
6.99 seconds. An unchanged suite retry passed 62 and ignored two.

A separate instrumented PTY recording of the passing case preserved
the bytes and VT100 cells. Replaying only through byte 16,188 produced
the title with neither field. Name and Amount started at offsets
16,576 and 16,861. The end marker finished at byte 18,939 and the
same parser now contained both fields. This reproduced the failure
mode without assuming an exact read boundary on the original run.

- The test readers now check the last complete synchronized output
  marker before accepting a matching screen. No input, field assertion,
  expected outcome, time budget or grading threshold changed.
- rustc --edition=2021 --test on the isolated replay with the shared
  readiness helper passed five including a byte-by-byte replay from
  title through synchronization end. cargo test --locked -p aster-acp
  --test shipped_tui_e2e -- --test-threads=2 passed 63 and ignored
  two. The same command with --test boundary_e2e passed 13.
- cargo clippy --locked -p aster-acp --all-targets --no-deps and
  cargo check --locked --workspace --all-targets passed with existing
  warnings, including acp_bin.into() in an unrelated proxy fixture.
  cargo fmt --all -- --check and git diff --check passed.
- Reviewed five 120×40 cases, including the incomplete byte prefix
  marked diagnostic, the presented card, two validations, submit and
  cancel. Chromium verified the complete report routes and standalone
  PNG decode and zoom at 390 and 1440 pixels. Both HTTP and Downloads
  copies matched the generated HTML byte for byte.
- aster-tui-review-112.html SHA256 fdc9d65741ee24769396ca6a05dd707d70b610d39b8c500aca03793a361ea7d7
- aster-tui-review-112-png.html SHA256 6ec5a91b4f976e81b2357ac54051306904d599f4e1b29ec6195f2b527e3507ab

### Explicitly not claimed

The byte prefix is not a presented frame. The readiness check models
the synchronized-update commands used by this renderer. It cannot
guarantee atomicity of unrelated unsynchronized programs. Validation
used a synthetic provider on macOS, not native Windows or Linux.

## R113 — field errors before padding

The PTY in R112 had two missing required values. Only the first
error was visible at 120×40. The second was hidden behind a scroll
marker despite spare vertical padding. Preserve the existing three-row
minimum where possible, use spare outer padding for body rows and
retain the separator space needed for the scroll markers.

- cargo test --locked -p aster-pager --lib -- elicitation_view::
  task_icon_mouse_tests:: parked_card --test-threads=1 passed 79.
  The resulting executable passed 10,727 serially and four with
  --ignored. cargo clippy --locked -p aster-pager --all-targets
  --no-deps and cargo check --locked --workspace --all-targets
  passed with existing warnings. cargo fmt --all -- --check and
  git diff --check passed.
- Temurin 21, TLC 1.7.4, tlc2.TLC -workers 1 -config
  ElicitationRows.cfg ElicitationRows.tla passed 87,360 distinct
  states. Expanded the body bound to twelve and checked that when
  body plus two separators fit, the visible rows include the body.
- cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp
  produced matching ID 88047ba6873ac69a00f8bc8114479e639bdbfec3.
  Fullscreen native scroll recovery passed. With RUST_MIN_STACK=8388608
  and --test-threads=2 the tui_913_hermetic executable passed 15 and
  shipped_tui_e2e passed 63 with two ignored. Running --ignored --exact
  goal_setup::goal_setup_deadline_returns_control_and_preserves_the_goal
  --test-threads=1 separately passed in 122.93 seconds.
- The real PTY form probe (rustc --edition=2021 --test,
  shipped_native_form_submit_cancel_and_reject --nocapture
  --test-threads=1) passed on both R110 and R113 with nine additional
  resizes. Reviewed 14 before and after pairs. In ten empty submissions
  or resizes the first version showed one standalone required error.
  R113 showed both in nine and retained a scroll cue at 40×12.
  Rechecked range rejection, submission and cancellation. Chromium
  verified 14 PNGs at 390 and 1440, zoom, restoration and the original
  gallery links. Downloads and localhost compared byte for byte.
- aster-tui-review-113.html SHA256 054391d058feb523d28facb6c22e963f7f5a4fca2aa89a5fc6139e6e86d6663c
- aster-tui-review-113-png.html SHA256 8602d9b3931b9232a633d952776b2cd3985065e3be2fa070ba00a62a8a62cbb1

### Explicitly not claimed

These checks do not establish scroll reachability. A subsequent wheel
probe exposed the stuck last error on the 40×12 card. See R114.

## R114 — reaching the last validation error with the wheel

On macOS arm64, Rust 1.97.1, the R113 CLI in a 40×12 PTY stopped
after the first down event. The renderer repeatedly moved the viewport
back towards the first error while Accept held focus. Both unsuccessful
form validation paths now reveal the first error once on submission.
The regression checks manual scrolling and resubmission.

- cargo test --locked -p aster-pager --lib -- elicitation_view::
  task_icon_mouse_tests:: parked_card --test-threads=1 passed 80.
  The same test binary with --test-threads=1 passed 10,728 with four
  ignored. With --ignored --test-threads=1 all four passed.
- Temurin 21 java -Xmx512m -cp tla2tools-1.7.4.jar tlc2.TLC -workers 1
  -config FormErrorScroll.cfg FormErrorScroll.tla generated 45,504
  states and visited 43,296 distinct states. An initial liveness check
  allowed stopping forever. The final model assumes weak fairness of
  Next for ongoing down, up and resubmit cycles. Fits and Traversal
  passed for 2–24 rows and 1–8 visible rows.
- cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp
  produced paired BUILD_ID 3aca8917556f4f5badda881cbb960ece6ccf9651.
  tui_mouse_scroll_recovery_e2e passed one. With ASTER_TUI_BIN and
  ASTER_ACP_BIN pointing to this pair, wheelprobe
  shipped_native_form_submit_cancel_and_reject --nocapture --test-threads=1
  passed against the local synthetic provider. Reproduced the same SGR
  wheel codes 65,65,64,64 at column 10 row 7. Visually compared five
  before/after pairs. The second down reveals the Ready error and
  removes the lower overflow hint. Two up events restore Name. Action
  rows and footer stay fixed. Chromium decoded five PNG comparisons
  at 390 and 1440 CSS pixels, checked zoom, restoration and gallery
  navigation. Downloads and loopback files matched the originals.
- aster-tui-review-114.html SHA256 164f080d6645d46890f06806f8557d4145f6ad01903ea650a8887ccdda60a980
- aster-tui-review-114-png.html SHA256 b3cc9c5aed5d7a436aa71081959ec21926a5dc71093f8f6c18257cf321494410
- tui_913_hermetic --test-threads=2 passed 15. shipped_tui_e2e
  --test-threads=2 passed 63 with two ignored in 182.54 s.
  cargo clippy --locked -p aster-pager --all-targets --no-deps and
  cargo check --locked --workspace --all-targets passed with warnings.
  The elicitation_view/state.rs:308 collapsible-if warning is outside
  this change. cargo fmt --all -- --check and git diff --check passed.
- Repeated the six-crate R108 source scan. The index was identical.
  The separate Downloads directory page links the full report and 48
  existing comparison files. All target paths resolved. Chromium at
  width 390 checked both file and loopback navigation, filtering by
  滚轮 and opening the R114 comparison.
  aster-tui-review-directory-114.html SHA256 9cf3c0c1b50f11d271ebf17d72c2c9fbde7b5e19feb2ea79a71c8ec5f94b71f8

### Explicitly not claimed

The model does not prove arbitrary Rust traces or liveness after
input stops. Neither the gallery nor the source scan establishes
all component combinations or all Markdown nesting. The ignored
deadline test ran separately on R113 only. No live DeepSeek run,
native Windows or Linux verification, release or issue closure here.

## R115 — tables in list items and quotations

macOS arm64, Rust 1.97.1, locked workspace, default features. A direct
list table emitted its bullet on a separate row, then lost both indentation
and any surrounding quote rails. A table following prose could add a
whitespace-only row. The failing list_tables_share test showed a bare
bullet followed by a left-aligned grid. Reuse the display-block first-row
join and the container continuation prefix, accounting for a checkbox
that the parser can include in the prefix. Deduct that prefix from the
grid width and translate link columns on every visual row. Test both
the list opening and a subsequent paragraph.

- cargo test --locked -p aster-markdown passed 536 with two ignored
  doc examples. cargo build --locked -p aster-markdown supplied the
  renderer for the comparison. Combined all 40 ordered quote, bullet
  and numbered parent sequences of depths zero through three with
  ten inputs covering hard breaks and links, headings, tasks, tables,
  fences, HTML breaks, math, rules, references and nested emphasis.
  Added six table edge cases. For each input, compared full rendering
  and StreamingMarkdownRenderer push_and_render per character plus
  finish_into_output with the crate's test style and no syntect at
  widths 20, 40 and 80, pretty and source. All 2,436 agreed on text,
  link coordinates and targets, and line source maps. Relative to
  R114, 41 table inputs changed in pretty mode at all three widths.
- cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp
  produced pair f5029a6e74dfadf16b089c274e3413d789fb663a.
  tui_mouse_scroll_recovery_e2e passed one. With ASTER_TUI_BIN and
  ASTER_ACP_BIN set to the matching pair, tui_913_hermetic and
  shipped_tui_e2e --test-threads=2 passed 15 and 63 respectively
  with two shipped cases ignored. cargo clippy --locked -p aster-markdown
  --all-targets --no-deps and cargo check --locked --workspace --all-targets
  passed with warnings. cargo fmt --all -- --check and git diff --check passed.
- Replayed three local-provider responses containing nine cases in
  the CLI PTY at height 46, sequentially resizing to 88, 48, 32, 24
  columns. Viewed all 12 before/after pairs. In 24 columns the task
  label stayed attached but Next occupied four rows. See R116.
  Chromium checked the 12 PNGs at 390 and 1440 CSS pixels, zoom and
  restore. Downloads and HTTP copies matched.
- aster-tui-review-115.html SHA256 bbf2fff107aafd1586b18d47c949c5d13e5096b5252a318b0a8b1e2420ddd666
- aster-tui-review-115-png.html SHA256 04ab53ed3905fdeb3efe54c5671f69b4339c899f444b3a2ee898850f68e454e5

### Explicitly not claimed

Text convergence does not establish correct layout or pointer handling.
The 406 inputs are a finite subset. Terminal evidence covers nine
selected inputs and does not cover all syntax or arbitrary nesting.

## R116 — short words in constrained table cells

The 16-cell renderer reproduction with a six-cell prefix showed Next
one letter per row. Recover gutters when the words fit a compact grid.
For short headings and insufficient space to average two text cells
per column even before word wrapping, allow labelled fields if compact
columns would still split words. A trial that also dropped grids for
long headings broke two six-column tests and was rejected. For the
new R115 link test, delimit a visible label by either the cell border
or whitespace so the same exact text and span assertions apply with
or without padding.

- cargo test --locked -p aster-markdown passed 537 with two ignored
  doc examples. Repeated the R115 matrix. All 2,436 streaming cases
  matched batch. Fourteen 20-column pretty results changed. Separately
  rendered all 46 table inputs at every width 14 through 40 and 80.
  For all 1,288, compared row display widths with the budget and actual
  link ranges against the positions of 链 and 接 in the rendered text.
  All fit, the labels reassembled and the spans matched.
- Temurin 21 java -Xmx512m -cp tla2tools-1.7.4.jar tlc2.TLC -workers 1
  -config NestedTable.cfg NestedTable.tla passed Safe, generating
  176,904 states and visiting 88,452 distinct states. This bounded
  model checks the aggregate grid budget, compact heading and word
  capacity, and preservation of padding when both fit.
- Same paired build command as R115, ID 752d7d1bfc0f624511dafe34fdc64d8d2108002e.
  Same PTY replay and resize sequence. Reviewed all 12 pairs. At 24
  columns the checkbox and nested quote cases kept both 链接 and Next
  intact. The 32-column three-level number case still wraps heavily.
  Both CSS widths decoded all 12 images and supported zoom and restore.
  Chromium reopened Downloads and compared all 406 inputs, 2,436 current
  outputs and link records against the capture. Directory search opened
  the comparison offline and via loopback, with 50 report targets.
- aster-tui-review-116.html SHA256 3a465b0d86373632c5d48295ad7f24eca6d277c440167c4af4fb1f24ab2a9a9d
- aster-tui-review-116-png.html SHA256 aec2dcb43fa5ab7d001da7147bc3c1d4c0b3dcaa4a4c5220e2dedb570ae7b120
- aster-tui-review-directory-116.html SHA256 591b4117ca656a7569f34bc50044c0dc75e1e3819e097175aef504baa06d9fdb
- tui_mouse_scroll_recovery_e2e passed one. With the R116 pair,
  tui_913_hermetic --test-threads=2 passed 15, shipped_tui_e2e
  --test-threads=2 passed 63 with two ignored. cargo test --locked
  -p aster-pager --lib nested_table_link_hit_map passed one. Compared
  every visible buffer cell with VisibleLinkMap at seven successive
  widths, including both cells of each Chinese glyph. The same binary
  with --test-threads=1 passed 10,729 with four ignored and with
  --ignored --test-threads=1 passed four. cargo clippy --locked
  -p aster-markdown --all-targets --no-deps passed with existing
  mermaid and sorting warnings. cargo check --locked --workspace
  --all-targets passed with warnings before the pager test addition.
  cargo fmt --all -- --check and git diff --check passed.

### Explicitly not claimed

The bounded budget model does not prove the Rust allocator, Unicode
segmentation, record wrapping or liveness. No external URL was opened
by the hit-map test. The 32-column triple numbered case remains narrow
when the timestamp reserves ten columns. No live provider, non-macOS
runtime, release or issue closure here.

## R117 — real PTY replay of all 406 nested inputs

Used the R116 pair, Rust 1.97.1, macOS arm64. A separate probe built
from tui_mouse_scroll_recovery_e2e with rustc --edition=2024 --test
served the R115 inputs from a local synthetic provider. Ran 41 prompts
with unique Case labels in ten-input groups (six in the last group).
All 41 reached ENDMARK and completed four sequential resizes at height
110 and widths 88, 48, 32 and 24. Verified the labels, nonempty content
and end marker on all 164 VT100 screens. Rendered those cells with the
same browser canvas renderer and embedded the PNGs in one standalone
HTML. Chromium at 390 and 1440 CSS pixels checked search, reset,
navigation, fullscreen image decode and dismiss. Compared all 406
source strings and all 1,624 cropped regions pixel for pixel with their
source PNGs. Repeated on the downloaded file. No network requests.

Visually inspected all 41 contact sheets. The reference panels compare
the message portion, with full screens available by clicking the image.
Cases 024 and 394 lost continuation indentation in highlighted fences.
Cases 054 and 074 duplicated quote rails. Mixed quote/list display math
can orphan the marker (076, 106). Narrow nested tasks such as 392 wrap
away from their marker. The 51-entry directory resolves all files and
finds the new page by title in both local and loopback modes.

- aster-tui-review-117-png.html SHA256 12c2113d3fa40482746253f52a866058be9735411a9a70783b2bad4df4fa1f02
- aster-tui-review-directory-117.html SHA256 43b48840f01f955d1e774c9320ca99e97204c72b35fb03f2db801e0e39a9386e

### Explicitly not claimed

The 406 samples share reply context within each group. The image
checks establish reproduction of captured cells, not acceptance of
every layout. No claim of arbitrary Markdown or all-widget coverage.

## R118 — list fences and display equations

macOS arm64, Rust 1.97.1. R116 follow-up cargo clippy --locked
-p aster-pager --all-targets --no-deps passed with existing warnings.
No new diagnostic on the link test. cargo check --locked --workspace
--all-targets completed successfully with warnings after the R118
edits. Cargo waited for other builds using the shared debug directory.
While queued, ran rustc --edition=2024 --test against the pinned
Cargo test dependencies. Observed two missing columns and an extra
empty line after the closing fence, then separately observed a bullet
and rail stranded above a displayed matrix. These were direct test
builds. The queued Cargo filter itself ran only after the fixes landed
in the working tree.

Syntax highlighting now preserves each continuation prefix for a
fence beginning on the marker line. Retain the original list and
quote prefix only once. Identify opening fences by parser range so
a closing fence cannot toggle a spurious separator. Math joins a
marker across parser-recognized quote positions, restoring those
positions on matrix continuations. Existing list fences following
prose still dedent. The new tests check both highlighting modes,
code copy metadata, raw mode, nested matrices and multiline math.

- cargo test --locked -p aster-markdown passed 539 and skipped two
  doc examples. cargo clippy --locked -p aster-markdown --all-targets
  --no-deps passed with existing suggestions in mermaid.rs and the
  column sort in parse.rs. cargo fmt --all -- --check and git diff
  --check passed. No changed-line warning identified.
- cargo build --locked -p aster-markdown and the R115 matrix with
  Syntect and the bundled Tokyo Night theme. All 2,436 matched on
  streamed and batch text, source lines and link coordinates. Across
  three widths 108 pretty fence, 42 source fence and 30 pretty math
  results changed. Source fences recovered the missing indentation.
  Checked the two code lines at the same column and same rail count
  and the formula on a single line before pager wrapping.
- cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp
  produced paired ID 7d91cb534792c6448ec7b3681e281bb2d7890d73.
  tui_mouse_scroll_recovery_e2e passed one. tui_913_hermetic
  --test-threads=2 passed 15. Repeated all 41 R117 responses on
  this pair. The offline HTML contains 164 before and 164 after PNGs.
  Chromium compared all 3,248 regions to source PNGs and verified
  source text, search, six shortcuts, version switching, opening and
  closing the full screen, previous, next and reset. Checked at
  390 and 1440 CSS pixels. Downloads and loopback matched.
- Visually compared the 40 fence and 40 equation inputs across four
  widths on eight new sheets. At 88 and 48 columns, the number of
  samples with code text misaligned dropped from 36 to zero and the
  number with a split formula from ten to zero. This count excludes
  padding and rail-only rows. The pager still inserts an internal gap
  when the first line starts with a list marker and later lines start
  with a quote rail, including 074 and 104. At 24 and 32 columns, 21
  code examples each still wrapped or misaligned. One formula wrapped
  at 24 and seven at 32. See 304 and 394 for particularly narrow code.
- aster-tui-review-118-png.html SHA256 ea09f282607dc4cc0519ec8aa295c3586941ccb0e45485e0798900ee5954babe
- aster-tui-review-directory-118.html SHA256 91105aa1111a178f1415364bc6e566ada9cdeceb81247e28097322bab5892f57
- shipped_tui_e2e --test-threads=2 with ASTER_TUI_BIN and
  ASTER_ACP_BIN on the R118 pair passed 63 with two ignored in 161.55 s.

### Explicitly not claimed

The deadline and live DeepSeek cases were skipped on this build.
No native Windows or Linux run, no general proof of Markdown
correctness and no claim that all remaining layout or interaction
states are verified. The R116 TLC check covers aggregate table
budgets only. No release or issue closure.

## R119 — a single card for fences opened by lists

On macOS arm64 with Rust 1.97.1, cargo test --locked -p aster-pager
--lib list_opening_a_quoted_fence reproduced six rows instead of four.
The parser emitted a styled number before the first quote rail. The pager
mistook the resulting change in measured rail width for a new card.
Wrapping, selection and padding now use the same prefix with blank cells
in place of repeated markers. Explicit code indentation survives copying.

- cargo test --locked -p aster-pager --lib markdown_indent_tests passed
  8. The resulting library binary --test-threads=1 passed 10,731 and
  skipped 4. With --ignored --test-threads=1 all four passed separately.
- cargo clippy --locked -p aster-pager --all-targets --no-deps first
  rejected a prefix slice. Replaced it with iter().take(count). Clippy
  then passed with warnings elsewhere and the above test counts held.
- Temurin 21 java -Xmx512m -cp tla2tools-1.7.4.jar tlc2.TLC -workers 1
  -config CodeCardWidth.cfg CodeCardWidth.tla checked Fits for 402,402
  distinct states, generating 804,804 with no errors.
- cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp
  yielded paired IDs d5a8929294c6a2e9f08c02776ed9366fe9f955db and,
  after the iterator change, f96a399f4e06da9db3df8296cf84e39fd03c70d1.
  Both passed tui_mouse_scroll_recovery_e2e (1) and tui_913_hermetic
  --test-threads=2 (15). Both passed shipped_tui_e2e
  --test-threads=2 (63, two skipped). Each used its own ASTER_TUI_BIN
  and ASTER_ACP_BIN.
- Replayed all 41 R117 PTY responses on both builds. The 1,624 case
  bodies agreed cell for cell after the iterator change. Differences
  were confined to first heading rows at widths 88, 48 and 32.
  Chromium validated all 3,248 before/after crops against the 328
  embedded screen PNGs, navigation, filters and the two display modes.
  File and loopback copies matched. Checked the 53-entry index and
  report at 390 and 1440 CSS pixels.
- Visually compared the 40 fence cases before and after at four widths
  on four paired sheets. At 88 and 48 columns, 12 split cards each
  became zero. At 32 columns, 21 wrapped or misaligned samples became
  seven. At 24 columns, 21 became one. Cases 074, 104 and 224 keep
  continuous rails. Case 394 still wraps Start into three pieces at 32.
- cargo check --locked --workspace --all-targets passed with warnings,
  cargo fmt --all -- --check and git diff --check passed.
- aster-tui-review-119-png.html SHA256 b4f20d12ce2091f12baf68dec0266d9a38019e78f85631dadcd5861af5557c67
- aster-tui-review-directory-119.html SHA256 c19311b16770b6bcd99eaf1c1c7cf5b69f1415d03c12782231380954137ab1d3

### Explicitly not claimed

The bounded width proof assumes a prefix narrower than the viewport.
No proof of Rust execution, complete interaction coverage, native Linux
or Windows checks, live-provider run, release or issue closure.

## R120 — narrow multiline reply timestamps

The previous real PTY reserved a ten-column clock gutter across a
multiline reply at 32 columns. That left 14 columns of text, fewer
than the 16 available at 24. In the standalone renderer cargo test
--locked -p aster-pager --lib wider_compact_viewport reproduced the
selection model receiving 17 instead of 27 columns. For multiline
agent output before soft wrapping, suppress the clock when less than
30 columns are available. Prompt and single-line rules stay unchanged.

- macOS arm64, Rust 1.97.1, default features. cargo test --locked
  -p aster-pager --lib scrollback::render:: passed 79, including a
  32/48/32 resize with the same entry. The resulting test binary
  --test-threads=1 passed 10,732, four ignored. A separate --ignored
  --test-threads=1 passed all four.
- cargo clippy --locked -p aster-pager --all-targets --no-deps and
  cargo check --locked --workspace --all-targets passed with warnings.
  The screen_y loop counter in scrollback/render.rs is outside the
  change. No new diagnostic on edited lines. cargo fmt --all -- --check
  and git diff --check passed.
- Temurin 21 java -Xmx512m -cp tla2tools-1.7.4.jar tlc2.TLC -workers 1
  -config MessageClock.cfg MessageClock.tla passed Fits, generating
  4,020 states, 2,010 distinct. Models available widths 0 through 200,
  five message classes and both clock settings.
- cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp
  gave both executables ID 4d9878635e50dfb153dda16d582a38798e97ac97.
  With this pair tui_mouse_scroll_recovery_e2e passed one and
  tui_913_hermetic --test-threads=2 passed 15.
- R117 PTY replay with this pair passed 41 groups. Reviewed 406 inputs
  at 32 columns across nine new contact sheets. The seven code wraps
  and seven broken equations at this width cleared. Other case bodies
  at 88, 48 and 24 columns matched R119 cell for cell. At 88 and 48
  only the first heading per group differed. Chromium validated 3,248
  before/after regions, navigation, search and full-screen zoom at
  390 and 1440 CSS pixels. Opened the 54-entry catalog both offline
  and over loopback. The self-contained HTML copies matched.
- aster-tui-review-120-png.html SHA256 c806659d6f1b00e2ff15ebf3e51160cdc27b05900429e9eae2780621b649866d
- aster-tui-review-directory-120.html SHA256 9d730d47618bba884f772dada6c0d3f906cda1fca08154331150b7b6d62d9eb9
- shipped_tui_e2e --test-threads=2 passed 63 with two ignored.
  --ignored --exact goal_setup::goal_setup_deadline_returns_control_and_preserves_the_goal
  passed separately in 122.39 seconds on the same pair.

### Explicitly not claimed

At 24 columns the triple number in 394 and 396 leaves four cells
for the body. The code and equation still wrap. Nested link
continuations such as 390 begin to the left of the innermost text.
The bounded clock model does not guarantee monotonic width at the
clock threshold, verify Rust behavior or prove interaction coverage.
No ASTER_CONFIG_FILE for the live DeepSeek case. No native Windows
or Linux run, release, issue closure or claim of full coverage.

## R121 — nested link targets and narrow scrollback padding

On macOS arm64 with Rust 1.97.1, cargo test --locked -p aster-pager
--lib -- nested_list_wrap overlay_link_wrap_matches failed both cases.
For three numbered levels the continuation started at column 7 in
the buffer instead of 15. The formatter had consumed just one marker.
It now replaces every structural marker or task box with equal-width
spaces on continuation rows and retains the quote rails. The tests
compare reconstructed selection text and inspect each cell under the
URL fragments, including after repeated quote and list prefixes.

At 21 scrollback columns a second regression test measured just 16
text columns. The first attempt compacted two 20-column layouts that
have fixed text anchors. Both existing assertions failed. Keep the
configured insets below the width at which the 18-column text budget
and the minimum pads can fit. The same calculation controls estimated
height, measured wraps, selection, grouping headers and actual rows.
The hidden-accent path retains its configured padding.

- cargo test --locked -p aster-pager --lib -- markdown_indent_tests
  scrollback::render:: scrollback::wrappers::entry_renderer
  scrollback::layout:: passed 128. The earlier combined run showed
  three theme-sensitive failures under concurrency while all 88
  passed serially. Used the existing pin_theme guard and repeated
  the final 128-test binary filter three times in parallel test mode.
  All passed. The full binary --test-threads=1 passed 10,734 and
  --ignored --test-threads=1 passed the remaining four.
- cargo check --locked --workspace --all-targets and cargo clippy
  --locked -p aster-pager --all-targets --no-deps passed with warnings.
  No diagnostic located on the changed lines. cargo fmt --all -- --check
  and git diff --check passed.
- Temurin 21 java -Xmx512m -cp tla2tools-1.7.4.jar tlc2.TLC -workers 1
  -config EntryInsets.cfg EntryInsets.tla passed Safe and Stable,
  26,082 states generated, 13,041 distinct. Widths 0–160, configured
  insets 0–8. Safe checks the compact allocation. Stable checks that
  changing from configured to compact insets cannot reduce available
  body width, before reserving any timestamp.
- cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp
  produced paired ID 1ede96f1ec31d2a22219ab5c6faa2b936d99bc20.
  tui_mouse_scroll_recovery_e2e passed one, tui_913_hermetic
  --test-threads=2 passed 15.
- The R117 real PTY replay captured all 41 responses at 88, 48, 32
  and 24 columns. Compared 1,624 before and 1,624 after regions against
  embedded PNGs in Chromium. Checked search, navigation, zoom, version
  toggling and the 55-entry directory at 390 and 1440 CSS pixels.
  Offline and HTTP files matched. The 24-column review covered all
  406 cases on nine sheets. Cases 394 and 396 now display uninterrupted
  code words and a complete equation. For the 40 hard-break link inputs
  all 32 wrapped samples at 48 columns and all 40 each at 32 and 24
  columns aligned their soft continuations to Start. At 88 no soft
  wraps were required.
- The 22-column screen scrolled the first heading away at 110 rows.
  Reran 390–399 at 148 rows for all 15 widths 22–36 inclusive.
  Verified the source images, all ten headings plus ENDMARK, all 15
  width controls and image sizes. Compared the three sheets visually.
- aster-tui-review-121-png.html SHA256 3aec5b25547173407692eb333935656aa026597ed07c1904e970de126bfe0d52
- aster-tui-review-directory-121.html SHA256 1ed1c71b955e2a1520df72fd911cd2b3e5babeeadba54e6309a2867760d410d9
- shipped_tui_e2e --test-threads=2 passed 63 with two ignored.
  --ignored --exact goal_setup::goal_setup_deadline_returns_control_and_preserves_the_goal
  passed separately in 124.41 seconds.

### Explicitly not claimed

The proof checks width, not a fixed start column. The zero-based origin
is 4, 3, 4 at terminal widths 23, 24, 25 for this layout. At 22–23
columns the deepest lists leave very little body space. Case 392 can
separate a task marker and text and 393 still wraps short table values
at intermediate widths. No claim of full interaction coverage, native
Windows or Linux verification, live DeepSeek verification without
ASTER_CONFIG_FILE, issue closure or publication.

## R122 — nested task labels at narrow widths

On macOS arm64 with Rust 1.97.1, the 18-column Markdown test failed
before the change because three ordered markers and the checkbox consumed
the entire row. In formatted mode, move the innermost task to its own
row when less than six body cells remain and the enclosing quote rails
allow a smaller indent. Preserve rail positions and raw Markdown.

- cargo test --locked -p aster-markdown passed 541, two doc examples
  ignored. cargo build --locked -p aster-markdown passed. The R118
  character-at-a-time probe matched batch text, hyperlink ranges and
  source maps for 406 inputs × 7 widths (14, 18, 20, 22, 24, 40, 80)
  × formatted and raw mode, 5,684 comparisons.
- cargo test --locked -p aster-pager --lib -- compact_task_link
  markdown_indent_tests scrollback::render:: scrollback::wrappers::entry_renderer
  scrollback::layout:: passed 129, including comparing URL fragments
  with the actual painted cells.
- cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp
  produced paired ID 2108457ca964281d787828e15fd797507ca9d1b1.
  tui_mouse_scroll_recovery_e2e passed one and tui_913_hermetic
  --test-threads=2 passed 15. The ignored goal setup deadline test
  passed separately in 126.97 seconds.
- Compared R121 and R122 using the same 41 PTY responses at 88, 48,
  32 and 24 columns. Excluding first headings, only 15 task bodies
  changed at 24 columns. Reviewed the 40 before/after task pairs at
  24 columns and the 15 pairs for Case 392 at 22–36 columns. Both
  bullet/checkbox/short label groups stayed intact and aligned in
  35/40 at 24 columns (previously 20/40), 40/40 at each other main
  width. Chromium checked screenshot crops, version switching, zoom,
  navigation and the 15 edge widths at 390 and 1440 CSS pixels.
  Reopened the 56-report index offline and over loopback. The downloaded
  report matched the HTTP response.
- aster-tui-review-122-png.html SHA256 ec8542086b86b3bf981fcf239c3029cfc6adc8578beced7efc0913e828c0559f
- aster-tui-review-directory-122.html SHA256 cc89c517d99aa2b354f9f1bbfcf4eb6549339f8cd100427de097b620a0718401
- The same pager test binary passed 10,735 serially and four more
  with --ignored. shipped_tui_e2e --test-threads=2 passed 63, two
  ignored including the deadline case run above.
- cargo clippy --locked -p aster-markdown --all-targets --no-deps and
  the equivalent aster-pager command finished with warnings. The two
  Markdown suggestions concern unrelated Mermaid parsing and existing
  table column sorting. No new warning identified in the changed lines.
- cargo check --locked --workspace --all-targets, cargo fmt --all -- --check
  and git diff --check passed.

### Explicitly not claimed

At 24 columns, Cases 192, 282, 312, 342 and 372 still split short
labels after deeply indented quote rails. Case 393 and the origin shift
reported in R121 remain open. The 155 of 160 task-label checks measure
only these inputs and sizes. No full interaction or copy fidelity audit,
formal proof of this layout, native Linux or Windows run, live DeepSeek
run without ASTER_CONFIG_FILE, issue closure, push or release is claimed.

## R123 — quote rails in compact task lists

On macOS arm64 with Rust 1.97.1, R122 left Cases 192, 282, 312,
342 and 372 with split labels at 24 columns. The quotes opened after
the immediate parent item now move with the task. The renderer emits
separate repeated rail spans so a continuation can recover its full
indent. A focused link check initially measured column 6 instead of 12
in the nested outer-quote example. A PTY replay showed the same six-cell
shift in the displayed URL. A separate parallel run failed the unrelated
clock/code test, which passed on serial replay.

A probe also exposed 51 mismatches between the two task body columns
in Cases 142, 162 and 232 at widths 1–17. Quotes emit transforms for
later lines before child transforms. A binary search on those unsorted
positions had placed a break ahead of the outer bullet substitution.
Ordering transforms by source start at the end of parsing fixed the
repeated bullets. All three new Markdown tests failed on the respective
intermediate implementations before the fixes.

- cargo test --locked -p aster-markdown passed 544 with two doc examples
  ignored. cargo build --locked -p aster-markdown passed. R118's scalar
  streaming probe matched batch text, links and line maps in 5,684
  comparisons at 14, 18, 20, 22, 24, 40 and 80 cells in both modes.
- tlc2.TLC -workers 1 -config QuotedTaskInset.cfg QuotedTaskInset.tla
  with Temurin 21 and tla2tools 1.7.4 explored 3,520 distinct states.
  For 0–3 containers chosen from quote, bullet and two-digit number,
  and widths 1–88, the modeled body fits at least six cells of label
  when the viewport has 18 or more cells. The model also checks that
  the indent cannot grow and preserves room for outer and inner rails.
  The public Rust renderer separately produced equal Start and Next
  columns in all 3,520 cases, with at least six cells left at widths
  18 and above. This is a bounded arithmetic model and a separate
  implementation check, without a proof of their equivalence.
- The R108 syntax scan of 860 files yielded 63 Markdown references
  with 46 unique names. TextMergeWithOffset over aster_markdown_core
  offset_events emitted 34 of these names for the original 406 inputs.
  Ten further inputs reached the other 12 names and also produced
  TagEnd::FootnoteDefinition. The HTML shows input counts and byte
  ranges from isolated parser calls. The terminal replays group ten
  inputs in a response, so adjacent Markdown can affect presentation.
- All 46 names also appeared on replaying the 42 grouped parser inputs.
- cargo test --locked -p aster-pager --lib -- --test-threads=1
  compact_task_link markdown_indent_tests scrollback::render::
  scrollback::wrappers::entry_renderer scrollback::layout:: passed 129.
  The same binary passed 10,735 serially and four with --ignored.
- The linker ran out of disk on an intermediate CLI build. Removed
  obsolete temporary review executables, retaining screenshots, logs
  and HTML. cargo build --locked -p aster -p aster-acp --bin aster
  --bin aster-acp then produced pair ID 28b439d6fa69fc5f444fc38ad6e7550cb4ad32a9.
  tui_mouse_scroll_recovery_e2e passed one and tui_913_hermetic
  --test-threads=2 passed 15.
- Compared R122 and the new pair at every terminal width 22–36 for
  Cases 142, 162, 192, 232, 282, 312, 342 and 372, with height 148.
  Case 192 previously lost some or all of Start at 22 and 23. Both
  labels were present in 118/120 before and 120/120 after, with both
  intact on their checkbox rows in 89/120 before and 111/120 after.
  Counting bullet glyphs alone missed a residual literal dash on
  R122 Case 142 at 22 and 23 columns. Reviewed the two comparison
  sheets and included literal dashes in this count for the eight
  controlled inputs, which contain no prose dashes. Correct marker
  totals improved from 118/120 to 120/120.
- At 24, 32, 48 and 88 terminal columns the task check passed
  160/160, previously 155/160. Checked the two 24-column sheets,
  all eight affected inputs at 15 widths grouped by identical painted
  rows, and two supplemental sheets. At 24 columns the buffer comparison
  found changes in 12 task bodies. At 32, 48 and 88 no other bodies
  changed, excluding first headings.
- The ten extras gave 140 more matching streaming/batch comparisons.
  The VT100 capture omits strikethrough. A second PTY run captured
  SGR 9 and 29 around the two intended Chinese characters at all four
  widths, shown in the report. E007–E009 still have short URL fragments
  on narrow screens, including an isolated slash or closing parenthesis.
- shipped_tui_e2e --test-threads=2 passed 63 with two ignored. The
  ignored goal_setup::goal_setup_deadline_returns_control_and_preserves_the_goal
  passed separately in 130.03 seconds.
- cargo clippy --locked -p aster-markdown --all-targets --no-deps
  and the same command for aster-pager passed with existing warnings.
  The Markdown suggestions concern Mermaid and table sorting, outside
  the changes. cargo check --locked --workspace --all-targets,
  cargo fmt --all -- --check and git diff --check passed.
- Chromium initially timed out clicking an event inside a closed
  disclosure. Replayed all shortcuts with their owning sections open.
  Rechecked both sets of 1,624 crops, the 40 supplemental canvases,
  eight comparison sheets, zoom and navigation at 390 and 1440 CSS px.
  Reopened the offline and loopback 57-report indexes and compared
  downloaded HTML with the HTTP response.
- aster-tui-review-123-png.html SHA256 6dcb1f82af1c3a657de062a36ce79d1572f8e4ed8591cc8c5108950c3147cd47
- aster-tui-review-directory-123.html SHA256 4061b49e08b1c8ba95dbbc6bca6e51bad83b65b93c6090de6fb18a3fa74b9890

### Explicitly not claimed

Nine of the 120 edge samples still wrap short labels at terminal widths
22 or 23. Table Case 393 and the gutter shift remain open. The event
inventory counts names, not parser branches, complete component state
coverage, real clicks or cross-platform visual fidelity. No Windows,
Linux, live DeepSeek without ASTER_CONFIG_FILE, full product proof,
issue closure, push or release is claimed.

## R124 — sharing the scrollbar gap with narrow messages

On macOS arm64 with Rust 1.97.1 the regression test
narrow_scrollback_shares_the_gap_without_shifting_the_text first
failed at 22 terminal columns with a 14-cell body. The normal fullscreen
layout now uses one cell of the scrollbar gap when retaining it would
displace the left padding or leave fewer than 17 cells. Below the width
needed for both insets the block yields right padding first. The accent
and outer selection margin stay in place.

- cargo test --locked -p aster-pager --lib -- --test-threads=1
  views::agent:: composer_layout_tests compact_task_link
  markdown_indent_tests scrollback::render::
  scrollback::wrappers::entry_renderer scrollback::layout:: passed
  191. The same binary passed 10,736 serially plus 4 with --ignored.
- tlc2.TLC -workers 1 -config ScrollbackSpacing.cfg ScrollbackSpacing.tla
  with Temurin 21 and tla2tools 1.7.4 explored 52,164 distinct states
  without invariant violations. This models terminal widths 0–160,
  block padding 0–8 on either side and gaps 0–3, a one-cell outer
  left margin and a rightmost scrollbar. The ordinary viewport and
  padded entry body do not shrink as width grows. The default 2/2/1
  configuration keeps the left inset at two cells at 22 and above.
  EntryInsets.tla documents the earlier R121 policy for right padding.
- cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp
  produced paired ID 13fc679c2e882b8ae5a16bde55346f08890af3b1.
  tui_mouse_scroll_recovery_e2e passed one. tui_913_hermetic
  --test-threads=2 passed 15. The isolated ignored goal setup deadline
  case passed in 127.05 seconds.
- Replayed 40 replies of ten cases at 22 and 23 columns, height 148.
  All 80 had their 10 headings plus ENDMARK. Body headings started in
  column 4 (zero-based) throughout. Both labels remained intact and
  aligned on 80/80 task samples. Inspected paired sheets for the eight
  edge cases at 22–36 columns, grouping identical painted row pairs.
- In an independent native PTY run on 36 and 18 rows at widths 22–26,
  SGR drag selected exactly the five cells of Start in 10/10 cases.
  Six upward notches exposed earlier history, twelve downward returned
  the label to its original screen coordinates in all ten. Saved four
  full frames per size, including the selection adjacent to the track.
- shipped_tui_e2e --test-threads=2 passed 63 with two ignored, including
  the deadline case run separately above. cargo clippy --locked
  -p aster-pager --all-targets --no-deps and cargo check --locked
  --workspace --all-targets completed with warnings. No clippy diagnostics
  pointed at the two edited Rust files. cargo fmt --all -- --check
  and git diff --check passed.
- Reviewed the 80 narrow task crops and 40 mouse state crops. Chromium
  exercised the 80 narrow entries at 390 and 1440 CSS pixels and matched
  120 images against the captures. Checked the 58-report index offline
  and over localhost. The HTTP report matched the Downloads copy.
- aster-tui-review-124-png.html SHA256
  be78d603e38a7e6150f2bbf5148e26f87f78081f6fe8e89e312be4a45cf2de05
- aster-tui-review-directory-124.html SHA256
  554f04d3e250db6c94e5b4996a39a301bf0c6b637d9fab488243b557772f6f6a

### Explicitly not claimed

At 23 by 18 the label starts at x=15, one cell left of its neighbors.
9/10 mouse scenarios thus share the expected x=16 anchor. In table 393
Start wraps at 22–23 and Next at 30–31. Long URLs can split. No claim
about clipboard contents, live DeepSeek (ASTER_CONFIG_FILE unavailable),
other platforms, exhaustive UI or button coverage, repository-wide formal
verification, issue closure, remote push or release.

## R125 — compact history alignment and copy notification overlap

On macOS arm64, Rust 1.97.1, cargo test --locked -p aster-pager --lib
narrow_scrollback_shares_the_gap failed at 23×18. In a pane with origin
x=7 the actual text started at 10 instead of 11. The compact path
discarded the separator even when adding one column shifted text left.
Keep it only if permitted and it restores the configured left inset.

- Repeated the R124 focused command for 191 passes, now checking both
  heights at 22–30 columns. The resulting binary passed 10,736 tests
  serially and four separately with --ignored.
- tlc2.TLC -workers 1 -config ScrollbackSpacing.cfg ScrollbackSpacing.tla
  checked both compact and ordinary spacing with the R124 bounds,
  104,328 distinct states and no invariant violation.
- cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp
  produced paired ID 050869d0166c29a6cc7cc7c17481e0b6b9f4a821.
  tui_mouse_scroll_recovery_e2e passed one, tui_913_hermetic passed 15.
- Replayed the same PTY sequence as R124. Ten of ten sizes now show
  Start at x=16 before drag, on drag and after return, up from nine.
  Each drag highlighted exactly five cells. A second run waited 2.2 s
  after six upward wheel events, then sent six more. All ten showed an
  earlier history number and brought Start back after 12 downward events.
  This does not imply returning to the tail. Some still showed ▼.
- Reviewed comparison sheets including 80 paired captures and 40
  additional scrolling captures. Chromium at 390 and 1440 CSS pixels
  checked 120 PNGs against source bytes and dimensions, six search cases
  and horizontal overflow. Verified the 59-report index over localhost
  and offline. The HTTP response matched Downloads.
- The R108 syn scan of 860 files found 359 drawing signatures, 40 mouse
  functions, 24 page or mode variants, 63 Markdown references, 36 hit
  fields and 60 control variants. In the 582-row index 28 hit fields
  map to current passing tests with varying depth, six to R81 and two
  have no painted target. Control evidence links by group and item
  number reflect R92 and R93, not a fresh replay of those 58 actions.
- cargo clippy --locked -p aster-pager --all-targets --no-deps and
  cargo check --locked --workspace --all-targets finished with warnings.
  No clippy warnings pointed to either edited Rust file. cargo fmt
  --all -- --check and git diff --check passed.
- aster-tui-review-125-png.html SHA256
  67f8ebeda6bb64507fa17f8e19764412bccf2156e9fd96ebc2f4a8ed1c053004
- aster-tui-review-directory-125.html SHA256
  d4f6609c4945db71b65cd417797b92a3195c70bd1f4be3e9e248ade4d0e63d42
- shipped_tui_e2e --test-threads=2 passed 63 with two ignored. The
  isolated goal setup deadline case passed separately in 127.01 s.

### Explicitly not claimed

At 23×36 the transient Copied! toast painted over the digits of history
34 on row 29. They returned after waiting without scrolling. Similar
overlap appeared at 22×18 and 24×18. The /copy tip can also clip. This
round does not fix these, verify clipboard contents, prove complete
history recovery or establish exhaustive UI coverage. Live DeepSeek
requires ASTER_CONFIG_FILE. No cross-platform, release or issue-closure
claim.

## R126 — history occlusion, toast width and return to bottom

On macOS arm64, Rust 1.97.1, cargo test --locked -p aster-pager --lib
copy_notice_preserves_history passed at offset six alone. At offsets
5–8 the old renderer overwrote a 3 with C at (12,12) in a 22×18
viewport. The original fit_toast_text also returned 12 display cells
for 已复制文件 at width 9. The history, line and block viewers now use the
shared grapheme-aware width helper and buffer string writer. Prefer the
lowest vacant right-aligned slot without changing viewport height.

- cargo test --locked -p aster-pager --lib -- --test-threads=1
  task_icon_mouse_tests toast_fit_tests viewer_tests views::agent::
  composer_layout_tests compact_task_link markdown_indent_tests
  scrollback::render:: scrollback::wrappers::entry_renderer
  scrollback::layout:: passed 243. The same binary passed 10,739 plus
  four with --ignored. The new mouse test uses three viewport sizes,
  four offsets, rendered cells and the actual return button.
- tlc2.TLC -workers 1 -config ToastPlacement.cfg ToastPlacement.tla
  visited 82,296 distinct states with no violation. This models the
  padded slot, widths 5–28, heights 1–7, already fitted text and all
  occupied row subsets. It does not prove Unicode handling or the Rust
  implementation.
- cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp
  paired ID db854aaa8d059ac1ad9da9ab2e14728dde617a1a.
  tui_mouse_scroll_recovery_e2e passed one, tui_913_hermetic passed 15,
  shipped_tui_e2e --test-threads=2 passed 63 with two ignored. The
  ignored goal setup deadline passed separately in 125.32 seconds.
- PTY replay in 22–26 columns at 18 and 36 rows. All ten painted ▼
  clicks removed ▼ and exposed ENDMARK. A separate wheel run saw ▼
  after 12 downward events in four of ten cases. Continuing downward
  in groups of four until the arrow disappeared recovered all ten.
  With no extra input and ▼ visible, shrinking 26×36 to 22×18 and
  widening through 26×18 left Start offscreen at all five widths.
  Kept these samples and replayed the short sizes from a fresh session.
- Reviewed contact sheets for 80 comparison and click captures plus
  26 resize and extended scrolling images. Chromium opened, decoded,
  compared by bytes and zoomed 322 images at 390 and 1440 CSS pixels.
  Of those, 216 were archived R67 comparisons linked to 12 ActiveModal
  variants. The R108 syn scan now finds 360 drawing signatures including
  draw_toast. Other R125 category counts were unchanged. Tested seven
  source searches and the 60-report index offline and on localhost.
- cargo clippy --locked -p aster-pager --all-targets --no-deps and
  cargo check --locked --workspace --all-targets completed with warnings.
  No clippy diagnostics on the edited files. cargo fmt --all -- --check
  and git diff --check passed.
- aster-tui-review-126-png.html SHA256
  9ed2d65c9038d928841caccd2fe74e27e719b748b96f6cc3484bf01b708862a8
- aster-tui-review-directory-126.html SHA256
  9f12068276ac72945321de1e0e93e2f4fce2c2643c622d3ee7705d696c594212

### Explicitly not claimed

If every candidate row is occupied, the notification still overlays
the last row. The /copy tip can clip and resize can leave the session
away from the tail. PTY scroll offsets and tip timing vary. No fresh
visual acceptance of the two viewer overlays or archived dialogs,
clipboard validation, complete component coverage, live DeepSeek
(ASTER_CONFIG_FILE unavailable), other OS, issue closure or release.

## R127 — manual bottom on height-only resize

On macOS arm64 Rust 1.97.1, cargo test --locked -p aster-pager --lib
resize_preserves_manual_bottom failed after adding 88×34 → 88×18.
Offset stayed at 70 instead of 86. Width changes previously triggered
the manual bottom logic only on cache rebuild. With unchanged width,
adjust the old bottom before applying pending new rows, preserve the
top when browsing and clamp on growth without engaging follow.

- cargo test --locked -p aster-pager --lib -- --test-threads=1
  layout_tests scroll_granularity_tests task_icon_mouse_tests
  toast_fit_tests viewer_tests views::agent:: composer_layout_tests
  compact_task_link markdown_indent_tests scrollback::render::
  scrollback::wrappers::entry_renderer scrollback::layout:: passed 274.
  The binary with scrollback::state::layout::tests:: --test-threads=1
  passed 67 including both changed tests. Its full run passed 10,740
  plus four separately with --ignored.
- tlc2.TLC -workers 1 -config HistoryHeight.cfg HistoryHeight.tla
  checked 136,366 distinct states without violation. This models stable
  content at a fixed width, non-following, 0–48 content rows, seven
  initial viewport heights, 0–40 new rows and every valid old offset.
- cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp
  produced pair fa7302a97973889227a0d24d677db5f15be3ac02.
  tui_mouse_scroll_recovery_e2e passed one. The isolated ignored goal
  setup deadline test passed once in 134.78 seconds.
- Replayed R126 and R127 binaries with the same PTY inputs at widths
  22, 23, 26, 40, 80. One notch up and one down showed ENDMARK without
  ▼ in all five before resizing. After shrinking from 36 to 18 rows
  the old pair lost ENDMARK and showed ▼ at 22 and 23. The new pair
  retained it without ▼ at all five. In the separate browsing sequence,
  the first visible history number stayed stable at all five on height
  reduction and one-column growth. Clicking ▼ restored ENDMARK in all.
- Reviewed the 90 history comparisons, 28 prompt captures and 12 Minimal
  captures. Prompt tests used an isolated home with remember_mode enabled,
  ! or # on an empty prompt, mixed text, Ctrl+U and Backspace, no submission.
  /resume opened a picker. /mcps surfaced the Code backend restriction.
  app/modals.rs draw_active_modal has no EditConfirm drawing branch.
  The two queue edit tests for blocking a dirty switch and clearing a
  stray EditConfirm passed. The 860-file syn inventory matched R126.
- Chromium decoded and compared 346 images to their sources, opened
  and dismissed their zoom views, checked source searches and horizontal
  overflow at 390 and 1440 CSS pixels. This includes 216 historical R67
  comparisons. Checked the 61-report catalog offline and over localhost.
- aster-tui-review-127-png.html SHA256
  39924f3c5072fc661a5a70bbaa1322542c1197a2ba755c3573c6743ed140a0f9
- aster-tui-review-directory-127.html SHA256
  d83a188ee04a17ddad89197f98e5e32142d4c6dca973f964415968383ee22e43
- tui_913_hermetic passed 15. shipped_tui_e2e --test-threads=2 passed
  63 with two ignored including the separately verified deadline case.
  cargo clippy --locked -p aster-pager --all-targets --no-deps and
  cargo check --locked --workspace --all-targets finished with warnings.
  No clippy diagnostics pointed to the two edited Rust files. cargo fmt
  --all -- --check and git diff --check passed.

### Explicitly not claimed

The PTY does not expose the internal follow flag. The unit tests verify
it. The model excludes concurrent updates and wrapping. In the Bash
composer the Add a follow-up placeholder conflicts with the Run shell
command footer. Narrow footers clip. The command rejection is not
a render of the MCP server list. No assertion of exhaustive component
coverage, live DeepSeek (ASTER_CONFIG_FILE unavailable), native Linux
or Windows results, issue closure, remote push or publication.

## R128 — rejected shell drafts and input hints

macOS arm64, Rust 1.97.1, default features. With the Code backend, Enter
on a shell draft kept the text but switched to a normal chat draft.
The paired PTY showed the prefix changing from ! to an arrow. Running
`cargo test --locked -p aster-pager --lib repeated_enter_on_refused_shell_draft`
failed before the fix (Normal instead of Bash). Resetting Bash after the
dispatch refusal checks preserves the draft on both Enter paths. Interject
cannot forward a nonempty Bash or Remember draft as chat.

- `cargo test --locked -p aster-pager --lib -- --test-threads=1 code_command_refusal prompt_input_mode interject_key prompt_ layout_tests scroll_granularity_tests task_icon_mouse_tests toast_fit_tests viewer_tests views::agent:: composer_layout_tests compact_task_link markdown_indent_tests scrollback::render:: scrollback::wrappers::entry_renderer scrollback::layout::`
  passed 1,031 tests. The same lib binary with --test-threads=1 passed
  10,743 and with --ignored --test-threads=1 passed four. During the
  first iteration the word-select tip divergence assertion failed and
  reproduced 12 times in isolation. It later passed unchanged in
  isolation, grouped and full runs. The intermittent cause is unknown.
- `cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp`
  produced matching BUILD_ID values
  `aster-cli-pair-v1:04ebfbe13507c6b8510ac1c8a0a3daffe8e84ce3:aarch64-apple-darwin`.
  The standalone rustc --edition=2024 --test build of
  tui_mouse_scroll_recovery_e2e passed one native PTY test and the
  existing tui_913_hermetic --test-threads=2 binary passed 15 with this pair.
- Two local PTY capture drivers using a fixed provider passed. At
  80x36, 40x18, 26x18 and 22x18 tested ! and # with empty and bilingual
  drafts, Ctrl+U then Backspace, and ! followed by : and two Enter
  presses 6.5 s apart. The older command capture stopped after one
  refusal and waited 2.2 s. The second iteration replaced clipped empty
  hints and an empty shortcut row at 22 columns. Compared the composer
  regions on eight sheets, checked all 52 final PTY states and matched
  100 embedded PNGs against their source bytes. The temporary refusal
  toast still truncates at 22, 26 and 40 columns. The persistent status
  remains complete. Clipboard tip visibility differed at 80 columns.
- Chromium reopened the offline report at 390 and 1480 CSS pixels,
  decoded all PNGs and exercised zoom and Escape. Both the offline and
  loopback directories listed 62 reports and opened the filtered result.
  Downloads/aster-tui-review-128-png.html SHA-256
  `859c6425094985750791530abfcbb76e067aaeeb586fb3b8b7e1f61dfb7c0f7c`.
  Downloads/aster-tui-review-directory-128.html SHA-256
  `c479cd139ee4942433561be5b5009c747ba9f957f80da367959c9c59af1f6eba`.
- `tlc2.TLC -workers 1 -config ShellDraft.cfg ShellDraft.tla` (1.7.4)
  explored 54 generated and 16 distinct states with no error.
  `cargo clippy --locked -p aster-pager --all-targets --no-deps`
  completed with warnings, none pointing at the edited paths.
- The existing shipped_tui_e2e --test-threads=2 executable with the
  paired binaries passed 63 tests and skipped two. Running --ignored
  --exact goal_setup::goal_setup_deadline_returns_control_and_preserves_the_goal
  separately passed one. `cargo check --locked --workspace --all-targets`
  passed with warnings. `cargo fmt --all -- --check` and
  `git diff --check` passed.

### Explicitly not claimed

The bounded model checks draft provenance on abstract actions. It does
not prove the Rust code, clipboard timing, click dispatch or the full
TUI. The screenshots are PTY cell reconstructions in Code mode with
a local provider. No claim of all component combinations, live DeepSeek
(ASTER_CONFIG_FILE unavailable), native Linux or Windows, push, release
or closure of the open issues.

## R129 — memory note preview, mouse input and refusal toast

macOS arm64, Rust 1.97.1, default features. With isolated HOME and
ASTER_HOME, compact mode and the remember_mode feature enabled, mouse
presses on clear line and save reached their handlers at 80x36, 40x18,
26x18 and 22x18. A one-line preview still displayed both disabled arrows
and extra blank rows. The 22-column title was clipped. At 26 columns
switching from enhanced to raw moved the target from column 12 to 22
on row 10. The modal now measures its wrapped actions and only offers
scrolling for overflow. Both Tab labels occupy the same number of cells.
A Code refusal shows Shell disabled at the narrow widths.

- The first link ran out of disk space. Removed temporary debug pair
  archives from R123–126, retaining screenshots and reports. Rebuilt
  with `cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp`.
  Both programs reported
  `aster-cli-pair-v1:ea3e87faeeac41e3ddaa7d1fd9662bf45cbfd31e:aarch64-apple-darwin`.
- `cargo test --locked -p aster-pager --lib -- --test-threads=1 modals::tests short_note memory_note modal_window code_command_refusal prompt_input_mode interject_key prompt_ layout_tests scroll_granularity_tests task_icon_mouse_tests toast_fit_tests viewer_tests views::agent:: composer_layout_tests compact_task_link markdown_indent_tests scrollback::render:: scrollback::wrappers::entry_renderer scrollback::layout::`
  passed 1,102 tests. The same lib binary with --test-threads=1 passed
  10,744, with --ignored --test-threads=1 another four. A first resize
  fixture inherited a prior note's end position. Reset the new fixture
  to the top, then clicked the arrow and checked both directions before
  and after 22x6 → 22x20 → 22x6. The 26-column test checks that switching
  keeps both popup bounds and click coordinates unchanged.
- The standalone rustc --edition=2024 --test build of
  tui_mouse_scroll_recovery_e2e passed one test. The existing
  tui_913_hermetic --test-threads=2 binary passed 15 with this pair.
  Two additional PTY drivers used local fixed responses. One clicked
  clear, save, enhanced, original, cancel, down, up and close. It also
  wheeled through a 30-paragraph bold and Chinese note to the last
  paragraph and back. The confirmation driver initially matched saved
  in history, then targeted Enter:save and Enter save separately. It
  read all four synthetic notes back from temporary .aster/memory/MEMORY.md.
  The final drivers passed, with 40 clicks and 64 captured states.
- The offline HTML contains those 64 images and 20 historical images.
  Inspected the contact sheets and compared terminal cells on recapture.
  Rechecked changed controls visually, matched all 84 PNGs byte for byte
  and confirmed no horizontal overflow, zoom, Escape and inventory counts
  in Chromium at 390 and 1480 CSS pixels. Both file and loopback directories
  listed 63 reports and opened the filtered result. Downloads files
  aster-tui-review-129-png.html and aster-tui-review-directory-129.html
  have SHA-256 values
  `142497280ffa730fe2f9cd1945ddac4daae7fb60c41dec077688341aff9c17f3`
  and `99bb37f8b62f72ac910a91d131a3c85502b6550a95c66c4c1fda692de19dbd1c`.
- `tlc2.TLC -workers 1 -config NotePreview.cfg NotePreview.tla` (1.7.4)
  explored 573 generated and 49 distinct states with no error.
  `cargo clippy --locked -p aster-pager --all-targets --no-deps` initially
  rejected two slices. Using an array pattern fixed both. Final check
  passed with warnings, including pre-existing identical result branches
  in app/modals.rs at the provider tab action. That handler was unchanged.
- The existing shipped_tui_e2e --test-threads=2 binary with this pair
  passed 63 and skipped two. Running --ignored --exact
  goal_setup::goal_setup_deadline_returns_control_and_preserves_the_goal
  separately passed one. `cargo check --locked --workspace --all-targets`
  passed with warnings. `cargo fmt --all -- --check` and
  `git diff --check` passed.

### Explicitly not claimed

The model covers abstract scroll bounds and switching, not Rust layout
or terminal behavior. The two versions in the mock PTY had identical
text. Distinct content was tested in the Rust fixture. The six-crate
source inventory groups syntax entries, not all possible compositions.
The 84 images are PTY cell reconstructions, not a coverage denominator.
No live DeepSeek result (ASTER_CONFIG_FILE unavailable), native Linux
or Windows run, global coverage, publication, push or issue closure.

## R130 — Code extension management and keyboard help

macOS arm64, Rust 1.97.1, default features. The Code backend hides
local extension management slash commands, but in the non-VS-Code
keymap Ctrl+L still opened the plugin manager. On the R129 binary pair
the real ACP process returned Method not found for the hooks, plugins,
marketplace, skills, workflows and mcp list requests. Keyboard help
still offered the shortcut. Dispatch now rejects the local management
action before modal creation, deferred fetch or RPC on Code connections.
The Shell handler remains available. Remote catalog resolution is
unchanged. Keyboard help filters the action for Code.

- `cargo test --locked -p aster-pager --lib -- --test-threads=1 extensions_modal extensions_tab shortcuts_help slash_gate command_palette modals::tests short_note memory_note modal_window code_command_refusal prompt_input_mode interject_key prompt_ layout_tests scroll_granularity_tests task_icon_mouse_tests toast_fit_tests viewer_tests views::agent:: composer_layout_tests compact_task_link markdown_indent_tests scrollback::render:: scrollback::wrappers::entry_renderer scrollback::layout::`
  passed 1,378 tests. Code dispatch covered all six tabs, with and
  without a session. Shell coverage includes the existing immediate
  and deferred fetch tests and the new backend-specific help assertion.
- The initial full lib run passed 10,745 with one failure and four
  ignored. In supervised_sidecar_restarts_hung_child_on_heartbeat_timeout
  the generation-two prompt returned recv_failed (transport_tests.rs:573).
  Five isolated reruns on the same binary passed with unchanged limits.
  No identified cause or change to the supervisor.
- Initial link failed with errno 28. Removed only temporary compressed
  debug pairs R113–116 and R118–119 from this task. R117 shared R116.
  Preserved reports, captures, logs and source. Retried
  `cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp`.
  Both programs reported
  `aster-cli-pair-v1:eb8a90ac449f76da235bc71233f70e36b26419bf:aarch64-apple-darwin`.
- Four local-provider PTY drivers passed. On the older pair, clicked
  each of six tabs at 100x36 and resized to 60x20, 36x18 and 22x15.
  Only the first three sizes show the actual errors. The last shows
  a resize request. Compared Ctrl+X help filtered on extensions before
  and after. Verified the new Ctrl+L notice and continued editing of
  a bilingual draft at each size. Entered the six slash commands at
  100x36 and verified refusal without a raw backend error. Standalone
  rustc --edition=2024 --test build of tui_mouse_scroll_recovery_e2e
  passed one. Existing tui_913_hermetic --test-threads=2 passed 15.
- Six-crate syntax inventory scanned 860 files. Inspected 57 PTY images
  on ten contact sheets and compared each embedded image to its source
  bytes. Chromium at 390 and 1480 CSS pixels checked offline decoding,
  width, zoom and Escape. Opened the filtered result from file and HTTP
  versions of the 64-report directory. Downloads files and SHA-256
  `aster-tui-review-130-png.html`
  `698b3b0f6d80d9a75a6fed95a48eed1c4e63aa150ede102c3cec0b95972cacbc`
  and `aster-tui-review-directory-130.html`
  `7eec1c33e2bafb4d893434dfae40edc5bf6ce8b263a0e26cfc561185e241b11d`.
- `tlc2.TLC -workers 1 -config ExtensionGate.cfg ExtensionGate.tla`
  (1.7.4) checked 98 generated and 16 distinct states without error
  after specifying the session binding assignment explicitly.
  `cargo clippy --locked -p aster-pager --all-targets --no-deps`
  completed with warnings. No diagnostics on the four changed paths.
- The complete rerun of the same lib binary with --test-threads=1
  passed 10,746. All four ignored tests passed separately. The existing
  shipped_tui_e2e --test-threads=2 executable passed 63 with two ignored.
  The separate --ignored --exact
  goal_setup::goal_setup_deadline_returns_control_and_preserves_the_goal
  passed one. `cargo check --locked --workspace --all-targets` finished
  with warnings. `cargo fmt --all -- --check` and `git diff --check` passed.

### Explicitly not claimed

The model covers abstract session binding and open actions, not the
transport or Rust implementation. No resolution of the intermittent
heartbeat failure is claimed. The Code backend's management interface
is unavailable. No successful Shell extension loading, installation,
authorization, settings mutation, VS Code terminal routing, native Linux
or Windows, or live DeepSeek run is asserted. The 22-column keyboard
help title is still clipped. The captured screens do not prove complete
UI coverage. No push, release or issue closure in this round.

## R131 — narrow shortcut help titles

- On macOS arm64, Rust 1.97.1, the old standalone help clipped its title
  at widths 20, 22 and 29. Browse and detail now share the modal border
  budget. The regular and compact tests at 20, 21, 22, 29, 30 and 44
  columns also dispatched left-button presses on the close mark.
- cargo test --locked -p aster-pager --lib -- --test-threads=1 with
  shortcuts_help, modal_window and the R130 regression filters passed
  1,379. The same test binary with --test-threads=1 passed 10,747,
  including heartbeat recovery. The separate --ignored run passed four.
- Temurin java -cp tla2tools-1.7.4.jar tlc2.TLC -workers 1 -config
  HelpTitle.cfg HelpTitle.tla explored 324 distinct states, 105,057
  generated, queue empty. The model uses a conservative lower bound on
  modal width at 20–100 columns and four help states.
- cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp
  produced matching --build-id values. The standalone rustc --edition=2024
  --test build of tui_mouse_scroll_recovery_e2e passed one. The existing
  tui_913_hermetic executable with --test-threads=2 passed 15.
- Compared 42 before/after pairs from the fixed-response PTY driver
  (Ctrl+X, Enter, Esc, /send, zzz, Esc, Esc) at 20x12, 22x15, 29x18,
  30x18, 44x20 and 100x36. Verified stable close coordinates and search
  anchor. Sent 18 SGR clicks on the browse and detail close marks and
  empty-result Esc controls, checked dismissal and search reset.
  Inspected six contact sheets, verified all 102 PNGs against the PTY
  cell reconstructions and decoded offline at 390 and 1480 CSS pixels
  in Chromium with zoom and Escape. Opened the report through filtered
  file and HTTP directories (65 reports). Downloads SHA-256 values
  for aster-tui-review-131-png.html and aster-tui-review-directory-131.html
  respectively are 470eed4cadd32046a1958e62e46eb8f26e8560d45033aa5b3498ae34335b91ce
  and ee7b438a27faaed073745d0124a4dfa7e7d644c741958ccdb5f68e2d615b65ca.
- Existing shipped_tui_e2e --test-threads=2 passed 63 with two ignored.
  Separately --ignored --exact
  goal_setup::goal_setup_deadline_returns_control_and_preserves_the_goal
  passed in 126.79 seconds. cargo clippy --locked -p aster-pager
  --all-targets --no-deps and cargo check --locked --workspace --all-targets
  passed with warnings. cargo fmt --all -- --check and git diff --check
  passed.

### Explicitly not claimed

The model only checks the abstract title budget. At 20 columns Enter
can still appear as Ent… in the list and nested Markdown can wrap to
single letters. No embedded host, live DeepSeek (missing ASTER_CONFIG_FILE),
native Linux or Windows run, complete coverage, publication, push or
issue closure is claimed.

## R132 — picker column allocation and compact scrollback

- macOS arm64, Rust 1.97.1. The R131 pair at 20x28 showed Send with
  Ent… and three usable columns after a numbered double quote and task
  marker. At 21x28 Start still lost its last character to a second row.
  The shared picker now lends unused label cells to the right column.
  Scrollback can reclaim the inner left pad when it can provide a
  17-column compact body. The accent and outer viewport stay intact.
- The first change also shifted a 16-column remote file header. The
  existing VS Code path test failed and the change was narrowed to
  panes able to accommodate the compact body. The initial test used
  flattened strings containing wide-cell placeholders. The second
  expected two pairs of characters even at a width that fits three.
  Now the test checks each actual lead cell and the continuation anchor.
  All three regressions passed in the final 1,630-test filter run using
  cargo test --locked -p aster-pager --lib -- --test-threads=1 with
  picker plus the R131 filters.
- Temurin java -cp tla2tools-1.7.4.jar tlc2.TLC -workers 1 -config
  CompactColumns.cfg CompactColumns.tla explored 85,426 distinct states
  (170,852 generated) with no error, queue empty. It checks the
  allocation after reserving decoration, and the revised scrollback
  inset rules over widths 0–120. EntryInsets documents the older policy.
- cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp
  produced identical --build-id values. Used the pair for a standalone
  rustc --edition=2024 --test run of tui_mouse_scroll_recovery_e2e (one
  passed) and the existing tui_913_hermetic --test-threads=2 (15 passed).
- The PTY fixture ended with checked Start and unchecked Next, then
  checked 开始 and unchecked 中文检查, each under 10. > >. At widths
  20, 21, 22, 23, 24, 30, 44 and 100 and height 28, captured the response,
  Ctrl+X, clicking Send and clicking the close mark. Verified 16 clicks
  per pair. Excluded duplicate detail captures. Inspected 64 comparison
  images, 29 command and search captures and 9 settings captures. The
  confirmation sequence used d and Esc and restored the prior setting.
  The Code /memory response was a count only.
- R108 syn scan over 860 files in six crates matched R131. The offline
  report lists 24 page/mode variants and 559 other syntax entries,
  including repeated references. Checked the 102 embedded image hashes,
  reviewed contact sheets, tested Chromium at 390 and 1480 CSS pixels,
  zoom, Escape, fragment links, symbol filtering and file/HTTP navigation
  via the 66-report directory. Final Downloads file and HTTP bytes matched.
  SHA-256 for aster-tui-review-132-png.html is
  fece72d8625a9037490946f077b7ef2b954d24aa8c65c1955a4c424ac8ee3ace.
  For aster-tui-review-directory-132.html it is
  ea3d1ceac7c620ca828beaebedaa174131c2a43b4cd82a3a30a80efc0b41c5d3.
- The full aster-pager lib executable --test-threads=1 passed 10,749,
  then --ignored passed four. Existing shipped_tui_e2e --test-threads=2
  passed 63 with two ignored. Separately --ignored --exact
  goal_setup::goal_setup_deadline_returns_control_and_preserves_the_goal
  passed in 123.69 seconds. cargo clippy --locked -p aster-pager
  --all-targets --no-deps and cargo check --locked --workspace --all-targets
  passed with warnings. The two collapsible-if warnings in picker.rs
  concern unchanged tab cycling. cargo fmt --all -- --check and
  git diff --check passed.

### Explicitly not claimed

The abstract widths do not prove rendering, selection or interaction.
The 20-column theme picker duplicates labels and makes aster-night and
aster-day indistinguishable. The guide and resume titles and the usage
footer remain truncated. Code /memory did not enter MemoryBrowser. No
live DeepSeek (ASTER_CONFIG_FILE unavailable), native Linux or Windows
run, complete coverage, release, push or issue closure is claimed.

## R133 — modal labels, argument pickers and scrollbar gap

- macOS arm64, Rust 1.97.1. R132 terminal captures at 20x14 showed
  truncated guide, theme and session titles, duplicated theme names,
  and a clipped session ID footer. Use the actual modal title budget
  and footer content width. The shortened copy button retains the same
  action. The reset confirmation keeps the setting name in the prompt.
- The intermediate 1,852 filtered tests passed, as did 10,751 full
  lib tests and four ignored tests. PTY inspection then found that
  the active theme still lost its suffix, both models read mock/… and
  the 20x18 compact scrollback still wrapped a quoted task one Han
  character per line. The final variant places narrow theme status
  under the name and prioritizes model names over descriptions. A
  compact scrollbar separator cannot displace the 17-column body at
  18 available cells.
- cargo test --locked -p aster-pager --lib -- --test-threads=1 with
  R132 filters plus commands::theme usage_modal settings_modal passed
  1,854. Covered title breakpoints, theme and model options, compact
  separator and copy action dispatch after resizing in both modes.
- Temurin java -cp tla2tools-1.7.4.jar tlc2.TLC -workers 1 -config
  ModalLabels.cfg ModalLabels.tla checked 3,232 distinct states
  (6,464 generated). The same command for CompactColumns.cfg and
  CompactColumns.tla with the additional CompactGap invariant checked
  85,426 distinct states (170,852 generated). No errors, queues empty.
- The final aster-pager lib test executable --test-threads=1 passed
  10,753, then --ignored passed four. cargo build --locked -p aster
  -p aster-acp --bin aster --bin aster-acp produced matching --build-id
  values. Against the final pair, the standalone rustc --edition=2024
  --test build of tui_mouse_scroll_recovery_e2e passed one, existing
  tui_913_hermetic --test-threads=2 passed 15 and shipped_tui_e2e
  --test-threads=2 passed 63 with two ignored. The separate --ignored
  --exact goal_setup::goal_setup_deadline_returns_control_and_preserves_the_goal
  passed in 132.53 seconds. cargo clippy --locked -p aster-pager
  --all-targets --no-deps and cargo check --locked --workspace --all-targets
  passed with warnings. Existing warnings in app/modals.rs at 770 and
  772 are outside the edited renderer. cargo fmt --all -- --check and
  git diff --check passed.
- Replayed the R132 fixed-response terminal routes at 88x30, 32x18
  and 20x14. Checked 20–26 columns at height 18 for help, theme and
  model choices. Verified 21 SGR tab presses via the painted selected
  label at widths 20, 21, 22, 23, 26, 32 and 88. Clicked Getting
  Started and aster-day, checked the guide and theme switch, then
  compared nested tasks at 20x18 and 20x28. Replayed /minimal with
  /resume and /mcps separately. The six-crate syn inventory over 860
  files matched R132 after the final changes.
- Inspected 130 PTY image reconstructions across 19 contact sheets,
  compared embedded bytes and hashes, decoded all images offline at
  390 and 1480 CSS pixels in Chromium and tested symbol search,
  fragment targets, zoom, Escape and both file and HTTP directory
  navigation. Downloads SHA-256 for aster-tui-review-133-png.html
  df4d8020595dbc0d1d06bb7504102f976cdc3c5e7efeb54924751abe7114d7fc
  and aster-tui-review-directory-133.html
  37f5927ab6d3f1159d8c35f8b08cd2b0fd92656b1607aa707b88e6e6ab3de00a.

### Explicitly not claimed

The models verify bounded geometry only. The Code backend excludes
the local MCP and memory management panels. Usage limit data was
unavailable and copy was checked at action dispatch only. Long guide
descriptions, the model status suffix and the theme toast can still
truncate. No live DeepSeek (missing ASTER_CONFIG_FILE), native Linux
or Windows, exhaustive coverage, publication, push or issue closure
is asserted.

## R134 — compact commands, guide choices, model state and toast spacing

- Compared R133 at 20x14 and 20x18. Two commands read New …, one guide
  consumed the visible list and the current model and chosen theme were
  cut off. The compact palette now prioritizes distinguishable names.
  Guide descriptions yield to choices in narrow lists. The model picker
  uses an extra row for the current status. A short label and value can
  share two clear rows above history if neither fits together.
- macOS arm64, Rust 1.97.1, default features. Ran cargo test --locked
  -p aster-pager --lib with focused filters (1,870), then the same binary
  with --test-threads=1 (10,756) and --ignored (4), all passed. Built
  cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp,
  compared --build-id and ran tui_mouse_scroll_recovery_e2e (1),
  tui_913_hermetic (15), shipped_tui_e2e (63) plus its ignored
  goal_setup_deadline_returns_control_and_preserves_the_goal (1).
  All 80 passed. Ran cargo check --locked --workspace --all-targets,
  cargo fmt --all -- --check and git diff --check successfully.
- TLC 1.7.4 -workers 1 -config ToastSlots.cfg ToastSlots.tla passed.
  One invariant quantifies over widths 5–40, label widths 0–20,
  nonempty value widths 1–20 and every row occupancy for heights 1–4.
  It checks margins and the last available adjacent pair independently.
- The initial PTY probe delayed startup. Delaying POST alone allowed
  the turn to start. Queue actions require hover or focus. Refocused
  with Ctrl+; after Esc. Verified edit, dirty focus refusal, continued
  typing, discard, save, cancel, immediate send and stop via visible
  effects in two 88x24 sessions. EditConfirm was not activated.
- Rechecked 861 Rust files in six crates with syn. The 24 page/mode
  variants and 559 overlapping references were unchanged. Inspected
  127 cell reconstructions in 19 sheets, including seven usage widths,
  and enlarged narrow cases. Compared SHA-256 and embedded bytes. Tested
  Chromium decoding at 390 and 1480 CSS pixels, anchors, search, zoom,
  Escape, and navigation via file and HTTP. Downloads SHA-256
  aster-tui-review-134-png.html
  6830a77c4ba4602c180392ff8b7ea9c10d29f50d7a331e7041c89bf362080423
  and aster-tui-review-directory-134.html
  9e2df10ce76b41d25aff81d0cb9fb8297222659f7207cbd77ef9e0b5fc877c51.
- cargo clippy --locked -p aster-pager --all-targets --no-deps
  completed with warnings. Rewrote the added label width comparison
  using strict inequality as suggested. Existing modals.rs warnings
  around lines 770 and 772 are outside these edits.
  Rechecked after cleanup. All 1,870 focused cases passed again. Clippy,
  workspace check, formatting and git diff checks passed again.

### Explicitly not claimed

The PTY captures, full suite and bounded proof preceded the equivalent
comparison cleanup. No proof of all app states, fallback toast placement,
live DeepSeek (ASTER_CONFIG_FILE unset), native Windows or Linux runs,
release or issue closure. Resume at 20 columns still truncates both
summary and age. Long guide titles may elide. The Code backend does
not exercise the local MCP and memory management panels.

## R135 — resume picker geometry, search and footer actions

- macOS arm64, Rust 1.97.1, default features. At 20x14 the prior
  PTY displayed Rend… beside jus… and a six-character filter as
  nder. The first allocation failed three focused tests, including
  a filter hit width under five and a visible suffix lost at 17
  columns. Rebalanced the two columns, preserved the filter key and
  used one-cell side margins on narrow resume dialogs. The list now
  prioritizes the session title over relative age. The grouped,
  content-hit, welcome and standalone picker callers share this rule.
- The initial Tab probe did not expand the row. Repeated the capture
  with e. A follow-up 20x14 assertion showed no ID despite the expanded
  marker. Reserved room for details. In three independent real sessions
  a second press of the expanded row's e action still left the details
  open. Used the existing left-arrow action for the expanded selection.
- Temurin 21, TLC 1.7.4 -workers 1 -config ResumeSearch.cfg
  ResumeSearch.tla checked 133 distinct widths, 8 through 140, five
  filter label widths and query widths 0 through 40. All satisfied
  Layout. Replacing the reserve expression with the first attempted
  allocation violated Layout at 13. This model checks cell capacity,
  not grapheme segmentation, viewport scrolling or the Rust event loop.
- Used syn to recheck six crate source trees (861 Rust files).
  The four page/mode enums contain 24 variants. Recorded 25 footer
  constants. Counting only direct Shortcut expressions missed both
  delete-confirmation controls. Visiting comma-separated vec! arguments
  raised the raw count from 93 to 184 including tests and duplicates.
- Final candidate cargo test --locked -p aster-pager --lib with
  focused filters passed 1,873 cases. The resulting test binary
  --test-threads=1 passed 10,759 and --ignored passed 4. Ran
  cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp.
  Both --build-id values matched. The real pair passed
  tui_mouse_scroll_recovery_e2e (1), tui_913_hermetic (15),
  shipped_tui_e2e (63), plus the separately selected --ignored --exact
  goal_setup::goal_setup_deadline_returns_control_and_preserves_the_goal (1).
  cargo clippy --locked -p aster-pager --all-targets --no-deps and
  cargo check --locked --workspace --all-targets completed with
  existing warnings. The warnings in modals.rs at 770/772 and
  picker.rs at 2830/3113 fall outside the changed hunks.
  cargo fmt --all -- --check and git diff --check passed.
- Inspected 36 before/after PTY pairs across 9 sizes and four states,
  plus six SGR source changes with wide confirmation. In separate
  temp homes, clicked expand, collapse, search, list, clear, delete,
  cancel, filter and close. Also clicked up, down, Esc, Enter, delete
  and confirm. Checked resulting rows at 20x14, 32x18 and 88x30,
  for 51 clicks total. Only synthetic sessions were deleted.
  Reopened the offline report, compared embedded bytes with originals
  and inspected 28 contact sheets plus narrow details. Tested all
  168 PNGs including 18 archive references at 390 and 1480 CSS px,
  zoom and Escape, navigation, symbol filtering and the 69-report
  directory via file and localhost. Downloads SHA-256
  aster-tui-review-135-png.html
  afce61d0982eb6caf21137572a5553b58c72e940e66bb83a4e018be142974e0f
  and aster-tui-review-directory-135.html
  6954952ec61d4d211db2a464b6d0fdfe58763835cff97e3f887caea8374e29d9.

### Explicitly not claimed

The extra search-origin check failed in two layouts. Typing Render
moved the upper border up by 10 rows at 88x30 and 3 at 32x18. Empty
results may leave excess space. Long labels and queries still elide
or scroll. Selecting the only current session does not prove switching
sessions. The other pages are historical or restricted. No exhaustive
combination coverage, live DeepSeek (ASTER_CONFIG_FILE unset), native
Linux or Windows validation, release, push or issue closure is asserted.

## R136 — stable session search and history restoration

R135 search moved the input vertically by up to ten rows. The agent
resume modal now anchors its top independently of results and sizes
the body from wrapped rows and the selected preview. The first focused
run failed at 20x14 with the regular header (y changed from 3 to 2).
Using consistent short-window padding fixed that regression.

On macOS arm64, Rust 1.97.1, default features, ran the following checks.

- `cargo test --locked -p aster-pager --lib -- --test-threads=1 modals::tests`
  with the additional picker, layout, input and history filters in the
  focused run passed 1,874 cases including
  resume_search_keeps_its_origin_and_reclaims_empty_rows. The same test
  binary ran serially without filters (10,760 passed) and with
  `--ignored` (4 passed). Focused cases overlap the full run.
- `cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp`
  produced matching build IDs d1acef3283b257464f9b6998597a673868573b8d.
  With ASTER_TUI_BIN and ASTER_ACP_BIN pinned to this pair, native PTY
  passed 1, tui_913_hermetic and shipped_tui_e2e with `--test-threads=2`
  passed 15 and 63 respectively. Of two ignored shipped cases,
  `--ignored --exact goal_setup::goal_setup_deadline_returns_control_and_preserves_the_goal`
  passed separately.
- `cargo clippy --locked -p aster-pager --all-targets --no-deps`,
  `cargo check --locked --workspace --all-targets`,
  `cargo fmt --all -- --check` and `git diff --check` passed. Existing
  warnings include app/modals.rs lines 770 and 772 outside the edit.
- `tlc2.TLC -workers 1 -config ResumeAnchor.cfg ResumeAnchor.tla`
  (1.7.4) checked 73 heights, each with 10 chrome sizes and 101 row
  counts. The first specification missed chrome taller than the window.
  The revised invariant checks exact clipped height and monotonicity
  across 73,730 tuples. The proof applies to the layout model only.
- Compared single and three-session searches across nine sizes. All
  upper-edge shifts fell to zero. At 88x30 the empty modal shrank from
  30 to 8 rows. Verified 54 clicks including three switches to a
  different session. At 20x14, 32x18 and 88x30 the wheel reached all
  16 Markdown markers in 41, 30 and 17 steps. Visible text matched
  after exiting the list and again on return to the bottom.
- Reviewed 63 contact sheets from 373 reconstructed PTY images including
  18 archived references. Checked embedded bytes, 390 and 1480 px
  viewports, dimension filters, zoom, Escape and navigation. Reopened
  the 70-report directory locally and over HTTP. Downloads SHA-256
  aster-tui-review-136-png.html
  1df556aa8d8fc39ee5799932f24eaaafe348a04cb6f941f106a760f54fc96444
  and aster-tui-review-directory-136.html
  e682e256f2c80af44111ed9077bedfcbe523e59906d8d4cb2151114b9437c84a.

### Explicitly not claimed

Only the resume modal has current evidence in this 24-variant inventory.
Fourteen have older evidence and nine require restricted or legacy paths.
Narrow metadata wraps and long queries scroll. Dashboard, embedded and
minimal variants lack new live geometry evidence. No exhaustive state
coverage, live DeepSeek (ASTER_CONFIG_FILE unset), Windows or Linux
validation, push, release or issue closure is claimed.

## R137 — repeat earlier modal and input interactions on the R136 pair

Replayed the R128 input, R129 memory confirmation, R132 shortcut,
R133 minimal and reset, and R134 command probes on the matched R136
macOS arm64 debug binaries with isolated synthetic homes. Ran
`bash replay` in the temporary review directory (13 PTY invocations,
all passed), then `python3 compare.py` and `node test.js`. Matched
124 historical and 124 new captures by scenario and dimensions,
compared terminal rows and reviewed 21 paired contact sheets. The
two memory-save clicks reached preview and confirmation at each of
four widths. At eight widths the Send command opened shortcut details
and the close control returned to the transcript.

Verified 248 embedded images at 390 and 1480 CSS px, filtering, zoom,
Escape, HTTP and offline directory navigation. Downloads SHA-256 for
aster-tui-review-137-png.html is
bae30cd7d4d4d54528a9adee0e658c0b9b11a209cd60765ef399a42be0d3b0ae
and for aster-tui-review-directory-137.html is
811fec1bbf77b234de5d4f851bc6453df53cf1dead6c2aaf42fd81028b71be84.

### Explicitly not claimed

The current pair showed 15 of 24 enumerated surfaces or modes.
Memory counts and the minimal MCP command did not open their expected
lists. Six extension tabs and the legacy edit confirmation remain
unverified. No exhaustive button, layout or platform coverage. The
filtered guide command at 88x30 left rows 6 through 28 blank and the
theme picker had similar excess space. Both need follow-up.

## R138 — command and argument picker whitespace

At 88x30 the single-result command popup consumed 30 rows. The new
filtered_commands_keep_search_fixed_and_fit_short_results failed
on that geometry before the fix. After a local disk-space failure,
used APFS clones for 181 byte-identical generated report copies and
restored CARGO_INCREMENTAL=0 for the established local build profile.
Search results now determine the lower boundary. Headers and wrapped
summaries use the same entry heights as the list and resume preview.
Embedded and model-provider sizing keep their existing behavior.

- macOS arm64, Rust 1.97.1, default features.
  `cargo test --locked -p aster-pager --lib -- --test-threads=1`
  with the R136 filters passed 1,875. The same binary passed 10,761
  unfiltered serial tests and all four via `--ignored --test-threads=1`.
- `tlc2.TLC -workers 1 -config SearchPicker.cfg SearchPicker.tla`
  with TLC 1.7.4 checked 75 heights times 10 chrome sizes, 5 margins
  and 91 result lengths, 341,250 combinations. The abstract model
  checks the upper anchor, bounds and visible capacity.
- `cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp`
  produced matching b3e3d0a3e94cc2df9f4e8c94a0c523eb2b414a9f IDs.
  Ran the R137 scenarios again using the new pair. In the additional
  PTY path, `bash backcheck` and `python3 verify.py` checked 32 clicks
  across 20x14, 32x18, 88x30 and 140x34. Clicking the theme close
  button restores the filtered command palette as specified in the
  mouse dispatcher. A second click closes the palette. Search origin
  stayed fixed and 88x30 popup heights fell to 8 for a single guide
  and 12 for the theme list.
- `python3 compare.py`, `python3 plates.py` and `node test.js`
  checked the captures and report. Reviewed all 21 comparison sheets
  and four click sheets. Verified 296 images at 390 and 1480 CSS px,
  filtering, zoom, Escape and the 72-report directory offline and by
  HTTP. Downloads SHA-256 for aster-tui-review-138-png.html is
  a50368f5699cdf57565f1750f25ce72495b0ef6c2a33d65f06ec5c6d4bb47470
  and for aster-tui-review-directory-138.html is
  5bb5d517a88e89386ee2c8bed15da9cf1ff793f5c44410cf22c4a320b0695a6c.
- With ASTER_TUI_BIN and ASTER_ACP_BIN pointing to the matched pair,
  the R136 native PTY command passed 1, tui_913_hermetic passed 15,
  shipped_tui_e2e passed 63 with two ignored, and the ignored setup
  deadline passed separately. Total 80 passed. The live model case
  requires ASTER_CONFIG_FILE and was not run.
- `cargo clippy --locked -p aster-pager --all-targets --no-deps`,
  `cargo check --locked --workspace --all-targets`,
  `cargo fmt --all -- --check` and `git diff --check` passed. Clippy
  diagnostics in modals.rs at 770 and 772 and picker.rs at 2856 and
  3139 are outside the modified logic.

### Explicitly not claimed

Only 15 of the 24 enumerated surfaces have current live captures.
The no-match footer still advertises navigation and selection.
In a follow-up PTY probe, clicking up, down and Enter on empty
results left the displayed text unchanged in four sizes. Clicking
Escape cleared the query. No full interaction coverage, native
Linux or Windows checks, release or issue closure is claimed.

## R139 — command footer availability

The R138 PTY trace showed active-looking controls with no effect on
empty results. The added hit-area assertions in
filtered_commands_keep_search_fixed_and_fit_short_results failed for
the single guide result because the group heading was not a choice
and the up control was still clickable. The command and argument
footers now use the selectable count. Escape remains available.
The separate resume path still allows navigation to its search field.

- On macOS arm64 with Rust 1.97.1, CARGO_INCREMENTAL=0 and default
  features, ran `cargo test --locked -p aster-pager --lib -- --test-threads=1`
  with the R136 filters (1,875 passed), then that test binary
  unfiltered (10,761 passed) and with `--ignored --test-threads=1`
  (4 passed). The focused set overlaps the unfiltered run.
- `cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp`
  built a pair with matching IDs 053e11a585a565cfdb4224a096e73afb13b26387.
  Repeated R138 with this pair. In the four-size command probes
  `bash backcheck` and `bash emptycheck`, 32 ordinary clicks and
  16 empty-list clicks were replayed. `python3 verify.py` and
  `python3 negative.py` checked the transitions and cell attributes.
  Up, down and Enter were muted with zero results, only the arrows
  were muted at one result and none of these changed at multiple
  results. Clicks on disabled controls preserved the visible text.
- Reopened the offline file, matched 336 embedded image digest prefixes
  and 11 fragment links. Reviewed 29 sheets, tested image decoding,
  document width, search, zoom and Escape at 390 and 1480 CSS px.
  Checked the 73-report directory by file and localhost. Downloads
  SHA-256 for aster-tui-review-139-png.html is
  cf4c92c4a872edd493e655bf7e6789b46cd188898caacd8875eb5455fc78c8a9
  and for aster-tui-review-directory-139.html is
  b6dc62f06224e2bebb5cbe2a96e648a83f09f57471f026e59a7684bc3c8de9d0.
- Native PTY passed 1, tui_913_hermetic passed 15, shipped_tui_e2e
  passed 63 with two ignored. The ignored deadline case passed
  separately, for 80 total. Reused the matched R139 pair and R136
  test commands. `cargo clippy --locked -p aster-pager --all-targets --no-deps`,
  `cargo check --locked --workspace --all-targets`,
  `cargo fmt --all -- --check` and `git diff --check` passed with
  existing Clippy warnings in modals.rs at 770 and 772.
  `tlc2.TLC -workers 1 -config SearchPicker.cfg SearchPicker.tla`
  completed without errors for the R138 geometry invariants.

### Explicitly not claimed

TLC checks the geometry model only. The PTY evidence covers the
specified click sequences, with 15 of 24 enumerated surfaces or modes
shown on this pair. No live DeepSeek, native Windows or Linux tests,
comprehensive state or button coverage, release or issue closure.

## R140 — December 20, command feedback in both terminal modes

The paired CLI rejects the six extension commands in the Code
backend. The terminal at 20x14 sometimes left a slash alone at
the end of a line. In particular the help hint after /mcps lost
its highlight. The new system_notes_keep_slash_commands_whole_when_they_fit
test failed at width 12 on the original code. SystemMessageBlock
now uses the existing ASCII-space word separator for ASCII messages
containing a space followed by a slash. Unicode messages retain
their previous break policy. The focused test checks intact hints,
width and text reconstruction from 12 through 32 columns.

- On macOS arm64, Rust 1.97.1, default features, CARGO_INCREMENTAL=0,
  ran `cargo test --locked -p aster-pager --lib -- --test-threads=1`
  with the R136 filters and scrollback::blocks::system:: (1,876
  passed). The same binary ran unfiltered serially (10,762 passed)
  and with `--ignored --test-threads=1` (4 passed).
- `cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp`
  produced matching IDs a235bee503f8decbee92d3709c7dfe0d8a4fe1ff.
  Compared this pair with the R139 pair. Four PTY sessions per pair,
  synthetic home and local mock provider, entered /hooks, /plugins,
  /plugin, /marketplace, /skills, /workflows, /mcps and /memory in
  that order in fullscreen then minimal mode. Widths and heights
  were 20x14, 32x18, 88x30 and 140x34. Captured the initial screen
  and each command before Enter, after 500 ms and 2,100 ms later.
  At the first response capture, 10 of 56 extension requests had
  a split slash command or hint before the fix and zero afterwards.
  The help hint was highlighted on 27 of 28 fullscreen rejections
  before and all 28 after. All eight memory responses were text.
- Reviewed 25 paired sheets and native-size narrow details.
  `python3 report.py`, `python3 validate.py` and `node test.js`
  checked 400 embedded PNGs against the originals, links, image
  decoding, filters, width, zoom and Escape at 390 and 1480 CSS px.
  Checked the 74-report directory locally and by HTTP. Downloads
  SHA-256 for aster-tui-review-140-png.html is
  22aefeea2d0d92b8be556e9fff46dadce5351cbd332c8cc9fd245dbdeb520235
  and for aster-tui-review-directory-140.html is
  6ea7e31348ef33f5d7073edab9c3a8c2600919ac28d62d89f8e3adf2cd246b4b.
- `tlc2.TLC -workers 1 -config ExtensionGate.cfg ExtensionGate.tla`
  explored 16 distinct states. The analogous WrappedHistory command
  in 2026-12-18-tui-render-review explored 47,616 distinct states.
  Both finished with no error.
- Reused the R136 native PTY and integration commands against the
  R140 pair. Native PTY passed 1, tui_913_hermetic passed 15,
  shipped_tui_e2e passed 63 with two ignored. The ignored deadline
  case passed separately (80 total). The live DeepSeek test was
  not run because ASTER_CONFIG_FILE was unavailable.
- `cargo clippy --locked -p aster-pager --all-targets --no-deps`,
  `cargo check --locked --workspace --all-targets`,
  `cargo fmt --all -- --check` and `git diff --check` passed.
  Clippy retained existing warnings, none in the system block edits.

### Explicitly not claimed

The two TLC models cover extension gating and viewport anchors under
reflow. They do not prove the textwrap implementation or highlighting.
ASCII-space separation can also reflow other ASCII system notes with
a space before a slash. Mixed-language hints use the original Unicode
policy. Refusal and text responses do not establish rendering of
the six extension tabs, minimal MCP panel or memory browser. The old
edit confirmation has no active draw arm. No exhaustive state or button
coverage, native Windows/Linux validation, release or issue closure.

## R141 — December 20, tabbed lists and terminal resize hints

- On macOS arm64, Rust 1.97.1, default features, the real PTY showed
  26 unused rows between a single result and the controls at 140x36.
  At 36x12 it requested the same size even though two rows belonged
  to status and shortcuts. The focused empty_hooks_keep regression
  failed at width 140 before the fix. Measure actual picker entries
  and wrapped tab rows. Keep the top edge stable and exempt forms,
  notices, pending overlays and explicit fullscreen. Count reserved
  bottom rows in the hint.
- With CARGO_INCREMENTAL=0, cargo test --locked -p aster-pager --lib
  using the R140 focused filters passed 1,878. Running the resulting
  binary with --test-threads=1 passed 10,764, plus 4 with --ignored.
  cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp
  produced matching pair ID fae8f963d7c40077b697dec9943427e9a394c445.
  The R136 commands against this pair passed native PTY 1,
  tui_913_hermetic 15, shipped_tui_e2e 63 and the separate deadline
  test 1. Live DeepSeek remained skipped without ASTER_CONFIG_FILE.
- For the additional UI captures, ASTER_ACP_AGENT_BIN launched
  aster_shell::agent::app::run_stdio_agent with a local model fixture,
  isolated home and explicit local memory storage for the memory case.
  Used real SGR clicks on six tabs and close. Compared R140 and R141
  via VT100 cell PNGs. Checked active styles and row distances in 56
  list pairs (2–26 rows became 2), resize hints in 42 pairs, minimal
  MCP in 14 pairs and Memory in 5 pairs. Inspected 12 contact sheets
  and representative originals. Chromium decoded 234 images at 390
  and 1480 CSS px. Verified filtering, zoom, Escape and the 75-report
  index from Downloads and localhost. SHA-256 for
  aster-tui-review-141-png.html is
  a646d53fb168a0f933ca33556e325ca5ccb798db19a042bcb9dae8ae6bdda8f8.
- tlc2.TLC -workers 1 -config SearchPicker.cfg SearchPicker.tla
  completed 75 distinct states, ExtensionGate 16 and WrappedHistory
  47,616 using their matching configs. No errors.
  cargo clippy --locked -p aster-pager --all-targets --no-deps,
  cargo check --locked --workspace --all-targets,
  cargo fmt --all -- --check and git diff --check passed.
  Existing warnings remain outside the modified lines.

### Explicitly not claimed

The external Shell captures do not establish support in the packaged
Code backend. Fifteen surfaces with the paired backend plus eight
additional Shell surfaces leave legacy EditConfirm without a draw path.
State and button coverage remains incomplete. The short memory list
still has extra space and short ghost text overlaps its placeholder.
The models cover bounded layout arithmetic, gating and history, not the
renderer or native Windows and Linux. No release or issue closure.

## R142 — December 20, short suggestions over the follow-up placeholder

- The paired CLI from R141 with the external Shell backend rendered
  "okdd a follow-up" for a two-letter suggestion. The focused regression
  short_ghost_replaces failed with that same buffer. Suppress the focused
  placeholder while shell or model completion owns the empty draft.
- On macOS arm64 with Rust 1.97.1, default features and CARGO_INCREMENTAL=0,
  cargo test --locked -p aster-pager --lib with R141 filters and prompt_widget::
  passed 1,879. The library binary passed 10,765 with --test-threads=1 and
  4 with --ignored --test-threads=1.
  cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp
  produced matching ID 8985802d3d3e3d6a8d04320d06613ea95544a89d.
  R136 integration commands passed native PTY 1, tui_913_hermetic 15,
  shipped_tui_e2e 63 and the ignored deadline case 1.
  cargo clippy --locked -p aster-pager --all-targets --no-deps,
  cargo check --locked --workspace --all-targets, cargo fmt --all -- --check
  and git diff --check passed with pre-existing warnings outside the change.
- R141 external backend setup with local model responses ok, 继续 and
  Review README.md and report the changes. Compared suggestion, Tab
  acceptance and Ctrl+U clearing at five terminal sizes. Inspected
  45 paired screenshots of the draft rows and individual PTY originals.
  Residual placeholder text went from 10 to 0. All 15 accepted drafts
  matched the complete suggestions and 15 cleared drafts restored hints.
  Chromium decoded 90 embedded PNGs at viewport widths 390 and 1480.
  Checked filtering, zoom, Escape, Downloads and HTTP links in the
  76-report index. SHA-256 for aster-tui-review-142-png.html is
  a0d4acbf3ea24461aa57dc0101bbf3e46565cdc03ae4edbe152f68a0593f58f5.
- tlc2.TLC -workers 1 -config PromptGhost.cfg PromptGhost.tla checked
  5,184 distinct states with no error.

### Explicitly not claimed

The model checks cell exclusion for eligible suggestions without a slash
menu. It does not model native cursor occlusion or terminal glyph widths.
At 32 columns the undo toast can clip its label. This round does not
validate real speech, Windows or Linux, the live DeepSeek case without
ASTER_CONFIG_FILE, all button combinations, publication or issue closure.

## R143 — December 20, memory layout and a cross-build surface index

- Rust 1.97.1, macOS arm64, default features and CARGO_INCREMENTAL=0.
  In the R142 PTY, at widths 44, 70 and 88 the empty gap between two
  memory files and the actions was 12, 20 and 25 rows. Leaving a filter
  with zero matches moved the search field by 1–14 rows. Shorten the
  single list below its last entry. Preserve explicit fullscreen,
  embedded rendering, notices, split view and reading space.
- The first new test build failed with E0382 in the test. Check the
  assigned state instead of reusing the moved mode. cargo test --locked
  -p aster-pager --lib with the R142 filters and memory_modal:: passed
  1,933. The library binary passed 10,766 with --test-threads=1 and
  4 with --ignored --test-threads=1. The new test checks both density
  modes, the list origin, the search outcome and closing by mouse.
  cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp
  produced matching ID 002ef5f95a0f55be5d92cdbb17a09b7361308b23.
- Replayed the R141 isolated memory configuration under R142 and R143.
  Used /memory, slash, an absent query, Escape, ten Backspaces, Ctrl+F
  twice and Enter. Inspected 49 paired PTY reconstructions on five sheets
  and representative originals. The three gaps are now two rows.
  The top remained stationary across five browse and filter states
  in all seven geometries. tlc2.TLC -workers 1 -config MemoryList.cfg
  MemoryList.tla completed 75 states without error.
- Repeated the six-crate syn scan over 862 files. The 24 page records
  match R136. The offline source index embeds 15 R139 paired-backend
  PNGs, seven R141 external Shell PNGs and the R143 Shell memory browser.
  Checked the contact sheet and all PNG hashes across R141 through R143
  (234, 90 and 121). Chromium decoded 121 embedded PNGs at 390 and 1480
  CSS px. Tested source index expansion, filtering, zoom, Escape, the
  77-report directory, file links and HTTP links. Downloads SHA-256
  for aster-tui-review-143-png.html is
  0b9ce134d173552ec86624d04ba5efb2e8673da2da61fcb535d7020c83a981b8.
- Ran R136 native PTY and integration commands with the R143 pair.
  Native PTY passed 1, tui_913_hermetic 15, shipped_tui_e2e 63 and the
  separate deadline test 1. cargo clippy --locked -p aster-pager
  --all-targets --no-deps and cargo check --locked --workspace
  --all-targets passed with existing warnings outside the changed lines.
  cargo fmt --all -- --check and git diff --check passed.

### Explicitly not claimed

The mixed-build index tracks evidence of opening pages. It does not
establish exhaustive state, Markdown or click coverage, or the presence
of external Shell capabilities in Code. The old EditConfirm has no
active draw path. At 20 columns the no-match hint truncates. The geometry
model assumes the supplied footer size and counts, without proving
terminal rendering. No native Windows or Linux runs, live DeepSeek
without ASTER_CONFIG_FILE, release or issue closure.

## R144 — December 20, transient actions and memory filter hints

- Real PTY sessions on macOS arm64 exposed a partial ctrl+z chord at
  20 columns and a clipped plan-mode shortcut at 44. At 20x14 the filter
  showed a clipped clear instruction while Backspace removed one character.
  Fit whole actions at paint time and describe filter editing.
- With Rust 1.97.1, CARGO_INCREMENTAL=0 and defaults, cargo test --locked
  -p aster-pager --lib using R143 filters plus tips:: passed 2,001.
  The resulting library binary passed 10,768 with --test-threads=1 and
  4 with --ignored --test-threads=1. cargo build --locked -p aster
  -p aster-acp --bin aster --bin aster-acp produced pair ID
  4933c83e042045aa18f2a63b65bd49831a391a2d. R136 integration commands
  passed native PTY 1, tui_913_hermetic 15, shipped_tui_e2e 63 and
  the ignored deadline case 1. cargo clippy --locked -p aster-pager
  --all-targets --no-deps and cargo check --locked --workspace
  --all-targets passed with existing warnings outside the new code.
  cargo fmt --all -- --check and git diff --check passed.
- With the R141 isolated Shell setup, typed plan, cleared and restored
  25 ASCII characters, disabled compact mode at 26 rows, double-clicked
  the same assistant entry twice within ten seconds, set synthetic SSH
  markers and queued a request during a delayed local response with Dock
  off. Checked 48 action pairs, 18 undo, five short-terminal and 28
  memory pairs. The main action was incomplete in 23 prior frames and
  zero current frames. Verified three restored drafts after widening.
  Inspected ten contact sheets and individual originals. Checked 198
  embedded PNG hashes and Chromium decoding, zoom, Escape, filtering,
  390/1480 px layouts and the 78-report directory over file and HTTP.
  Downloads SHA-256 for aster-tui-review-144-png.html is
  a03597d1e6a74ec55318f12cd97303c4ed9f01d56194c7f7529ec810b225a598.
- tlc2.TLC -workers 1 -config TipFit.cfg TipFit.tla completed 808 states
  with no errors after binding the three lengths as one tuple in Init.

### Explicitly not claimed

Two clipboard-dependent tips were checked by renderer tests only. No
native clipboard changes were requested. The model covers whole-action
width choices and excludes terminal rendering and real input routing.
No real SSH connection, live DeepSeek test without ASTER_CONFIG_FILE,
Windows or Linux execution, full click coverage, publication or issue closure.

## R145 — December 20, queue actions across narrow widths

- macOS arm64, Rust 1.97.1. The full, compact and symbol sets now share
  cell widths for painting and mouse targets. At 14 columns a one-digit
  row can show its number and all actions but has no draft preview.
- Compared builds 4933c83e and 8f6a4f26 with isolated PTYs, local model
  and Shell backend. Across 22 widths, one and two hover moves showed
  all three buttons 19/44 before and 44/44 after. The number appeared
  32/44 before and 44/44 after. Leaving the queue hid actions 22/22.
  SGR clicks at 14, 20, 24 and 44 columns opened the editor, removed
  a draft and sent the replacement (12/12). Editing and sending exposed
  a stale Enter hint.
- cargo test --locked -p aster-pager --lib with the focused filters
  passed 2,045. Running that library test binary with --test-threads=1
  passed 10,769 and --ignored passed 4. cargo build --locked -p aster
  -p aster-acp --bin aster --bin aster-acp produced the PTY pair.
  The native mouse test passed 1, tui_913_hermetic passed 15,
  shipped_tui_e2e passed 63 with 2 ignored, and separately running
  goal_setup_deadline_returns_control_and_preserves_the_goal passed 1.
- tlc2.TLC -workers 1 -config QueueActions.cfg QueueActions.tla
  checked 4,840 distinct layout and permission states without error.
  cargo clippy --locked -p aster-pager --all-targets --no-deps caught
  two dynamic indexes. Passing the fixed label and flag directly resolved
  both. Clippy and cargo check --locked --workspace --all-targets then
  passed with warnings. cargo fmt --all -- --check requested one line
  wrap, applied before the next checks.
- python3 report.py and verify.py matched 164 embedded images in 82
  comparisons. node test.js decoded all images at 390 and 1480 pixels
  and checked filtering, zoom and Escape. Downloads SHA-256 for
  aster-tui-review-145-png.html is
  68b79abf2c9692e6e14c0a1abbfccc212de3167dd762e203aa0526800315f837.

### Explicitly not claimed

Screenshots and initial tests predate the index cleanup. The formal
model checks geometry, not the terminal or input lifecycle. No claim
of a usable preview at every width, live DeepSeek, all button coverage,
native Windows or Linux, release or issue closure.

## R146 — December 20, lifetime of the queue Enter hint

- R145 showed Enter both as save and send while editing, and advertised
  sending after the last row disappeared. In AgentView::draw clear
  only the send-now hint before allocating the row if the queue head
  cannot be sent, the composer has content or a queued edit owns Enter.
- macOS arm64, Rust 1.97.1. cargo build --locked -p aster -p aster-acp
  --bin aster --bin aster-acp produced matching 612d152c pair IDs.
  Repeated R145 isolated PTY clicks against 8f6a4f26 and 612d152c.
  Each build handled all 12 clicks. Checked 32 paired screenshots.
  In 16 checks covering editing, cancellation, send and subsequent resize
  stale hints fell from 12 to zero. All eight pre-edit and pre-send
  checks retained the action, including the key-only label at 14 columns.
- python3 report.py and verify.py checked 64 embedded PNGs. node test.js
  checked decoding, filtering, zoom and Escape at 390 and 1480 CSS px.
  node catalog.js tested 80 report links in the file and HTTP indexes.
  Downloads SHA-256 for aster-tui-review-146-png.html is
  0e8f805e4a8307d49c318ec752bd99881fdb51f6b13e988357a8371370514488.
- R136 PTY commands against the new pair passed the native mouse and
  resize case, 15 tui_913_hermetic and 63 shipped_tui_e2e cases.
  Of two ignored cases the separately run deadline case also passed.
- The first focused run passed 2,045 and failed the new hint regression.
  The test terminal populated the newly freed slot with small_screen_tip.
  Mark first-run screen advice evaluated in this test to isolate the
  queue sequence and retain the empty-slot assertion.
- cargo test --locked -p aster-pager --lib with R145 filters and
  send_now_tip_tracks passed 2,046. The library binary passed 10,770
  with --test-threads=1 and 4 with --ignored --test-threads=1.
  cargo clippy --locked -p aster-pager --all-targets --no-deps and
  cargo check --locked --workspace --all-targets passed with warnings.
  Clippy preceded the final fixture-only screen flag. cargo fmt --all
  -- --check and git diff --check passed.
- Repeated the R143 source scan. Across 862 files the scanner counted
  361 draw entries, 40 mouse entries, 63 Markdown branches and 24 modal
  variants. The additional draw entry is render_active_tip.

### Explicitly not claimed

These are inventory counts. Coverage by state combination is still open.
The comparison uses an isolated local model and Shell backend. No live
DeepSeek run without ASTER_CONFIG_FILE, native Windows or Linux run,
formal proof of the tip lifecycle, issue closure, push or release.

## R147 — December 20, Markdown input mapping and code alignment

- See [MarkdownExamples.md](MarkdownExamples.md) for the source digest,
  20 JSON-encoded input strings, match sites with observed counts and
  200 PNG digests across five terminal widths. The R143 source scanner
  returned the same inventory as R146. The 63 match sites all ran in a
  separate instrumented copy using render_markdown_ratatui_with_buffers_width.
  Each label was checked in order against the scanner result.
- Evidence from real paired PTYs showed four extra columns on line two
  of an indented block. cargo test --locked -p aster-markdown --lib
  unhighlighted_code_keeps_only_relative_indentation failed on the initial
  tree. Align code bytes to the parser body line by line with the same
  suffix check used by syntax highlighting. Raw mode retains delimiters.
  cargo test --locked -p aster-markdown --lib passed 545 after the fix.
- macOS arm64, Rust 1.97.1, CARGO_INCREMENTAL=0. cargo build --locked
  -p aster -p aster-acp --bin aster --bin aster-acp. PTY pair 612d152c
  compared with 51d68804 using isolated homes and local model responses.
  Five code examples at 24, 32, 44, 72 and 112 columns regained matching
  start columns in 25/25 pairs, retaining relative body indentation.
  R136 native test passed 1, tui_913_hermetic passed 15, shipped_tui_e2e
  passed 63 with 2 ignored and its separate deadline case passed 1.
- cargo clippy --locked -p aster-markdown --all-targets --no-deps passed
  with existing question-mark and sort_by_key suggestions at mermaid.rs
  and parse.rs outside the changed code. cargo check --locked --workspace
  --all-targets passed with warnings. cargo fmt --all -- --check and
  git diff --check passed. tlc2.TLC -workers 1 -config CodeLineRanges.cfg
  CodeLineRanges.tla found no error across 13,728 distinct states.
- python3 review.py, report.py and verify.py checked 100 pairs. The
  browser test found that the enlarged image remained in the closed dialog.
  Clear it on close. node test.js then decoded all 200 images at 390 and
  1480 px and exercised each width, each sample link, search, zoom and Esc.
  node catalog.js checked 81 entries via file and HTTP. Downloads SHA-256
  for aster-tui-review-147-png.html is
  d535e00ac8bb9e1e51c56e5c9114cd5458d9eab26612348ef9c91e1af839b3d5.

### Explicitly not claimed

The bounded byte-range model assumes verified suffixes. Source matches
are neither complete branch coverage nor proof of all UI combinations.
The vt100 capture drops parts of joined emoji. A separate PTY byte probe
found all four sequences intact six times each. Font display remains open.
Quoted indented code and backslash breaks still needed work at R147.
No native Windows or Linux, live DeepSeek, push, release or issue closure.

## R148 — December 20, quoted code and hard line breaks

- [MarkdownBreaks.md](MarkdownBreaks.md) records 28 inputs, all 63
  parser match sites and 280 PNG hashes. The prior report showed extra
  structural spaces inside quote rails and a literal backslash at a
  Markdown hard break. Both new regression tests failed on 51d68804.
  An intermediate edit removed two trailing spaces that an existing test
  preserves. Limit removal to the backslash and preserve code literals.
  The raw text helper joins CRLF input with LF. The test checks that the
  literal backslash survives that line-ending conversion.
- cargo test --locked -p aster-markdown --lib passed 547. cargo clippy
  --locked -p aster-markdown --all-targets --no-deps passed with the same
  two findings outside the edit as R147. cargo check --locked --workspace
  --all-targets, cargo fmt --all -- --check and git diff --check passed.
- macOS arm64, Rust 1.97.1. The first cargo build --locked -p aster
  -p aster-acp --bin aster --bin aster-acp exhausted disk at link time.
  Removed 1,466,645,832 bytes of temporary compiled review helpers with
  retained sources and rebuilt. Both IDs matched 2c6b9bd3. The R136
  native PTY command passed 1, tui_913_hermetic passed 15, shipped_tui_e2e
  passed 63 with 2 ignored and the separate deadline case passed 1.
- Ran paired PTYs against a local model. python3 compare.py and review.py
  checked 140 pairs. 15 quoted code pairs lost four extra columns and
  25 hard-break pairs lost the visible marker. Code literals retained both
  backslashes in every width. Comparing the body text and RGB image crops
  excluding time labels found differences only in those 40 pairs.
  The earlier 25 code alignment checks also passed on both builds.
- python3 report.py and verify.py verified embedded hashes. node test.js
  checked 280 images at 390 and 1480 px including width and source
  navigation. node catalog.js checked the file and HTTP listings with
  82 reports. Downloads SHA-256 for aster-tui-review-148-png.html is
  70078c8f3877d335c1589d394caa0f6e07e462cb303494d5861e7d86ee5784ef.

### Explicitly not claimed

The 63 recorded matches exclude unenumerated conditions and arbitrary
combinations. Emoji remain truncated by vt100 despite complete raw bytes
in the repeated probe. The R147 model covers byte offsets only. No native
Windows or Linux, live DeepSeek, push, release or issue closure.

## R149 — December 20, input signatures and startup queue actions

- [MouseInputs.md](MouseInputs.md) records all 68 direct MouseEvent
  and MouseEventKind signatures in the six-crate R143 syntax scan.
  The previous signature check missed 28 MouseEventKind inputs. Checked
  test module boundaries for 12 test helpers. The remaining 16 include
  QueuePane::handle_mouse. Matched its three RowActionButton fields to
  the three hit methods and their consumers in app/mouse.rs.
- Used the R148 pair 2c6b9bd3, macOS arm64, isolated homes and a delayed
  local model. The first PTY script acted while the session was starting.
  Editing and cancelling the first draft worked at 14, 20, 24 and 44
  columns but Send now was unavailable in all four. Retained those
  observations. A second script waited for Thinking before queuing.
  The running turn handled all 12 actions. The new message appeared in
  history in every width, including after resizing to 88 columns.
- Ran the temporary PTY binary with TESTWIDTH in 14, 20, 24, 44 for
  both scenarios. python3 report.py and verify.py checked 32 pairs and
  64 hashes. node test.js decoded 64 images, expanded the 68-entry
  inventory, filtered to the queue handler, filtered the screenshots
  and tested zoom and Escape at 390 and 1480 px. node catalog.js
  verified the 83-entry offline and HTTP directory. Downloads SHA-256
  for aster-tui-review-149-png.html is
  cc51e54c5281621b1b0bacddf96204d3c21cfc48fa68ff79b52006b1a3e90fe4.

### Explicitly not claimed

The signature scan does not cover every coordinate-only action, widget
or callback. Only queue operations were exercised here. The four absent
send buttons were not clicked or counted. No release or issue closure.

## R150 · Settings search, preview spacing and stepper hit targets

On macOS arm64, Rust 1.97.1, CARGO_INCREMENTAL=0, the paired CLI and ACP
build changed from 2c6b9bd34ae32d7ce3031a3a3113e54a21b34d25 to
0e1a19290f60a4a682a642031a6c0989662cd209. Captured with an isolated
home and local provider via the PTY recovery harness.

- A click on the search hint followed by hints yielded nts. All five
  widths now preserve hints. The search target follows the painted row.
- At 96×34 the gap from the clamp note to shortcuts shrank from 17
  empty lines to one. Six presses at the same decrement coordinate in
  each 160×50 run took 120 to 95 before and to 90 after.
- Both regression tests failed before their respective changes.
  `cargo test --locked -p aster-pager --lib -- settings_modal --test-threads=1`
  passed 209. The same library binary with `--test-threads=1` passed
  10,772, then 4 more with `--ignored --test-threads=1`.
  `cargo test --locked -p aster-pager --test settings_e2e -- --test-threads=1`
  passed 279.
- `cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp`
  produced matching IDs. tui_mouse_scroll_recovery_e2e passed 1,
  tui_913_hermetic passed 15, shipped_tui_e2e passed 63 with 2 ignored.
  The ignored goal_setup_deadline_returns_control_and_preserves_the_goal
  passed separately. The DeepSeek case requires ASTER_CONFIG_FILE.
- `cargo clippy --locked -p aster-pager --all-targets --no-deps` passed
  with warnings including an unchanged loop in settings_modal/state.rs.
  TLC 1.7.4, `tlc2.TLC -workers 1 -config NAME.cfg NAME.tla`, completed
  SettingsFilterRows (551,412 distinct states) and SettingsStepper
  (3,262) without errors.
- Reviewed eight contact sheets and selected full-size views. Verified
  all 75 pairs against SHA-256 and decoded all images at 390 and 1480
  CSS pixels. Filter, zoom, Escape and the 84-report directory worked.
  aster-tui-review-150-png.html SHA-256
  7efee6153ffe1f88c1e4406940a449e4fc915611205240a9b729187e8f5d8f17.

### Explicitly not claimed

The bounded geometry models do not prove all Rust or terminal behavior.
The settings popup still clips save feedback in choice-full-96x34.
This review does not establish complete coverage or release readiness.

## R151 · Settings save feedback at the modal layer

The 96×34 PTY screen showed only the tail of a saved setting above
scrollback. At 72 columns the entire toast was hidden. A new regression
using AgentView::draw failed at the visible feedback assertion. Settings
now reserves the existing tip row, or uses the bottom border if the tip
is absent. No new row is allocated. The regression compares all cells
outside that line and the popup edges at 34, 12 and 34 rows.

- Same host and toolchain as R150. The R150 workspace check
  `cargo check --locked --workspace --all-targets`,
  `cargo fmt --all -- --check` and `git diff --check` exited zero.
- `cargo test --locked -p aster-pager --lib -- settings_toast_stays settings_modal --test-threads=1`
  passed 210. The binary passed 10,773 plus 4 ignored run separately.
  settings_e2e passed 279, the recovery PTY passed 1 and tui_913_hermetic
  passed 15 with the R150 commands and pair
  40cd481ada08db192760445fa36b36bf55b91d34.
- TLC 1.7.4 with SettingsNotice.cfg and SettingsNotice.tla checked
  57,358 distinct states with no errors. The model checks centering and
  row separation on bounded abstract inputs.
- Inspected three sheets and individual popup captures. R151 compared
  28 pairs with R150. Verified 56 embedded PNG hashes and browser image
  decoding at both widths. The directory listed 85 reports.
  aster-tui-review-151-png.html SHA-256
  d47dfbd839606c5908518c2a4d4ffc7a3ad73331fae08ee968fd58ea274750d3.

### Explicitly not claimed

Screen mode feedback still truncates the restart instruction at widths
44, 32 and 24. Other modals, live providers and other operating systems
were not covered by these observations.

## R152 · Screen mode restart instruction

The R151 recording at 24×8 ended at “Screen mode: fu…”. The selected
mode is already displayed in Settings. Condensed the transient message
to “✓ Restart to apply”. The original choice and persistence effect are
unchanged. Paired build f486f7503674e44087ed44e8287b8b0128b93101
on macOS arm64, same toolchain and build commands as R150.

- Inspected each saved screenshot at 96×34, 72×24, 44×22, 32×16 and
  24×8. Verified that each frame has exactly one line containing the
  full restart instruction. Reviewed three contact sheets including
  expiry, group toggles, picker sizes and footer actions against the
  pre-fix baseline. The directory contains 86 reports. All 56 PNG hashes
  and browser checks passed for aster-tui-review-152-png.html
  (d156987caead7fa51d112632b64c6539a4b3156b084a24313156d836d7822fed).
- `cargo test --locked -p aster-pager --lib -- settings_toast_stays settings_modal screen_mode --test-threads=1`
  passed 247. The same binary passed 10,773 plus all 4 explicitly
  selected ignored cases. The R150 commands passed 279 settings_e2e,
  one recovery PTY, 15 hermetic and the ignored deadline test.
- Both R151 and R152 passed shipped_tui_e2e (63 passed, 2 ignored,
  deadline separately passed), Clippy and workspace checks with
  warnings, formatting and diff checks using the R150 commands.
  No Clippy diagnostic identified the modified screen mode setter.

### Explicitly not claimed

The external DeepSeek run remains unverified. The settings notice
model only covers layout constraints. These screenshots do not cover
other restart-required settings or establish all-component coverage.
No release or issue closure is claimed.

## R153 · Wheel traversal through the oldest message

Rust 1.97.1, macOS arm64, incremental compilation off. R152 was
the baseline. The paired binaries after the change both identified
a5d11a2ba7762dae1a1690a4df4966aeaffaf567.

- The previous layout allocated zero rows to the header at height 6.
  Its text painted over history on terminals 6–8 rows tall. The new
  regression failed with 0 instead of 1 at 24×6. The short terminal
  layout now reduces the history minimum when overcommitted.
- `cargo test --locked -p aster-pager --lib -- views::agent:: short_history composer_layout scrollback::state::nav --test-threads=1`
  passed 112. Running the library binary serially passed 10,774 and
  another 4 with --ignored. TLC 1.7.4 with ShortHistory.cfg and
  ShortHistory.tla checked 116 abstract allocations with no errors.
- The R150 paired build command initially failed with linker errno 28.
  After removing obsolete temporary audit binaries it passed. The same
  recovery PTY, hermetic and deadline commands passed 1, 15 and 1.
  shipped_tui_e2e passed 62 with 2 ignored and 1 failure. The
  operation_liveness.rs:510 connector test reached its three-second
  receive timeout, then passed alone in 2.13 s on the identical pair.
  No timeout changed. Clippy and workspace checks passed with warnings.
  Formatting and diff checks passed.
- Used the isolated PTY fixture with user message HISTORYTOP, one local
  assistant reply containing 36 paragraphs line00 alpha through line35
  alpha and a final ENDMARK. Two height sweeps covered 6 through 16
  rows at widths 24 and 80. Five fresh sessions sent 86 SGR wheel
  events up then 86 down at column 8 row 3. These are individual
  events with time for repaint. Each direction exposed all 36 body
  paragraphs below the header. At 24×8 the old first message was
  never visible below the header and 86 frames overlapped. The new
  first message appeared after 74 events with zero overlaps. At 32×12,
  44×16, 80×24 and 96×34 it appeared after 70, 66, 63 and 53.
- Nine sheets of selected comparisons plus individual short views
  inspected. Verified 27 replay groups mapping 1,862 captured states
  to 730 distinct embedded PNGs by SHA-256. Browser interaction and
  image mapping passed at 390 and 1480 px. Directory links passed for
  87 reports. aster-tui-review-153-png.html SHA-256
  e5af4fd16afb2bdabe399091af7f666fa69637543d339e0a171e6d02c18b0a53.

### Explicitly not claimed

Wheel steps are not component coverage. The bounds exclude terminals
below six rows, native scrollback and other OSes. The handshake failure
has no established root cause. In compact mode the return arrow may be
behind the prompt and its mouse target can capture a draft click.

## R154 · Follow indicator versus the composer

On macOS arm64 (Rust 1.97.1), R153 allocated the three-cell follow
target at x=11,y=5 in a 24×8 terminal. That rectangle intersected the
prompt at x=1,y=5,width=22,height=2. The new regression failed at that
intersection. The actual PTY hid the arrow at 24×8 and 32×12 and
returned to the newest content on a click in the draft field.
When the prompt begins at the history boundary, the target now uses
three vacant cells at the left of the lowest suitable history row.
If none fit it clears the target. With a separator the arrow stays
centered as before.

- `cargo test --locked -p aster-pager --lib -- views::agent:: short_history task_icon_mouse_tests composer_layout scrollback::state::nav --test-threads=1`
  passed 160. The interrupted library run was restarted from the same
  binary. It passed 10,775 plus the other 4 with --ignored. The R150
  paired build succeeded after clearing obsolete temporary compiled
  audit archives on a linker errno 28. Both binaries reported
  27ea253790872f42736a36a5c6b6664c21914f62. The recovery PTY passed 1,
  hermetic tests 15 and the separate deadline case 1.
- A fresh 24×8 traversal still reached the top after 74 up events,
  with all 36 paragraphs readable in each direction. After nine up
  events, a draft-field click preserved history and clicking the drawn
  arrow returned to ENDMARK at 24×8, 32×12, 44×16, 80×8, 80×20, 80×21
  and 80×24. Draft text survived both clicks in the first two and
  80×20 / 80×21. A local streaming provider appended numbered updates.
  After 12 up events, waiting two seconds, enlarging to 96×34 and
  restoring 24×8, 44×16 or 80×24 retained paragraphs 31, 27 and 25
  respectively. A subsequent click at 96×34 resumed incoming updates.
- TLC 1.7.4 checked FollowMargin.cfg and FollowMargin.tla with
  8,191 distinct abstract states without errors. Reviewed six sheets
  and individual 24×8 images. Compared 120 embedded PNG hashes with
  originals in 60 groups. Browser decoding, filtering and zoom passed
  at 390 and 1480 CSS pixels. Both versions of the index opened R154
  from 88 reports. aster-tui-review-154-png.html SHA-256
  b749a8ea8bc97023cd48cd6ce40ea55be321f591b3909fdd2a6b341e47ba60d9.
- The R150 shipped_tui_e2e command passed 63 with 2 ignored, including
  a pass for the previously timed-out connector handshake test.
  Clippy and workspace checks passed with warnings, including existing
  future-compatibility notices. No new diagnostic in the edited hunks.
  Formatting and diff checks passed.

### Explicitly not claimed

The external DeepSeek run remains unverified. The model assumes a
margin at least three cells wide and abstracts occupied cells. A
completely occupied margin has no fallback arrow. The live tests use
a local provider and a single assistant turn. This is not all terminal
modes, all providers, all buttons or a completed release.

## R155 · Context usage and history navigation

On macOS arm64 with Rust 1.97.1, a 24×8 modal exposed only two of
ten diamond rows at a time. The new regression failed on that layout.
The usage tab now omits the grid if its cells cannot fit together in
the available body. Numeric categories remain accessible. At 96×34
the complete grid remains visible. The transcript block is unchanged.

- Ran `cargo test --locked -p aster-pager --lib -- usage_modal context_info modal_window --test-threads=1` (134 passed), then the library
  binary serially (10,776 passed plus four passed with --ignored).
- Ran `cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp`.
  Both binaries reported bec272d0a714d8ff59ee77698c37c921a6e24254.
  The native tui_mouse_scroll_recovery_e2e harness passed one test,
  tui_913_hermetic passed 15 and shipped_tui_e2e passed 63 with two
  ignored. The ignored goal_setup_deadline test passed separately.
- Ran `cargo clippy --locked -p aster-pager --all-targets --no-deps`,
  `cargo check --locked --workspace --all-targets` (existing warnings),
  `cargo fmt --all -- --check` and `git diff --check` successfully.
- Ran TLC 1.7.4 with `tlc2.TLC -workers 1 -config UsageChart.cfg UsageChart.tla`.
  The bounded geometry model checked 121,500 distinct states without errors.
- Compared the R154 and R155 pairs across eight sizes, three paths each.
  The first exploratory script sought a hidden top arrow at heights
  through 20. Those attempts are excluded. Short layouts exercised
  the visible follow control and a resize across the height threshold.
  Reviewed 13 comparison sheets and selected full-size captures.
  The offline HTML matched 256 pairs by SHA-256, with 302 unique PNGs.
  Chromium checked all image positions, step controls, search, zoom
  and the 36-field index at 390 and 1480 CSS pixels.
- Replayed the gallery81 fixture on an isolated current source copy
  with a substitute clipboard. Both probes passed. The plan opened,
  the side question closed and retired its target, and copying the
  working directory delivered /tmp to the substitute. Of 36 HitArea
  fields, 27 map to component tests, four to terminal runs, three
  to these isolated probes and two have no painted control.
  Offline report SHA-256 is
  2d87fa06a5c4a78e3d182f14a1b159a540d0932b3ef81ea7b22c71ee5a29a679.

### Explicitly not claimed

No live DeepSeek run without ASTER_CONFIG_FILE, system clipboard
delivery, native Windows or Linux run, proof of Rust equivalence,
exhaustive dynamic mouse paths, complete product coverage or release.

## R156 · MCP setup selection and stable option rows

On macOS arm64 with Rust 1.97.1, rendered the setup form with 24
options and a validation message. In the initial regression the
selected index remained 23 after clicking Site 22. At 36×12 and
40×12 the body was blank even though Save remained visible.
The form now publishes the painted rows to PickerHitAreas. Both
entry paths clear the list targets before opening setup. Clicking
selects without submitting. Wheel movement uses the keyboard path.
Short layouts drop spacing and then the hint before dropping options.

The first repair moved 20 of 42 clicked rows away from the pointer.
The final implementation preserves the first visible entry when it
can still show the selection. No clicked row moved in the same 42
scenarios. The minimum-height probe also checked two successive
clicks on the same row at each width 36 through 160 in both modes.
All 250 layouts retained the clicked choice and cleared the error.

- Ran `cargo test --locked -p aster-pager --lib -- extensions_modal modal_footer mcp_setup modal_window --test-threads=1` (253 passed).
  Reused the library executable serially (10,777 passed, four ignored)
  and then with --ignored (four passed).
- Ran `tlc2.TLC -workers 1 -config McpChoices.cfg McpChoices.tla`
  using TLC 1.7.4. Checked 387,120 distinct states for option and
  error placement, row mapping and stable selection after a click.
  Body heights span 3–50, counts 1–64 and all selections. The previous
  offset samples zero, the selected index, half that index and the last index.
- Ran isolated `aster_pager-audit --nocapture --test-threads=1 gallery156`
  with local fixtures, a temporary HOME and a buffer recorder.
  The initial script included the border in its end-of-line match and
  failed to send events. Discarded it and repeated both builds with
  the painted option label followed by a space. Checked state and
  rendered row positions for 42 interactions. Six other cases showed
  only the resize hint. Twelve of the 42 had no visible target before
  the change and received no baseline input.
- Reviewed six contact sheets and selected full-size originals.
  Chromium checked controls, search, zoom, image bindings and the
  source index at 390 and 1480 CSS pixels. The standalone report
  aster-tui-review-156-png.html contains 192 comparison pairs with
  132 unique PNGs, verified against their SHA-256 digests. Report
  SHA-256 is 569920653536c413ea9b5d9f75c329b989554bddbf0b79fe498d05a52320338c.
  The local and served indexes contain 90 reports and open this entry.
- The six-crate syntax scan covered 864 source files. Among named
  struct fields containing a Rect type, 46 include a collection and
  203 do not use the indexed collection types. This is a declaration
  inventory. It includes layout and cache fields as well as mouse targets.
- Ran `cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp`.
  Both binaries reported cdb58d18a97044f7d2ae991fcc039d108109d16d.
  The native tui_mouse_scroll_recovery_e2e harness passed one,
  tui_913_hermetic passed 15 and shipped_tui_e2e passed 63 with
  two ignored. The ignored goal_setup_deadline test passed separately.
- Ran `cargo clippy --locked -p aster-pager --all-targets --no-deps`
  and `cargo check --locked --workspace --all-targets` with existing
  warnings. No Clippy diagnostic referenced the five changed Rust files.
  `cargo fmt --all -- --check` and `git diff --check` passed.

### Explicitly not claimed

The isolated setup interaction probes exercised real render and mouse
handling. They did not log into an external provider or execute OAuth.
No live DeepSeek test without ASTER_CONFIG_FILE, native Windows or
Linux run, proof of equivalence to Rust, universal dynamic interaction
coverage or release is claimed.

## R157 · Image actions and delivery feedback

On macOS arm64 with Rust 1.97.1, an isolated clipboard rejection left
"Copied image" on screen before and after delivery. A synthetic target
drove the real copy handler. A controlled clipboard replacement prevented
writes to the system clipboard. The new worker reports its result on a
channel. A repeated request while waiting reports the operation in progress.
The toast tick consumes the result, including a disconnected sender.
Parent and child views request ticks while waiting for the result, even
if the initial message has already expired.

The first card-level probe found no painted actions on any of six
first frames. All 72 planned clicks were skipped. Repeating the same
draw before looking up the targets exposed both buttons. The visibility
test used the previous pane geometry and the loading label was drawn
before trying to load the image. The final version uses the current
content bottom and only draws the loading state without an overlay.

- Ran isolated `aster_pager-audit --nocapture --test-threads=1 gallery157`
  with a temporary HOME and a cell recorder. Checked all 128 feedback
  positions on each side, including eight sizes, two outcomes, with
  and without a sticky reconnecting status, at four points in time.
  The parent and child tick-demand probe verified isolation, result
  delivery and return to idle. A separate fixture used Kitty test mode,
  a generated PNG and substitutes for the native opener and clipboard.
  At 24×8, 32×10, 36×12, 44×16, 80×24 and 108×36 all six cells of
  each of [Open] and [Copy] dispatched correctly on the first draw.
  Compared all 72 actions with the previous second draw.
- Ran TLC 1.7.4 with `tlc2.TLC -workers 1 -config ImageCopy.cfg ImageCopy.tla`
  (2,018 distinct states) and `tlc2.TLC -workers 1 -config MediaButtonRow.cfg MediaButtonRow.tla`
  (105,000 distinct states). Both passed. The first model uses weak
  fairness for processing ready results. The second checks cropped
  image heights of 1–20 rows in viewports of 1–50 rows at three origins.
- Reviewed six contact sheets and individual first frames, result and
  expiry screenshots. Verified all 304 image positions against their
  original bytes, 67 unique PNGs. Chromium checked all 38 sequences
  at 390 and 1480 CSS pixels. The browser script initially selected a
  hidden step after filtering and then queried before the zoom dialog
  finished closing. Scoped the click to the visible article and waited
  for the dialog to release the image before counting again.
  The local and served 91-entry directories opened the report.
  SHA-256 for aster-tui-review-157-png.html is
  ce28099fb1b841cda878a7b980336dbe1d637821137af088f855094fdfaea86a.
- Ran `cargo test --locked -p aster-pager --lib -- task_icon_mouse_tests notices:: media:: app_view_tests --test-threads=1`
  (60 passed). The library executable passed 10,779 serially and
  four more with --ignored. See [MediaActions.md](MediaActions.md).
- Ran `cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp`.
  Both binaries reported 3c30a449c0794999b6699c42a0a4716157d4e005.
  The native tui_mouse_scroll_recovery_e2e harness passed one,
  tui_913_hermetic passed 15 and shipped_tui_e2e passed 63 with two
  ignored. The ignored goal_setup_deadline test passed separately.
- Ran `cargo clippy --locked -p aster-pager --all-targets --no-deps`
  and `cargo check --locked --workspace --all-targets` with warnings.
  The collapsible match at agent_view/mod.rs:2164 concerns an unchanged
  WebFetch URL check. The macOS linker repeated the compact unwind
  warning from R156. `cargo fmt --all -- --check` and `git diff --check` passed.

### Explicitly not claimed

The cell images exclude Kitty pixel overlays. The 24×8 native opener
message is truncated. These fixtures do not prove native clipboard or
file opener integration, all terminal protocols, Windows or Linux behavior,
a live DeepSeek run without ASTER_CONFIG_FILE, or release readiness.

## R158 · Narrow media controls and playback

On macOS arm64 with Rust 1.97.1, the original Open rectangle extended
past the viewport in three playing cases (14×9, 18×9, 20×9) and the
14×9 finished case. The 24×8 decoder hint was cut mid-word. The new
layout keeps the action inside the media row, shortens the clock and
selects a complete hint. It suppresses an installation command that
does not fit. See [MediaActions.md](MediaActions.md).

- Ran TLC 1.7.4 with `tlc2.TLC -workers 1 -config MediaButtonWidth.cfg MediaButtonWidth.tla`.
  Width 12 with a seven-character clock and four-character duration
  originally dropped the brackets. After the fix, all 12,744 distinct
  states passed. A temporary Rust probe checked 885 actual button rows
  across widths 4 through 180 and five label pairs.
- Reviewed 63 paired sequences, 46 clicks after the fix and 17 absent
  targets. Verified 252 embedded image positions against original hashes
  (111 distinct PNGs), checked controls at 390 and 1480 CSS pixels in
  Chromium and opened the local file in Safari. Verified the 92-entry
  directory via file and HTTP. The SHA-256 of aster-tui-review-158-png.html
  is 196f615331c205e0abef45392a3ea7a6ba8cd63ba99d62508a331e1c56091288.
- Ran `cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp`.
  Both reported 16672ff4fd952639c1037a2a53345b11edf40087.
  tui_mouse_scroll_recovery_e2e passed one, tui_913_hermetic passed 15,
  shipped_tui_e2e passed 63 with two ignored. The ignored goal setup
  deadline case passed separately.
- Ran `cargo clippy --locked -p aster-pager --all-targets --no-deps`
  and `cargo check --locked --workspace --all-targets` with warnings.
  No Clippy diagnostic referenced the three edited media files.
  `cargo fmt --all -- --check` and `git diff --check` passed.
- Rebuilt after correcting bracket retention with
  `cargo test --locked -p aster-pager --lib -- task_icon_mouse_tests notices:: media:: inline_media_ffmpeg --test-threads=1`.
  All 68 passed. The rebuilt library test executable passed 10,780 with
  `--test-threads=1` and another four with `--ignored --test-threads=1`.

### Explicitly not claimed

The fixtures exclude Kitty graphics pixels, native clipboard and file
opening, real FFmpeg playback, Windows, Linux and live DeepSeek without
ASTER_CONFIG_FILE. At 14 columns the labels touch and narrow toast text
can still be abbreviated. The bounded model covers row geometry only.
Neither global component coverage nor release readiness is established.

## R159 · Diagram controls through resize and scroll

On macOS arm64 with Rust 1.97.1, the old diagram exposed two actions at
64 columns, one at 32 and none at 24. The painter now selects complete
labels by available columns, giving all three actions priority over the
prefix. The narrow clipping regression covers five widths and checks
exact painted text and target bounds. See [MediaActions.md](MediaActions.md).

- Ran `cargo test --locked -p aster-pager --lib -- mermaid affordance diagram task_icon_mouse_tests --test-threads=1`.
  All 140 passed. The same library executable passed 10,781 serially
  and four with --ignored. TLC 1.7.4 ran
  `tlc2.TLC -workers 1 -config DiagramRow.cfg DiagramRow.tla` and
  checked 482 distinct layout states at widths 0 through 240.
- Ran `cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp`.
  Both reported f614fb790ba5b237632adbb6ab1f8de0055b91ed.
  The R158 native PTY harness passed one, tui_913_hermetic passed 15,
  shipped_tui_e2e passed 63 with two ignored and the ignored goal setup
  deadline test passed separately.
- Ran `cargo clippy --locked -p aster-pager --all-targets --no-deps` and
  `cargo check --locked --workspace --all-targets` with warnings.
  No Clippy diagnostic referenced the five edited Rust files.
  `cargo fmt --all -- --check` and `git diff --check` passed.
- Discarded an early probe that used byte length for the arrow and a
  wheel simulation that bypassed AppView's handle_scroll route. A link
  failed for lack of space. Rebuilt the isolated probe without debug
  symbols. In the final run, scrolling three rows moved the buttons
  from y=7 to 10 and back. Moving 18 rows offscreen cleared all three
  targets. Returning restored all three. Checked On, Auto and Off.
  Verified 42 sequences and 240 embedded positions (65 unique PNGs).
  SHA-256 for aster-tui-review-159-png.html is
  dd1f29d63114529455e493834c50ca349e547d5539fd81471861c913f70283f8.

### Explicitly not claimed

The model checks geometry only. The isolated fixture does not prove
system clipboard delivery, native opening, physical wheel input or a
successful PNG render. At 13 content cells labels touch. Narrow toasts
can end in ellipses. No live DeepSeek without ASTER_CONFIG_FILE,
Windows, Linux, universal state coverage or release is claimed.

## R160 · Workflow run, phase and roster row clicks

Used a temporary test copy exposing views/workflows.rs tests::make_run
to the AgentView fixture. Sent mouse down/up through handle_input at
both ends of each first visible row. Seven sizes from 24×8 to 108×36
passed 42 run detail, pinned phase and child transcript checks.
18×9 shows Resize terminal and has no such targets. Excluded its six
endpoint cases. Verified 24 groups and 96 positions (34 distinct PNGs).
SHA-256 for aster-tui-review-160-png.html is
580c549c7ca090721d89d5c0c855586c5a43b3231160ca29b216f31240f54b8a.

Reviewed both reports on contact sheets and selected originals. Chromium
checked all steps, filter and zoom at 390 and 1480 CSS pixels. Verified
the 94-entry directory via file and HTTP. Both downloaded reports match
served bytes and were opened in Safari.

### Explicitly not claimed

No checks of subsequent rows, live workflow jobs or footer shortcuts
in R160. No product change in this round.

## R161 · Workflows subsequent rows, wheel paging, states, footer fix & stale-clear

- Re-ran the 6-crate `syn` AST scan (`aster-markdown-core`, `aster-markdown`,
  `aster-pager-minimal`, `aster-pager-render`, `aster-pager`, `aster-shell`)
  identifying `46 rect_list`, `203 rect_field`, `36 bare + 6 qualified = 42
  HitArea` (including 6 `crate::app::agent_view::HitArea` fields in
  `views/dashboard/state.rs`), `3 RowActionButton`, `68 mouse fns (56 prod +
  12 test)`, `24 page variants`, `60 control variants`, and `63 Markdown sites`.
- Fixed three real rendering/interaction defects in
  `crates/terminal/crates/codegen/aster-pager/src/views/workflows.rs`:
  (1) omitted dead clickable `enter agent` footer shortcut when the selected
  phase has zero agents (preserving `footer_shortcuts` signature and letting
  80×24 footer collapse cleanly to 1 row);
  (2) rewrote narrow roster row budgeting so `meta` only shows when
  `width >= 10` (`meta_max_w >= 3`), label respects `meta_x - 1`, model renders
  only when `>= 2` columns remain before `meta_x - 1`, and activity only when
  `>= 3` columns remain (eliminating `✓ worker48s` at 32×10 and
  `✓ worker-02  …24s` at 44×16);
  (3) replaced mid-word clipped empty phase text (`No agent` at 24×8) with
  width-appropriate complete strings.
- Fixed stale button hotzones when panes empty or hide: added
  `TasksPane::clear_button_rects()` (`views/tasks_pane.rs`) and
  `QueuePane::clear_action_buttons()` (`views/queue_pane.rs`), called at the
  top of `render` and from `app/agent_view/render.rs` when `tasks_height == 0`
  or `!queue_rendered`.
- Formal verification: TLC 1.7.4 (`WorkflowRosterRow.tla` / `.cfg`) generated
  25,650 states, 12,825 distinct states, 0 errors.
- Isolated R161 probe verified 33 pairs / 66 positions (49 unique PNGs) across
  workflows subsequent rows, `handle_scroll` list/rail/roster paging, 5 run
  states, footer hover+click, and 18×9 stale-resize clearing.
- Offline report: `/Users/roylin/Downloads/aster-tui-review-161-png.html`
  (1,076,814 B, SHA-256
  `d762dda6f88f1be247ad4e1b90dabaabc62088d9e4460ab5cf91fb0fd60119a4`), verified
  in macOS WebKit at 390px (`scrollWidth 373`, 12/12 visible images) and 1480px
  (`scrollWidth 1463`, 12/12 visible images).

## R162 · Full interactive closure, streaming Markdown, CoverageLedger & E2E

- Executed isolated R162 interactive closure probe (`1 passed; 0 failed`)
  covering:
  (1) `TasksPane` (`80×24`, `48×16`, `36×12`): `[↗]`/`[✗]` hover, left/right
  edge clicks, `BlockViewer` modal occlusion, `Esc` close, and empty-state
  ghost-click clearing;
  (2) `QueuePane` (`80×24`, `48×16`, `36×12`): CJK queued prompt hover,
  `[Send now]`/`[edit]`/`[cancel]` left/right edge clicks, `[cancel]` click
  emptying queue and retiring all 3 action targets;
  (3) `FeedbackModalState` (`80×24`, `64×20`, `32×12`, `18×9`): clicking
  painted `Type`/`Task`/`Failure` metadata rows, switching `Write`/`Drafts`
  tabs, and tiny-viewport graceful collapse;
  (4) `AgentView` inline controls: `follow_up_chips` right-edge click
  (`Action::SubmitFollowUp`), `cancel_turn_buttons` 4 choices
  (`Action::CancelTurnChoice`), and `VisibleLink` click occlusion under
  `frame_occluder_rects`;
  (5) streaming tool-call jitter check (`80×24`, `44×16`, `32×12`): constant
  `prompt.y` and non-empty bottom status row across 5 streamed tool blocks;
  (6) streaming Markdown open→closed with CJK, nested quote+task list, aligned
  CJK tables, Rust code block with CJK comments, LaTeX math, horizontal rule,
  and footnote links across 6 widths (`14×9`, `24×8`, `32×12`, `44×16`,
  `80×24`, `140×36`);
  (7) `Dashboard` (`120×36`, `80×24`, `44×16`) + `LocationPicker`: all 6
  qualified `HitArea`s (`new_agent_button_hit`, `open_session_button_hit`,
  `worktree_toggle_hit`, `location_hit`, `upgrade_cta_hit`,
  `LocationPickerState::worktree_hit`), `row_rects`, `row_delete_rects`
  (hovered settled `[✗]`), and `section_rects`.
- Wrote source-aligned denominator ledger in
  `docs/evidence/code/2026-12-19-tui-render-review/CoverageLedger.md`.
- Offline report: `/Users/roylin/Downloads/aster-tui-review-162-png.html`
  (1,881,438 B, 64 cards, 71 unique SHA-256-verified PNGs, SHA-256
  `debec29243083cef6f8e80c2ad2254e0671e36855a745376cdcf64ed2b27020e`) and
  directory `/Users/roylin/Downloads/aster-tui-review-directory-162.html`
  (5,855 B, SHA-256
  `f666981981e4909a1e763efd39d4ee4541dd3dd5de7f0abd9e8605b120e63d7b`), both
  visually inspected in macOS WebKit at 390px (`scrollWidth 373`, 79/79 images)
  and 1480px (`scrollWidth 1463` / `1480`, 79/79 images) with zero horizontal
  overflow.
- Verification on macOS arm64, Rust `1.97.1`, `CARGO_INCREMENTAL=0`:
  - `cargo test --locked -p aster-pager --lib -- views::workflows:: workflows_overlay tasks_pane_layout_tests queue_pane_width_tests`: 42 passed, 0 failed.
  - `cargo test --locked -p aster-markdown --lib`: 547 passed, 0 failed.
  - `cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp`: paired `BUILD_ID` match (`aster-cli-pair-v1:b863d82591866afa868e16061afb578919b78120:aarch64-apple-darwin`).
  - `cargo clippy --locked -p aster-pager -p aster-core -p aster-acp -p aster-effect --all-targets --no-deps`: passed (0 new diagnostics on modified lines).
  - `cargo check --locked --workspace --all-targets`: passed.
  - `tui_mouse_scroll_recovery_e2e`: 1 passed, 0 failed (9.19s).
  - `tui_913_hermetic`: 15 passed, 0 failed (19.62s).
  - `shipped_tui_e2e`: 63 passed, 0 failed, 2 ignored (216.85s); `--ignored goal_setup_deadline_returns_control_and_preserves_the_goal`: 1 passed, 0 failed (124.40s).

### Explicitly not claimed

- `AgentView::hit_credits` and `AgentView::hit_subagent_close` are never
  written by any renderer in source and are excluded as dead/unpainted rather
  than falsely marked clicked.
- Visual PNGs are rasterized directly from the real ratatui `Buffer` cell grid;
  native GPU terminal emulator rendering (Kitty/iTerm2/WezTerm), Windows/Linux
  interactive terminal runtime, and live LLM calls without `ASTER_CONFIG_FILE`
  are not claimed by local macOS checks.
