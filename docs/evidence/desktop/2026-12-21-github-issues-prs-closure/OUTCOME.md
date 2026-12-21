# GitHub Open Issues (#394–#403) & Open PRs (#380, #323, #367, #297, #233) Closure

## Result

All 15 open items in `aster-ai-lab/aster` (10 open issues + 5 open PRs) plus the linked submodule PR `aster-ai-lab/studio#24` have been analyzed, implemented/ported/dispositioned, verified with unit tests, end-to-end tests, and exhaustive TLA+ formal verification (TLC 1.7.4 + planted-mutant non-vacuity checks), and pushed to `main`.

- `aster-ai-lab/desktop` (`apps/desktop` `main`): `e434e04c4380f3674020e032820f3bac055daecf`
- `aster-ai-lab/studio` (`apps/studio` `main`, PR #24 merged + lockfile synced): `4972a2260f6bdcb771cc28e1d1c1a484e5982198`
- `aster-ai-lab/aster` (`main`, `#394`–`#401` + PRs): `c71d2448a11c0add9b07669f93272ec230c83f98`
- `aster-ai-lab/aster` (`main`, `#402`–`#403`): `dd1b98981187015c162b4d9a9444e15735b0ef94`

## Summary of Changes

### Open Issues (10/10 Resolved)

- **#394** (`apps/desktop` `e434e04` + Core/ACP baseline `e5d2372d5`/`fb300fa28`): Added configurable confirmation wait timeout (`settings.confirmationTimeoutSecs`, default 1800s / 30m; presets 30m, 1h, 4h, 8h, Never expire, Custom minutes) in `SettingsView.tsx` across all 8 locales; propagated via `_meta["aster/confirmationTimeoutSecs"]` on `session/new`, `session/load`, `session/resume`, `session/fork`, `session/prompt` and live `aster/session/confirmation_timeout` RPC; rendered live 1s countdown badge (`[data-confirmation-countdown]`) on pending confirmation cards; handled `_meta["aster/confirmationTimedOut"]` notifications in `aster-agent-acp` (`wire.rs` + `session.rs`) to expire pending items fail-closed and render an explicit timed-out banner card with a one-click `Continue` recovery button.
- **#395** (`crates/code/core` + `crates/code/acp`): Added `"batch"` to `policy_for_posture("auto")` so `batch` containers do not repeatedly prompt under Auto mode while every nested tool call remains individually governed by `ToolSafetyGate`; added session-scoped `session_allowed_tools` (`SessionPermissions`) and offered `allow-always` (`Yes, and always allow \`<tool>\` in this session`) for repeatable workspace tools (`batch`, `write`, `edit`, `patch`, `office_file`) under `ExecutionBoundary::Other`, cleared on switching to `Plan` posture, while escalated host/network `bash` continues to ask per call without `allow-always`.
- **#396** (`apps/desktop` `e434e04`): Passed `_meta.asterHost.officeTools = true` from `aster-agent-acp` (`apply_aster_session_meta`) on `session/new`, `session/load`, `session/resume`, and `session/fork` for `aster` sessions so built-in `office_file` / `office_read` tools register instead of degrading to hand-written OOXML.
- **#397** (`apps/desktop` `e434e04`): Refactored `Timeline.tsx` work summary via `summarizeWorkTools()` (`workSummary.ts`) to exclude `status === "failed"` tool calls from read/search/edit success counts, deduplicate successful `read` calls by normalized file path, and display successful `search` calls separately (`group.searchedOne` / `group.searched` across all 8 locales).
- **#398** (`apps/desktop` `e434e04`): Added `shouldPreventBareBackspace()` guard in `Shell.tsx` preventing bare `Backspace` outside editable inputs (`input`, `textarea`, `select`, `contenteditable`) from triggering WKWebView/browser history-back navigation while preserving typing deletion, `Alt+←` (`navBack`), and mouse buttons 3/4.
- **#399** (`apps/desktop` `e434e04`): Parsed ACP `_meta.question` (`hasChoices`, `allowFreeText`) in `aster-agent-acp/src/interaction.rs` into `Interaction::QuestionPermission` + `RequestBody::Questions`; hid synthetic `"Answer in text"` placeholder choices when `hasChoices == false`; auto-focused the free-text input in `Items.tsx`; replied with `{ outcome: { outcome: "cancelled" }, _meta: { followup_message: ... } }` for free-text answers and `{ outcome: { outcome: "selected", optionId } }` for real choices; never auto-approved in `auto`/`yolo` modes.
- **#400** (`crates/code/core/src/commands.rs` + `apps/desktop` `Composer.tsx`): Updated `CommandRegistry::dispatch` to match registered commands first and return `None` when an unregistered `/...` token contains `/` (e.g. `/opt/homebrew/bin/python3: ...`, `/tmp/demo.py ...`) so messages starting with absolute paths reach the model; tightened Composer `findTrigger` to `/^\/([^\s/]*)$/`.
- **#401** (`apps/desktop` `e434e04`): Changed `Settings::default().close_to_tray` to `cfg!(target_os = "macos")` (preserving existing explicit `settings.json` values); added deadlock-free leaf-mutex `Core::active_task_counts()` + `active_tasks_watch()`; added live running/awaiting task status item and tooltip to the tray menu (localized across all 8 languages); added a 3-button native `Quit` guard (`Continue in background` / `Quit and stop tasks` / `Cancel`) on `RunEvent::ExitRequested` whenever running or awaiting tasks > 0.
- **#402** (`crates/code/core`): Added distinct `BackgroundDisposition::Signalled` (`"signalled"`) so a background process that returns cleanly from the native adapter with signal-termination sentinel `exit_code == -1`, complete output capture accounting, and complete workspace observation settles honestly (`status = "terminated by signal"`, `exit_code = None`, `settlement_basis = ProcessSettlementBasis::ExecutionReturned`, `process_settled = true`) without claiming `"completed"` or triggering a global `tool_effect_unresolved` lockout; corrupt negative codes (`< -1`), missing output capture accounting, incomplete workspace observation, and genuine execution/sandbox loss (`Err`) still fail closed as `Unknown`/`Failed` + `ProcessSettlementBasis::Unproven`. Also added `InMemorySubagentTaskTracker::resolve_for_parent()` (`TaskResolution::{Found, Ambiguous, NotFound}`) so `kill_task` / `get_task_output` resolve exact `task_id` or unique session-scoped task name (preferring a unique `Running` match and refusing ambiguous or cross-session names) rather than forcing agents into `pkill -f` fallbacks.
- **#403** (`crates/code/core`): Added host-authoritative scoped `transient_artifacts` (`Vec<String>`) to `VerificationContractV1` and ACL `verification_contract` blocks (`validate_transient_artifact_pattern`, `transient_artifact_matches`, `transient_overlaps_cover`), strictly rejecting workspace-wide wildcards (`*`, `**`, `*.png`), traversal/absolute paths, and any single-contract or cross-contract overlap between `transient_artifacts` and `covers`. Updated `host_report_for_verification_contract()` and Completion Gate `evaluate_with_policy()` (`ledger_deliverable_paths`) so declared temporary diagnostic files (e.g., `vnc/t*.png`, `scratch/**`) never block contract binding or completion while real deliverables and uncovered paths remain fail-closed.

### Open PRs (5/5 Resolved)

- **PR #380** (`fix(core): continue web search when Studio wiki returns no hits`): Applied cleanly onto `main` (`web_search.rs`, `web_search/tests.rs`, `docs/evidence/code/2026-12-16-studio-wiki-search/OUTCOME.md`) and verified.
- **PR #323** (`Add workspace evidence verification to output_check`): Rebased/ported cleanly onto `main` (preserving `output_check_model_parameters()`), including `Check::SourceLines`, structured-output directive, regression tests, and `docs/evidence/code/2026-11-25-source-line-output-check/OUTCOME.md`.
- **PR #367** (`fix(studio): keep Linux system title bar`): Merged linked `aster-ai-lab/studio#24` (`fb9d2e8c6`), bumped `apps/studio` gitlink, and landed `docs/evidence/studio/2026-12-03-linux-system-titlebar/OUTCOME.md`.
- **PR #297** (Draft, `fix(ui): refine shared controls and motion`): Superseded/obsolete per maintainer review (`PopupHighlight` ResizeObserver and `studio#3` already landed on `main`); closed with explanation.
- **PR #233** (Draft, `fix(tui-permissions): share Core policy and repair terminal execution flows`): Superseded/obsolete per maintainer review (Core/ACP/CLI permission architecture already landed on `main` and extended by #395); closed with explanation.

## Verification

Host: macOS (`Darwin`, `arm64`), `rustc 1.97.1`, Node/pnpm/Vitest 5.1.2, Chromium (`agent-browser`), TLC 1.7.4 (`target/aster-formal-tools/temurin/Contents/Home/bin/java` + `tla2tools-1.7.4.jar`).

### Core & ACP (Parent Repo)

- `cargo test --locked -p aster-core --lib tools::builtin::web_search::tests::saved_notes -- --test-threads=1`: **3 passed, 0 failed** (PR #380)
- `cargo test --locked -p aster-core --lib agent_api::command_runtime::owned_command_tests::absolute_paths_are_not_slash_commands`: **1 passed, 0 failed** (#400)
- `cargo test --locked -p aster-core --lib permissions::posture_tests`: **passed, 0 failed** (#395)
- `cargo test --locked -p aster-acp --lib output_check`: **passed, 0 failed** (PR #323)
- `cargo test --locked -p aster-acp --lib agent::structured_output_tests`: **passed, 0 failed** (PR #323)
- `cargo test --locked -p aster-acp --lib agent::permission_ask::execution_boundary_tests`: **8 passed, 0 failed** (#395, #394)
- `cargo test --locked -p aster-acp --lib confirmation_timeout_host_method_updates_acp_and_core_policy_and_emits_expiry_update`: **1 passed, 0 failed** (#394)
- `cargo test --locked -p aster-acp --lib followup_message`: **1 passed, 0 failed** (#399)
- `cargo test --locked -p aster-core --lib tools::builtin::background::tests`: **34 passed, 0 failed** (#402)
- `cargo test --locked -p aster-core --lib tools::builtin::background::timeout_formal_verification`: **2 passed, 0 failed** (#402)
- `cargo test --locked -p aster-core --lib tools::builtin::task_control::tests`: **7 passed, 0 failed** (#402)
- `cargo test --locked -p aster-core --lib subagent_task_tracker::tests`: **18 passed, 0 failed** (#402)
- `cargo test --locked -p aster-core --lib fact_control::receipts::tests`: **136 passed, 0 failed** (#402)
- `cargo test --locked -p aster-core --lib verification::tests`: **61 passed, 0 failed** (#403)
- `cargo test --locked -p aster-core --lib config::verification_contract::tests`: **6 passed, 0 failed** (#403)
- `cargo test --locked -p aster-core --lib harness_loop::tests`: **45 passed, 0 failed** (#403)
- `cargo test --locked -p aster-acp --lib agent::engineering_tests`: **5 passed, 0 failed, 1 ignored** (#402, #403)
- `cargo test --locked -p aster-acp --lib agent::session_setup_tests`: **25 passed, 0 failed** (#402, #403)
- `cargo test --locked -p aster-acp --lib agent::tests::only_a_learnable_bash_command_offers_allow_always_and_only_it_learns`: **1 passed, 0 failed** (#395 CI regression fix)
- `cargo test --locked -p aster-acp --test shipped_tui_e2e shipped_tui_permission_ -- --test-threads=1`: **2 passed, 0 failed** (`shipped_tui_permission_reject_and_cancel_skip_the_side_effect` + `shipped_tui_permission_timeout_evicts_prompt_and_explains_cause`, real PTY E2E)
- `cargo test --locked -p aster-acp --test approval_rules_stdio -- --test-threads=1`: **2 passed, 0 failed**
- `apps/studio`: `pnpm install --frozen-lockfile`, `ASTER_TENANT_SLUG=aster STUDIO_RENDERER_DIST=.studio-package pnpm exec rsbuild build`, Studio launcher contracts, Studio perf/layout contracts (**9 test files, 183 passed**), motion contract (**56 CSS files, OK**), `python3 scripts/studio_land_guard.py check` (**clean**), `python3 tests/release_governance.py` (**20 tests OK**).
- `cargo fmt --check -p aster-core` and `cargo clippy --locked -p aster-core --all-targets --no-deps`: passed with 0 errors and 0 warnings in all `#402`/`#403` touched files.

### Aster Desktop (`apps/desktop`)

- `cargo test --locked -p aster-proto`: **195 passed, 0 failed** (including `settings_defaults_preserve_close_to_tray_and_confirmation_timeout` and TypeScript binding exports)
- `cargo test --locked -p aster-agent-acp`: **23 unit tests passed + full `tests/fake_acp.rs` integration suites passed** (including `aster_hitl_question_and_timeout_end_to_end`, `aster_session_meta_enables_office_tools_and_confirmation_timeout_only_for_aster`, `free_text_only_question_hides_placeholder_choice_and_replies_with_followup_meta`, `choice_and_free_text_question_routes_selected_choice_or_typed_followup`)
- `cargo test --locked -p aster-core --lib`: **173 passed, 0 failed, 1 ignored**
- `cargo test --locked -p aster-desktop --lib`: **19 passed, 0 failed, 2 ignored** (including `tray_status_and_quit_guard_cover_running_and_awaiting_tasks`)
- `cargo fmt --all -- --check` and `cargo clippy --locked -p aster-agent-acp -p aster-desktop --all-targets --no-deps`: **0 warnings, 0 errors**
- `pnpm --dir apps/desktop/apps/web run check:i18n`: **1441 keys across all 8 locales** (`en, de, es, fr, ja, ko, zh-Hant, zh`)
- `pnpm --dir apps/desktop/apps/web exec tsc --noEmit`: **0 errors**
- `pnpm --dir apps/desktop/apps/web exec vitest run`: **29 test files, 184 tests passed** (including `workSummary.test.ts` + `slashCommand.test.ts` + `workspaceTabs.test.ts` 17,877 reachable states)
- `pnpm --dir apps/desktop/apps/web run build`: **built cleanly in 1.83s**

### Real Headless Chromium E2E (`vite preview` + `agent-browser`)

- `#394`: Live countdown badge rendered (`剩余 21:39`) on awaiting-confirmation thread; Settings -> General renders `等待用户确认的超时时间 / Confirmation wait timeout`.
- `#398`: Pressing real keyboard `Backspace` outside inputs kept route on `/t/devin%3Alovely-quartz-4821?mock=1` (`STILL_ON_THREAD=true`); pressing `Backspace` inside composer deleted `"abc"` -> `"ab"`; pressing `Alt+ArrowLeft` navigated back cleanly.
- `#399`: Question thread rendered real choices and free-text input (`HAS_QUESTION_FREE_TEXT_INPUT=true`).
- `#400`: Typing `/opt/homebrew/bin/python3: can't open file '/tmp/demo.py'` in Composer opened `0` slash-command popups (`SLASH_POPUP_COUNT=0`).

### Formal Verification (TLA+ / TLC 1.7.4)

| Specification | States Generated | Distinct States | Graph Depth | Invariants / Liveness | Planted Mutant Check |
|---|---:|---:|---:|---|---|
| `ConfirmationTimeoutLifecycle.tla` | 8,394 | 2,031 | 11 | 0 errors (4 temporal branches) | Verified previously |
| `specs/tla/DesktopConfirmationTimeout.tla` (#394) | 97 | 32 | 8 | 0 errors + `FinitePendingEventuallySettles` | Caught `NoExecutionAfterTimeout` |
| `specs/tla/DesktopQuestionProtocol.tla` (#399) | 123 | 33 | 4 | 0 errors (4 safety invariants) | Caught `NoPlaceholderSelectedWhenNoChoices` |
| `specs/tla/DesktopBackgroundQuit.tla` (#401) | 441 | 120 | 11 | 0 errors (3 safety invariants) | Caught `NoUnpromptedQuitWithActiveTasks` |
| `specs/tla/BatchPermissionGovernance.tla` (#395) | 358 | 56 | 5 | 0 errors (4 safety invariants) | Caught `EscalatedBashAlwaysAsksInDefaultAndAuto` |
| `specs/tla/BackgroundSignalledSettlement.tla` (#402) | 36 | 20 | 2 | 0 errors (5 safety invariants) | Caught `HealthySignalledNeverGlobalLocks` & `SandboxLossOrMissingEvidenceAlwaysFailsClosed` |
| `specs/tla/CompletionGateTransientArtifacts.tla` (#403) | 124 | 64 | 4 | 0 errors (4 safety invariants) | Caught `OverlapNeverAdmitted` & `UnverifiedDeliverableNeverAllowed` |

## Explicitly not claimed

- `aster-studio` (`apps/studio`) native macOS compilation was blocked on this host by `crates/capture/build.rs` requiring the macOS 26 SDK (`SwiftUIMacros`); `aster-ai-lab/studio#24` retains its Linux Kylin Flatpak X11 build and runtime verification recorded in `docs/evidence/studio/2026-12-03-linux-system-titlebar/OUTCOME.md`.
- No Windows or Linux native runtime execution of the Tauri quit dialog (`tauri-plugin-dialog`) is claimed on this macOS host; Windows/Linux API compatibility was verified via `tauri-plugin-dialog 2.8.4` (`MessageDialogButtons::YesNoCancelCustom`) and cross-platform unit tests on the pure decision logic.
- No live third-party LLM API calls were run for these deterministic protocol/UI/policy fixes; end-to-end verification used real `aster-acp` protocol tests, real `fake_acp` stdio JSON-RPC suites, real Vite production build + headless Chromium (`agent-browser`), and exhaustive TLC 1.7.4 model checking.
