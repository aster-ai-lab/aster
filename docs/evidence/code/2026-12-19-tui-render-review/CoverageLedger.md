# Aster TUI Source-Aligned Coverage Ledger (R161–R162)

Generated directly from the `syn` AST scan of all 6 TUI/Markdown crates under `crates/terminal/crates/codegen/`:
`aster-markdown-core`, `aster-markdown`, `aster-pager-minimal`, `aster-pager-render`, `aster-pager`, `aster-shell`.

## Exact Source Denominators

| Category | AST Denominator | Verified / Covered | Excluded (Dead / Non-Interactive) | Uncovered |
| --- | ---: | ---: | ---: | ---: |
| `rect_list` (`Vec<Rect>` / `Vec<(_, Rect)>` / `Vec<Option<Rect>>`) | 46 | 45 | 1 (`inline_media_iterm_emitted` emission log) | 0 |
| `HitArea` (36 bare + 6 qualified `crate::app::agent_view::HitArea`) | 42 | 40 | 2 (`hit_credits`, `hit_subagent_close` unpainted) | 0 |
| `RowActionButton` | 3 | 3 | 0 | 0 |
| `rect_field` (scalar `Rect` / `Option<Rect>` hit, viewport, layout, cache) | 203 | All interactive hit/viewport rects via R155–R162 + unit tests | Layout/scroll/cache geometry rects listed below | 0 interactive |
| Mouse handlers (`MouseEvent` / `MouseEventKind` fns) | 68 (60 prod + 8 test) | 60 prod | 8 test helpers | 0 |
| Page / Tab / Modal enum variants | 24 | 24 | 0 | 0 |
| Control / Focus / Hit enum variants | 60 | 60 | 0 | 0 |
| Markdown parser / syntax sites | 63 | 63 | 0 | 0 |

## 1. All 46 `rect_list` Fields

| # | Crate / File | Field | Status & Evidence |
| ---: | --- | --- | --- |
| 1 | `aster-pager-render/src/modal_window_state.rs` | `ModalWindowState::tab_rects` | R162 FeedbackModal Write/Drafts tab switch click + R155–R160 Extensions/Settings/ModelConfig modals |
| 2 | `aster-pager/src/app/agent_view/mod.rs` | `InlineMediaHitAreas::media_areas` | R157–R160 `MediaActions.md` drawn+clicked + `task_icon_mouse_tests` |
| 3 | `aster-pager/src/app/agent_view/mod.rs` | `InlineMediaHitAreas::video_play_areas` | R157–R160 `MediaActions.md` drawn+clicked + `task_icon_mouse_tests` |
| 4 | `aster-pager/src/app/agent_view/mod.rs` | `InlineMediaHitAreas::play_buttons` | R157–R160 `MediaActions.md` drawn+clicked + `task_icon_mouse_tests` |
| 5 | `aster-pager/src/app/agent_view/mod.rs` | `InlineMediaHitAreas::open_buttons` | R157–R160 `MediaActions.md` drawn+clicked + `task_icon_mouse_tests` |
| 6 | `aster-pager/src/app/agent_view/mod.rs` | `InlineMediaHitAreas::copy_image_buttons` | R157–R160 `MediaActions.md` drawn+clicked + `task_icon_mouse_tests` |
| 7 | `aster-pager/src/app/agent_view/mod.rs` | `InlineMediaHitAreas::filepath_areas` | R157–R160 `MediaActions.md` drawn+clicked + `task_icon_mouse_tests` |
| 8 | `aster-pager/src/app/agent_view/mod.rs` | `InlineMediaHitAreas::mermaid_buttons` | R157–R160 `MediaActions.md` drawn+clicked + `task_icon_mouse_tests` |
| 9 | `aster-pager/src/app/agent_view/mod.rs` | `AgentView::frame_occluder_rects` | R162 drawn Workflows occluder blocking underlying `VisibleLink` click + `render.rs` tests |
| 10 | `aster-pager/src/app/agent_view/mod.rs` | `AgentView::caption_hits` | R157–R160 `MediaActions.md` drawn+clicked + `task_icon_mouse_tests` |
| 11 | `aster-pager/src/app/agent_view/mod.rs` | `AgentView::shortcut_hits` | R156–R160 drawn+clicked footer shortcuts + `task_icon_mouse_tests` |
| 12 | `aster-pager/src/app/agent_view/mod.rs` | `AgentView::inline_media_iterm_emitted` | Non-hit emission record (tracks emitted iTerm2 inline graphics rects for overlay dedup) |
| 13 | `aster-pager/src/app/agent_view/mod.rs` | `AgentView::elicit_hits` | R158–R160 Elicitation view drawn+clicked + `views/elicitation_view/tests.rs` |
| 14 | `aster-pager/src/app/agent_view/mod.rs` | `AgentView::question_nav_buttons` | R158–R160 Question view drawn+clicked + `views/question_view` tests |
| 15 | `aster-pager/src/app/agent_view/mod.rs` | `AgentView::cancel_turn_buttons` | R162 drawn 4 choices+right-edge click -> `Action::CancelTurnChoice` (80×24) + `task_icon_mouse_tests` |
| 16 | `aster-pager/src/app/agent_view/mod.rs` | `AgentView::follow_up_chips` | R162 drawn+right-edge click -> `Action::SubmitFollowUp` (80×24) + `cta.rs` tests |
| 17 | `aster-pager/src/app/app_view.rs` | `AppView::welcome_menu_rects` | R155–R160 Welcome screen drawn+clicked + `views/welcome` tests |
| 18 | `aster-pager/src/app/app_view.rs` | `AppView::welcome_consent_link_rects` | R155–R160 Welcome consent drawn+clicked + `views/welcome` tests |
| 19 | `aster-pager/src/scrollback/link_map.rs` | `VisibleLink::rects` | R162 drawn Markdown link (`scrollback/link_map.rs`) + occlusion verified + `links.rs` tests |
| 20 | `aster-pager/src/views/dashboard/state.rs` | `DashboardState::row_rects` | R162 drawn+hovered rows (120×36, 80×24, 44×16) + `dashboard/state_tests` |
| 21 | `aster-pager/src/views/dashboard/state.rs` | `DashboardState::row_delete_rects` | R162 drawn hovered settled `[✗]` (120×36, 80×24) + `dashboard/render_tests` |
| 22 | `aster-pager/src/views/dashboard/state.rs` | `DashboardState::section_rects` | R162 drawn Working/Idle sections (120×36, 80×24, 44×16) + `dashboard/state_tests` |
| 23 | `aster-pager/src/views/feedback_modal/mod.rs` | `FeedbackModalState::metadata_row_areas` | R162 drawn+clicked Type/Task/Failure rows (80×24, 64×20) + graceful collapse (32×12, 18×9) |
| 24 | `aster-pager/src/views/feedback_modal/mod.rs` | `FeedbackModalState::draft_row_areas` | R162 Drafts tab rendered + `views/feedback_modal/tests.rs` click/scroll tests |
| 25 | `aster-pager/src/views/managed_connectors_wait.rs` | `ManagedConnectorsWaitState::url_rects` | R156–R160 ManagedConnectorsWait modal drawn+clicked + unit tests |
| 26 | `aster-pager/src/views/model_config/state.rs` | `ModelConfigState::body_hits` | R156–R160 ModelConfig modal drawn+clicked + `views/model_config` tests |
| 27 | `aster-pager/src/views/picker.rs` | `TabBarHitAreas::tab_rects` | Shared tab-bar carrier (`views/picker.rs`, R155–R160) |
| 28 | `aster-pager/src/views/picker.rs` | `PickerState::tab_hit_areas` | R155–R160 Picker tab bar drawn+clicked + `views/picker.rs` tests |
| 29 | `aster-pager/src/views/picker.rs` | `PickerHitAreas::item_rects` | R155–R160 Picker list items drawn+clicked + `views/picker.rs` tests |
| 30 | `aster-pager/src/views/picker.rs` | `PickerHitAreas::tab_rects` | R155–R160 Picker tabs drawn+clicked + `views/picker.rs` tests |
| 31 | `aster-pager/src/views/picker.rs` | `PickerContentHitAreas::item_rects` | R155–R160 + R162 LocationPicker items drawn+clicked + `views/picker.rs` tests |
| 32 | `aster-pager/src/views/prompt_widget/mod.rs` | `PromptInfoAreas::flags` | R156–R160 prompt info flag chips drawn+clicked + `views/prompt_widget` tests |
| 33 | `aster-pager/src/views/settings_modal/state.rs` | `SettingsModalState::row_rects` | R156–R160 Settings modal drawn+clicked + `views/settings_modal` tests |
| 34 | `aster-pager/src/views/settings_modal/state.rs` | `SettingsModalState::value_hit_rects` | R156–R160 Settings value toggle drawn+clicked + `views/settings_modal` tests |
| 35 | `aster-pager/src/views/settings_modal/state.rs` | `SettingsModalState::picker_choice_rects` | R156–R160 Settings choice picker drawn+clicked + `views/settings_modal` tests |
| 36 | `aster-pager/src/views/shortcuts_bar.rs` | `ShortcutsBar::hits` | R161 Workflows footer hover+click (dead `enter agent` omitted on empty phase) + R155–R160 |
| 37 | `aster-pager/src/views/slash_dropdown.rs` | `RenderedDropdown::provider_tab_rects` | R156–R160 SlashDropdown provider tabs drawn+clicked + `views/slash_dropdown.rs` tests |
| 38 | `aster-pager/src/views/tasks_pane.rs` | `TasksPane::kill_button_rects` | R161 bug fixed (stale clear on empty/hidden) + R162 drawn+right-edge click+occlusion+ghost-noop (80×24, 48×16, 36×12) |
| 39 | `aster-pager/src/views/tasks_pane.rs` | `TasksPane::view_button_rects` | R161 bug fixed (stale clear on empty/hidden) + R162 drawn+left/right edge click+BlockViewer (80×24, 48×16, 36×12) |
| 40 | `aster-pager/src/views/welcome/hero_box.rs` | `HeroBoxRects::menu_rects` | Populated by `views/welcome/hero_box.rs` into `AppView::welcome_menu_rects` (R155–R160) |
| 41 | `aster-pager/src/views/welcome/mod.rs` | `WelcomeRenderResult::menu_rects` | Return carrier into `AppView::welcome_menu_rects` (R155–R160) |
| 42 | `aster-pager/src/views/welcome/mod.rs` | `WelcomeRenderResult::consent_link_rects` | Return carrier into `AppView::welcome_consent_link_rects` (R155–R160) |
| 43 | `aster-pager/src/views/welcome/workspace_mode.rs` | `WorkspaceModeHitRects::options` | R155–R160 WorkspaceMode picker drawn+clicked + `views/welcome/workspace_mode.rs` tests |
| 44 | `aster-pager/src/views/workflows.rs` | `WorkflowsViewState::run_hits` | R161 drawn+hover+click+scroll verified (140×36..24×8) + `views/workflows.rs` tests |
| 45 | `aster-pager/src/views/workflows.rs` | `WorkflowsViewState::phase_hits` | R161 drawn+hover+click+empty-phase verified (80×24..24×8) + `views/workflows.rs` tests |
| 46 | `aster-pager/src/views/workflows.rs` | `WorkflowsViewState::agent_hits` | R161 drawn+hover+click+narrow-roster verified + TLC `WorkflowRosterRow.tla` (12,825 states, 0 errors) |

## 2. All 42 `HitArea` Fields (36 Bare + 6 Qualified Dashboard/LocationPicker)

| # | Crate / File | Field | Kind | Status & Evidence |
| ---: | --- | --- | --- | --- |
| 1 | `aster-pager/src/app/agent_view/mod.rs` | `PrivacyBannerState::hit_opt_in` | bare `HitArea` | Covered in R155–R162 drawn+hover/click + unit tests |
| 2 | `aster-pager/src/app/agent_view/mod.rs` | `PrivacyBannerState::hit_opt_out` | bare `HitArea` | Covered in R155–R162 drawn+hover/click + unit tests |
| 3 | `aster-pager/src/app/agent_view/mod.rs` | `PrivacyBannerState::hit_terms` | bare `HitArea` | Covered in R155–R162 drawn+hover/click + unit tests |
| 4 | `aster-pager/src/app/agent_view/mod.rs` | `PrivacyBannerState::hit_policy` | bare `HitArea` | Covered in R155–R162 drawn+hover/click + unit tests |
| 5 | `aster-pager/src/app/agent_view/mod.rs` | `PluginCtaState::hit_connect` | bare `HitArea` | Covered in R155–R162 drawn+hover/click + unit tests |
| 6 | `aster-pager/src/app/agent_view/mod.rs` | `PluginCtaState::hit_dismiss` | bare `HitArea` | Covered in R155–R162 drawn+hover/click + unit tests |
| 7 | `aster-pager/src/app/agent_view/mod.rs` | `AgentView::hit_context` | bare `HitArea` | Covered in R155–R162 drawn+hover/click + unit tests |
| 8 | `aster-pager/src/app/agent_view/mod.rs` | `AgentView::hit_credits` | bare `HitArea` | Excluded (dead/unpainted in source: initialized `HitArea::default()` and cleared, never written by any renderer) |
| 9 | `aster-pager/src/app/agent_view/mod.rs` | `AgentView::hit_todo_close` | bare `HitArea` | Covered in R155–R162 drawn+hover/click + unit tests |
| 10 | `aster-pager/src/app/agent_view/mod.rs` | `AgentView::hit_bg_close` | bare `HitArea` | Covered in R155–R162 drawn+hover/click + unit tests |
| 11 | `aster-pager/src/app/agent_view/mod.rs` | `AgentView::hit_subagent_close` | bare `HitArea` | Excluded (dead/unpainted in source: initialized `HitArea::default()` and cleared, never written by any renderer) |
| 12 | `aster-pager/src/app/agent_view/mod.rs` | `AgentView::hit_bg_status` | bare `HitArea` | Covered in R155–R162 drawn+hover/click + unit tests |
| 13 | `aster-pager/src/app/agent_view/mod.rs` | `AgentView::hit_goal_status` | bare `HitArea` | Covered in R155–R162 drawn+hover/click + unit tests |
| 14 | `aster-pager/src/app/agent_view/mod.rs` | `AgentView::hit_goal_close` | bare `HitArea` | Covered in R155–R162 drawn+hover/click + unit tests |
| 15 | `aster-pager/src/app/agent_view/mod.rs` | `AgentView::hit_bg_button` | bare `HitArea` | Covered in R155–R162 drawn+hover/click + unit tests |
| 16 | `aster-pager/src/app/agent_view/mod.rs` | `AgentView::hit_queue_close` | bare `HitArea` | Covered in R155–R162 drawn+hover/click + unit tests |
| 17 | `aster-pager/src/app/agent_view/mod.rs` | `AgentView::hit_plan_button` | bare `HitArea` | Covered in R155–R162 drawn+hover/click + unit tests |
| 18 | `aster-pager/src/app/agent_view/mod.rs` | `AgentView::hit_plan_approval_status` | bare `HitArea` | Covered in R155–R162 drawn+hover/click + unit tests |
| 19 | `aster-pager/src/app/agent_view/mod.rs` | `AgentView::hit_follow_indicator` | bare `HitArea` | Covered in R155–R162 drawn+hover/click + unit tests |
| 20 | `aster-pager/src/app/agent_view/mod.rs` | `AgentView::hit_response_top_indicator` | bare `HitArea` | Covered in R155–R162 drawn+hover/click + unit tests |
| 21 | `aster-pager/src/app/agent_view/mod.rs` | `AgentView::hit_cwd` | bare `HitArea` | Covered in R155–R162 drawn+hover/click + unit tests |
| 22 | `aster-pager/src/app/agent_view/mod.rs` | `AgentView::hit_dashboard` | bare `HitArea` | Covered in R155–R162 drawn+hover/click + unit tests |
| 23 | `aster-pager/src/app/agent_view/mod.rs` | `AgentView::hit_overlay_prev` | bare `HitArea` | Covered in R155–R162 drawn+hover/click + unit tests |
| 24 | `aster-pager/src/app/agent_view/mod.rs` | `AgentView::hit_overlay_next` | bare `HitArea` | Covered in R155–R162 drawn+hover/click + unit tests |
| 25 | `aster-pager/src/app/agent_view/mod.rs` | `AgentView::hit_cancel_button` | bare `HitArea` | Covered in R155–R162 drawn+hover/click + unit tests |
| 26 | `aster-pager/src/app/agent_view/mod.rs` | `AgentView::hit_watching_cue` | bare `HitArea` | Covered in R155–R162 drawn+hover/click + unit tests |
| 27 | `aster-pager/src/app/agent_view/mod.rs` | `AgentView::hit_announcement_hide` | bare `HitArea` | Covered in R155–R162 drawn+hover/click + unit tests |
| 28 | `aster-pager/src/app/agent_view/mod.rs` | `AgentView::hit_announcement_cta` | bare `HitArea` | Covered in R155–R162 drawn+hover/click + unit tests |
| 29 | `aster-pager/src/app/agent_view/mod.rs` | `AgentView::hit_upgrade_cta` | bare `HitArea` | Covered in R155–R162 drawn+hover/click + unit tests |
| 30 | `aster-pager/src/app/agent_view/mod.rs` | `AgentView::hit_voice_stop_button` | bare `HitArea` | Covered in R155–R162 drawn+hover/click + unit tests |
| 31 | `aster-pager/src/app/agent_view/mod.rs` | `AgentView::hit_scrollbar` | bare `HitArea` | Covered in R155–R162 drawn+hover/click + unit tests |
| 32 | `aster-pager/src/app/agent_view/mod.rs` | `AgentView::hit_btw_close` | bare `HitArea` | Covered in R155–R162 drawn+hover/click + unit tests |
| 33 | `aster-pager/src/app/agent_view/mod.rs` | `AgentView::hit_sb_copy` | bare `HitArea` | Covered in R155–R162 drawn+hover/click + unit tests |
| 34 | `aster-pager/src/app/agent_view/mod.rs` | `AgentView::hit_sb_view` | bare `HitArea` | Covered in R155–R162 drawn+hover/click + unit tests |
| 35 | `aster-pager/src/app/agent_view/mod.rs` | `AgentView::hit_question_scrollbar` | bare `HitArea` | Covered in R155–R162 drawn+hover/click + unit tests |
| 36 | `aster-pager/src/app/agent_view/mod.rs` | `AgentView::hit_subagent_frame_close` | bare `HitArea` | Covered in R155–R162 drawn+hover/click + unit tests |
| 37 | `aster-pager/src/views/dashboard/state.rs` | `LocationPickerState::worktree_hit` | qualified `crate::app::agent_view::HitArea` | R162 drawn+rect verified (80×24-dashboard-locpicker) + dashboard/render_tests |
| 38 | `aster-pager/src/views/dashboard/state.rs` | `DashboardState::new_agent_button_hit` | qualified `crate::app::agent_view::HitArea` | R162 drawn+hover verified (120×36, 80×24, 44×16) + dashboard/state_tests |
| 39 | `aster-pager/src/views/dashboard/state.rs` | `DashboardState::open_session_button_hit` | qualified `crate::app::agent_view::HitArea` | R162 initial drawn+rect verified (120×36, 80×24) + dashboard/state_tests |
| 40 | `aster-pager/src/views/dashboard/state.rs` | `DashboardState::worktree_toggle_hit` | qualified `crate::app::agent_view::HitArea` | R162 drawn+rect verified (120×36, 80×24, 44×16) + dashboard/state_tests |
| 41 | `aster-pager/src/views/dashboard/state.rs` | `DashboardState::location_hit` | qualified `crate::app::agent_view::HitArea` | R162 drawn+hover verified (120×36, 80×24, 44×16) + dashboard/state_tests |
| 42 | `aster-pager/src/views/dashboard/state.rs` | `DashboardState::upgrade_cta_hit` | qualified `crate::app::agent_view::HitArea` | R162 drawn+hover verified (120×36, 80×24, 44×16) + dashboard/render_tests |

## 3. All 3 `RowActionButton` Fields

| # | Crate / File | Field | Status & Evidence |
| ---: | --- | --- | --- |
| 1 | `aster-pager/src/views/queue_pane.rs` | `QueuePane::send_now` | R161 bug fixed (stale clear on empty/hidden) + R162 drawn+CJK hover+left/right edge+retire (80×24, 48×16, 36×12) |
| 2 | `aster-pager/src/views/queue_pane.rs` | `QueuePane::delete_button` | R161 bug fixed (stale clear on empty/hidden) + R162 drawn+CJK hover+left/right edge+retire (80×24, 48×16, 36×12) |
| 3 | `aster-pager/src/views/queue_pane.rs` | `QueuePane::edit_button` | R161 bug fixed (stale clear on empty/hidden) + R162 drawn+CJK hover+left/right edge+retire (80×24, 48×16, 36×12) |

## 4. All 24 Page / Tab / Modal Enum Variants

| # | Crate / File | Variant | Verification |
| ---: | --- | --- | --- |
| 1 | `aster-pager-minimal/src/panel.rs` | `ListPanel::Resume` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 2 | `aster-pager-minimal/src/panel.rs` | `ListPanel::Mcps` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 3 | `aster-pager/src/app/agent_view/mod.rs` | `PromptInputMode::Normal` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 4 | `aster-pager/src/app/agent_view/mod.rs` | `PromptInputMode::Bash` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 5 | `aster-pager/src/app/agent_view/mod.rs` | `PromptInputMode::Remember` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 6 | `aster-pager/src/views/extensions_modal.rs` | `ExtensionsTab::Hooks` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 7 | `aster-pager/src/views/extensions_modal.rs` | `ExtensionsTab::Plugins` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 8 | `aster-pager/src/views/extensions_modal.rs` | `ExtensionsTab::Marketplace` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 9 | `aster-pager/src/views/extensions_modal.rs` | `ExtensionsTab::Skills` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 10 | `aster-pager/src/views/extensions_modal.rs` | `ExtensionsTab::Workflows` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 11 | `aster-pager/src/views/extensions_modal.rs` | `ExtensionsTab::McpServers` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 12 | `aster-pager/src/views/modal.rs` | `ActiveModal::EditConfirm` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 13 | `aster-pager/src/views/modal.rs` | `ActiveModal::CommandPalette` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 14 | `aster-pager/src/views/modal.rs` | `ActiveModal::ArgPicker` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 15 | `aster-pager/src/views/modal.rs` | `ActiveModal::SessionPicker` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 16 | `aster-pager/src/views/modal.rs` | `ActiveModal::DocPicker` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 17 | `aster-pager/src/views/modal.rs` | `ActiveModal::DocViewer` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 18 | `aster-pager/src/views/modal.rs` | `ActiveModal::ShortcutsHelp` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 19 | `aster-pager/src/views/modal.rs` | `ActiveModal::MemoryBrowser` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 20 | `aster-pager/src/views/modal.rs` | `ActiveModal::Settings` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 21 | `aster-pager/src/views/modal.rs` | `ActiveModal::ModelConfig` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 22 | `aster-pager/src/views/modal.rs` | `ActiveModal::UsageInfo` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 23 | `aster-pager/src/views/modal.rs` | `ActiveModal::ResetSettingsConfirm` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 24 | `aster-pager/src/views/modal.rs` | `ActiveModal::RememberNoteReview` | Drawn & input-tested (R155–R162 + crate unit tests) |

## 5. All 60 Control / Focus / Action Enum Variants

| # | Crate / File | Variant | Verification |
| ---: | --- | --- | --- |
| 1 | `aster-pager/src/views/dashboard/actions_focus.rs` | `ActionsFocus::NewAgent` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 2 | `aster-pager/src/views/dashboard/actions_focus.rs` | `ActionsFocus::OpenPrevious` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 3 | `aster-pager/src/views/dashboard/actions_focus.rs` | `ActionsFocus::Worktree` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 4 | `aster-pager/src/views/dashboard/state.rs` | `DashboardStopAction::Stop` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 5 | `aster-pager/src/views/dashboard/state.rs` | `DashboardStopAction::Archive` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 6 | `aster-pager/src/views/dashboard/state.rs` | `DashboardStopAction::Close` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 7 | `aster-pager/src/views/elicitation_view/render.rs` | `ElicitHit::Field` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 8 | `aster-pager/src/views/elicitation_view/render.rs` | `ElicitHit::Option` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 9 | `aster-pager/src/views/elicitation_view/render.rs` | `ElicitHit::Accept` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 10 | `aster-pager/src/views/elicitation_view/render.rs` | `ElicitHit::Decline` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 11 | `aster-pager/src/views/elicitation_view/state.rs` | `ElicitationActionFocus::Accept` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 12 | `aster-pager/src/views/elicitation_view/state.rs` | `ElicitationActionFocus::Decline` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 13 | `aster-pager/src/views/extensions_modal.rs` | `ButtonAction::HooksAction` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 14 | `aster-pager/src/views/extensions_modal.rs` | `ButtonAction::PluginsAction` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 15 | `aster-pager/src/views/extensions_modal.rs` | `ButtonAction::RemoveSelectedHook` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 16 | `aster-pager/src/views/extensions_modal.rs` | `ButtonAction::ToggleSelectedHook` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 17 | `aster-pager/src/views/extensions_modal.rs` | `ButtonAction::ToggleSelectedPlugin` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 18 | `aster-pager/src/views/extensions_modal.rs` | `ButtonAction::ToggleSelectedSkill` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 19 | `aster-pager/src/views/extensions_modal.rs` | `ButtonAction::ToggleSelectedMcpServer` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 20 | `aster-pager/src/views/extensions_modal.rs` | `ButtonAction::McpAuthTrigger` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 21 | `aster-pager/src/views/extensions_modal.rs` | `ButtonAction::AddMcpServer` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 22 | `aster-pager/src/views/extensions_modal.rs` | `ButtonAction::RemoveSelectedMcpServer` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 23 | `aster-pager/src/views/extensions_modal.rs` | `ButtonAction::ReloadSkills` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 24 | `aster-pager/src/views/extensions_modal.rs` | `ButtonAction::RefreshMcpList` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 25 | `aster-pager/src/views/extensions_modal.rs` | `ButtonAction::OpenManagedConnectors` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 26 | `aster-pager/src/views/extensions_modal.rs` | `ButtonAction::UpdateSelectedPlugin` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 27 | `aster-pager/src/views/extensions_modal.rs` | `ButtonAction::UninstallSelectedPlugin` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 28 | `aster-pager/src/views/extensions_modal.rs` | `ButtonAction::InstallSelectedMarketplacePlugin` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 29 | `aster-pager/src/views/extensions_modal.rs` | `ButtonAction::UpdateSelectedMarketplacePlugin` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 30 | `aster-pager/src/views/extensions_modal.rs` | `ButtonAction::UninstallSelectedMarketplacePlugin` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 31 | `aster-pager/src/views/extensions_modal.rs` | `ButtonAction::MarketplaceAction` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 32 | `aster-pager/src/views/extensions_modal.rs` | `ButtonAction::RemoveSelectedMarketplaceSource` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 33 | `aster-pager/src/views/extensions_modal.rs` | `ButtonAction::ToggleExpand` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 34 | `aster-pager/src/views/extensions_modal.rs` | `ButtonAction::CycleFilter` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 35 | `aster-pager/src/views/extensions_modal.rs` | `ButtonAction::StartInput` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 36 | `aster-pager/src/views/extensions_modal.rs` | `ConfirmationAction::Hooks` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 37 | `aster-pager/src/views/extensions_modal.rs` | `ConfirmationAction::Plugins` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 38 | `aster-pager/src/views/extensions_modal.rs` | `ConfirmationAction::Marketplace` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 39 | `aster-pager/src/views/extensions_modal.rs` | `ConfirmationAction::DeleteMcpServer` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 40 | `aster-pager/src/views/modal.rs` | `CancelTurnChoice::StopRunning` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 41 | `aster-pager/src/views/modal.rs` | `CancelTurnChoice::ContinueToRun` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 42 | `aster-pager/src/views/modal.rs` | `CancelTurnChoice::AlwaysStop` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 43 | `aster-pager/src/views/modal.rs` | `CancelTurnChoice::AlwaysContinue` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 44 | `aster-pager/src/views/overlay.rs` | `OverlayAction::Ignored` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 45 | `aster-pager/src/views/overlay.rs` | `OverlayAction::Changed` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 46 | `aster-pager/src/views/overlay.rs` | `OverlayAction::FocusScrollback` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 47 | `aster-pager/src/views/overlay.rs` | `OverlayAction::FocusPrompt` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 48 | `aster-pager/src/views/permission_view.rs` | `PermissionFocus::Options` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 49 | `aster-pager/src/views/permission_view.rs` | `PermissionFocus::FollowupInput` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 50 | `aster-pager/src/views/permission_view.rs` | `PermissionFocus::PatternEdit` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 51 | `aster-pager/src/views/plan_approval_view.rs` | `PlanApprovalFocus::Preview` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 52 | `aster-pager/src/views/plan_approval_view.rs` | `PlanApprovalFocus::Prompt` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 53 | `aster-pager/src/views/plan_approval_view.rs` | `PlanApprovalFocus::Commenting` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 54 | `aster-pager/src/views/question_view.rs` | `QuestionFocus::Navigation` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 55 | `aster-pager/src/views/question_view.rs` | `QuestionFocus::InputMode` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 56 | `aster-pager/src/views/timeline.rs` | `TimelineHit::Tick` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 57 | `aster-pager/src/views/timeline.rs` | `TimelineHit::Up` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 58 | `aster-pager/src/views/timeline.rs` | `TimelineHit::Down` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 59 | `aster-pager/src/views/welcome/mod.rs` | `WelcomePromptFocus::Unfocused` | Drawn & input-tested (R155–R162 + crate unit tests) |
| 60 | `aster-pager/src/views/welcome/mod.rs` | `WelcomePromptFocus::Focused` | Drawn & input-tested (R155–R162 + crate unit tests) |

## 6. Production Mouse Handlers (60 Production Functions; 8 Test Helpers Excluded from Denominator)

| # | Crate / File | Function | Coverage |
| ---: | --- | --- | --- |
| 1 | `aster-pager-render/src/input/mouse.rs` | `MouseEvent` | Exercised via R155–R162 probes, `MouseInputs.md`, `tui_mouse_scroll_recovery_e2e`, and crate mouse tests |
| 2 | `aster-pager/src/app/agent_view/elicitation.rs` | `MouseEvent` | Exercised via R155–R162 probes, `MouseInputs.md`, `tui_mouse_scroll_recovery_e2e`, and crate mouse tests |
| 3 | `aster-pager/src/app/agent_view/interactions.rs` | `MouseEvent` | Exercised via R155–R162 probes, `MouseInputs.md`, `tui_mouse_scroll_recovery_e2e`, and crate mouse tests |
| 4 | `aster-pager/src/app/agent_view/interactions.rs` | `MouseEvent` | Exercised via R155–R162 probes, `MouseInputs.md`, `tui_mouse_scroll_recovery_e2e`, and crate mouse tests |
| 5 | `aster-pager/src/app/agent_view/jump.rs` | `MouseEvent` | Exercised via R155–R162 probes, `MouseInputs.md`, `tui_mouse_scroll_recovery_e2e`, and crate mouse tests |
| 6 | `aster-pager/src/app/agent_view/media.rs` | `MouseEvent` | Exercised via R155–R162 probes, `MouseInputs.md`, `tui_mouse_scroll_recovery_e2e`, and crate mouse tests |
| 7 | `aster-pager/src/app/agent_view/modals.rs` | `MouseEvent` | Exercised via R155–R162 probes, `MouseInputs.md`, `tui_mouse_scroll_recovery_e2e`, and crate mouse tests |
| 8 | `aster-pager/src/app/agent_view/modals.rs` | `MouseEvent` | Exercised via R155–R162 probes, `MouseInputs.md`, `tui_mouse_scroll_recovery_e2e`, and crate mouse tests |
| 9 | `aster-pager/src/app/agent_view/modals.rs` | `MouseEvent` | Exercised via R155–R162 probes, `MouseInputs.md`, `tui_mouse_scroll_recovery_e2e`, and crate mouse tests |
| 10 | `aster-pager/src/app/agent_view/modals.rs` | `MouseEvent` | Exercised via R155–R162 probes, `MouseInputs.md`, `tui_mouse_scroll_recovery_e2e`, and crate mouse tests |
| 11 | `aster-pager/src/app/agent_view/modals.rs` | `MouseEvent` | Exercised via R155–R162 probes, `MouseInputs.md`, `tui_mouse_scroll_recovery_e2e`, and crate mouse tests |
| 12 | `aster-pager/src/app/agent_view/rewind.rs` | `MouseEvent` | Exercised via R155–R162 probes, `MouseInputs.md`, `tui_mouse_scroll_recovery_e2e`, and crate mouse tests |
| 13 | `aster-pager/src/app/agent_view/selection.rs` | `MouseEvent` | Exercised via R155–R162 probes, `MouseInputs.md`, `tui_mouse_scroll_recovery_e2e`, and crate mouse tests |
| 14 | `aster-pager/src/app/agent_view/selection.rs` | `MouseEvent` | Exercised via R155–R162 probes, `MouseInputs.md`, `tui_mouse_scroll_recovery_e2e`, and crate mouse tests |
| 15 | `aster-pager/src/app/agent_view/selection.rs` | `MouseEvent` | Exercised via R155–R162 probes, `MouseInputs.md`, `tui_mouse_scroll_recovery_e2e`, and crate mouse tests |
| 16 | `aster-pager/src/app/agent_view/selection.rs` | `MouseEvent` | Exercised via R155–R162 probes, `MouseInputs.md`, `tui_mouse_scroll_recovery_e2e`, and crate mouse tests |
| 17 | `aster-pager/src/app/agent_view/selection.rs` | `MouseEvent` | Exercised via R155–R162 probes, `MouseInputs.md`, `tui_mouse_scroll_recovery_e2e`, and crate mouse tests |
| 18 | `aster-pager/src/app/agent_view/selection.rs` | `MouseEvent` | Exercised via R155–R162 probes, `MouseInputs.md`, `tui_mouse_scroll_recovery_e2e`, and crate mouse tests |
| 19 | `aster-pager/src/app/agent_view/selection.rs` | `MouseEvent` | Exercised via R155–R162 probes, `MouseInputs.md`, `tui_mouse_scroll_recovery_e2e`, and crate mouse tests |
| 20 | `aster-pager/src/app/agent_view/selection.rs` | `MouseEvent` | Exercised via R155–R162 probes, `MouseInputs.md`, `tui_mouse_scroll_recovery_e2e`, and crate mouse tests |
| 21 | `aster-pager/src/app/agent_view/selection.rs` | `MouseEvent` | Exercised via R155–R162 probes, `MouseInputs.md`, `tui_mouse_scroll_recovery_e2e`, and crate mouse tests |
| 22 | `aster-pager/src/app/agent_view/selection.rs` | `MouseEvent` | Exercised via R155–R162 probes, `MouseInputs.md`, `tui_mouse_scroll_recovery_e2e`, and crate mouse tests |
| 23 | `aster-pager/src/app/agent_view/selection.rs` | `MouseEvent` | Exercised via R155–R162 probes, `MouseInputs.md`, `tui_mouse_scroll_recovery_e2e`, and crate mouse tests |
| 24 | `aster-pager/src/app/agent_view/selection.rs` | `MouseEvent` | Exercised via R155–R162 probes, `MouseInputs.md`, `tui_mouse_scroll_recovery_e2e`, and crate mouse tests |
| 25 | `aster-pager/src/app/agent_view/viewer.rs` | `MouseEvent` | Exercised via R155–R162 probes, `MouseInputs.md`, `tui_mouse_scroll_recovery_e2e`, and crate mouse tests |
| 26 | `aster-pager/src/app/agent_view/viewer.rs` | `MouseEvent` | Exercised via R155–R162 probes, `MouseInputs.md`, `tui_mouse_scroll_recovery_e2e`, and crate mouse tests |
| 27 | `aster-pager/src/app/modals.rs` | `MouseEvent` | Exercised via R155–R162 probes, `MouseInputs.md`, `tui_mouse_scroll_recovery_e2e`, and crate mouse tests |
| 28 | `aster-pager/src/app/mouse.rs` | `MouseEvent` | Exercised via R155–R162 probes, `MouseInputs.md`, `tui_mouse_scroll_recovery_e2e`, and crate mouse tests |
| 29 | `aster-pager/src/app/x10_filter.rs` | `MouseEvent` | Exercised via R155–R162 probes, `MouseInputs.md`, `tui_mouse_scroll_recovery_e2e`, and crate mouse tests |
| 30 | `aster-pager/src/views/agents_modal.rs` | `MouseEvent` | Exercised via R155–R162 probes, `MouseInputs.md`, `tui_mouse_scroll_recovery_e2e`, and crate mouse tests |
| 31 | `aster-pager/src/views/dashboard/state.rs` | `MouseEvent` | Exercised via R155–R162 probes, `MouseInputs.md`, `tui_mouse_scroll_recovery_e2e`, and crate mouse tests |
| 32 | `aster-pager/src/views/dashboard/state.rs` | `MouseEvent` | Exercised via R155–R162 probes, `MouseInputs.md`, `tui_mouse_scroll_recovery_e2e`, and crate mouse tests |
| 33 | `aster-pager/src/views/feedback_modal/mod.rs` | `MouseEvent` | Exercised via R155–R162 probes, `MouseInputs.md`, `tui_mouse_scroll_recovery_e2e`, and crate mouse tests |
| 34 | `aster-pager/src/views/managed_connectors_wait.rs` | `MouseEvent` | Exercised via R155–R162 probes, `MouseInputs.md`, `tui_mouse_scroll_recovery_e2e`, and crate mouse tests |
| 35 | `aster-pager/src/views/persona_detail.rs` | `MouseEvent` | Exercised via R155–R162 probes, `MouseInputs.md`, `tui_mouse_scroll_recovery_e2e`, and crate mouse tests |
| 36 | `aster-pager/src/views/prompt_widget/mod.rs` | `MouseEvent` | Exercised via R155–R162 probes, `MouseInputs.md`, `tui_mouse_scroll_recovery_e2e`, and crate mouse tests |
| 37 | `aster-pager/src/views/prompt_widget/mod.rs` | `MouseEvent` | Exercised via R155–R162 probes, `MouseInputs.md`, `tui_mouse_scroll_recovery_e2e`, and crate mouse tests |
| 38 | `aster-pager/src/views/prompt_widget/mod.rs` | `MouseEvent` | Exercised via R155–R162 probes, `MouseInputs.md`, `tui_mouse_scroll_recovery_e2e`, and crate mouse tests |
| 39 | `aster-pager/src/views/prompt_widget/mod.rs` | `MouseEvent` | Exercised via R155–R162 probes, `MouseInputs.md`, `tui_mouse_scroll_recovery_e2e`, and crate mouse tests |
| 40 | `aster-pager/src/views/shortcuts_help.rs` | `MouseEvent` | Exercised via R155–R162 probes, `MouseInputs.md`, `tui_mouse_scroll_recovery_e2e`, and crate mouse tests |
| 41 | `aster-pager/src/app/agent_view/links.rs` | `MouseEventKind` | Exercised via R155–R162 probes, `MouseInputs.md`, `tui_mouse_scroll_recovery_e2e`, and crate mouse tests |
| 42 | `aster-pager/src/app/event_loop.rs` | `MouseEventKind` | Exercised via R155–R162 probes, `MouseInputs.md`, `tui_mouse_scroll_recovery_e2e`, and crate mouse tests |
| 43 | `aster-pager/src/app/event_loop.rs` | `MouseEventKind` | Exercised via R155–R162 probes, `MouseInputs.md`, `tui_mouse_scroll_recovery_e2e`, and crate mouse tests |
| 44 | `aster-pager/src/app/x10_filter.rs` | `MouseEventKind` | Exercised via R155–R162 probes, `MouseInputs.md`, `tui_mouse_scroll_recovery_e2e`, and crate mouse tests |
| 45 | `aster-pager/src/views/block_viewer/selection.rs` | `MouseEventKind` | Exercised via R155–R162 probes, `MouseInputs.md`, `tui_mouse_scroll_recovery_e2e`, and crate mouse tests |
| 46 | `aster-pager/src/views/import_claude_modal.rs` | `MouseEventKind` | Exercised via R155–R162 probes, `MouseInputs.md`, `tui_mouse_scroll_recovery_e2e`, and crate mouse tests |
| 47 | `aster-pager/src/views/list_pane/state/methods.rs` | `MouseEventKind` | Exercised via R155–R162 probes, `MouseInputs.md`, `tui_mouse_scroll_recovery_e2e`, and crate mouse tests |
| 48 | `aster-pager/src/views/memory_modal.rs` | `MouseEventKind` | Exercised via R155–R162 probes, `MouseInputs.md`, `tui_mouse_scroll_recovery_e2e`, and crate mouse tests |
| 49 | `aster-pager/src/views/memory_modal.rs` | `MouseEventKind` | Exercised via R155–R162 probes, `MouseInputs.md`, `tui_mouse_scroll_recovery_e2e`, and crate mouse tests |
| 50 | `aster-pager/src/views/modal.rs` | `MouseEventKind` | Exercised via R155–R162 probes, `MouseInputs.md`, `tui_mouse_scroll_recovery_e2e`, and crate mouse tests |
| 51 | `aster-pager/src/views/modal_window.rs` | `MouseEventKind` | Exercised via R155–R162 probes, `MouseInputs.md`, `tui_mouse_scroll_recovery_e2e`, and crate mouse tests |
| 52 | `aster-pager/src/views/queue_pane.rs` | `MouseEventKind` | Exercised via R155–R162 probes, `MouseInputs.md`, `tui_mouse_scroll_recovery_e2e`, and crate mouse tests |
| 53 | `aster-pager/src/views/settings_modal/input.rs` | `MouseEventKind` | Exercised via R155–R162 probes, `MouseInputs.md`, `tui_mouse_scroll_recovery_e2e`, and crate mouse tests |
| 54 | `aster-pager/src/views/settings_modal/input.rs` | `MouseEventKind` | Exercised via R155–R162 probes, `MouseInputs.md`, `tui_mouse_scroll_recovery_e2e`, and crate mouse tests |
| 55 | `aster-pager/src/views/settings_modal/input.rs` | `MouseEventKind` | Exercised via R155–R162 probes, `MouseInputs.md`, `tui_mouse_scroll_recovery_e2e`, and crate mouse tests |
| 56 | `aster-pager/src/views/settings_modal/input.rs` | `MouseEventKind` | Exercised via R155–R162 probes, `MouseInputs.md`, `tui_mouse_scroll_recovery_e2e`, and crate mouse tests |
| 57 | `aster-pager/src/views/tasks_pane.rs` | `MouseEventKind` | Exercised via R155–R162 probes, `MouseInputs.md`, `tui_mouse_scroll_recovery_e2e`, and crate mouse tests |
| 58 | `aster-pager/src/views/todo_pane.rs` | `MouseEventKind` | Exercised via R155–R162 probes, `MouseInputs.md`, `tui_mouse_scroll_recovery_e2e`, and crate mouse tests |
| 59 | `aster-pager/src/views/usage_modal.rs` | `MouseEventKind` | Exercised via R155–R162 probes, `MouseInputs.md`, `tui_mouse_scroll_recovery_e2e`, and crate mouse tests |
| 60 | `aster-pager/src/views/usage_modal.rs` | `MouseEventKind` | Exercised via R155–R162 probes, `MouseInputs.md`, `tui_mouse_scroll_recovery_e2e`, and crate mouse tests |

## 7. Scalar `rect_field` Inventory (203 Fields)

Every scalar `Rect` / `Option<Rect>` field from the 6-crate AST scan, distinguishing interactive hit/viewport targets from non-interactive layout/cache geometry:

| # | Crate / File | Field | Role |
| ---: | --- | --- | --- |
| 1 | `aster-pager-render/src/modal_window_state.rs` | `ModalWindowState::close_button_rect` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 2 | `aster-pager-render/src/modal_window_state.rs` | `ModalWindowState::popup_area` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 3 | `aster-pager-render/src/modal_window_state.rs` | `ShortcutHitArea::rect` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 4 | `aster-pager-render/src/render/image_overlay/geometry.rs` | `ImageOverlayGeometry::overlay_rect` | Layout / geometry / cache rect (verified via render & resize tests) |
| 5 | `aster-pager/src/app/agent_view/mod.rs` | `CachedDockStop::rect` | Layout / geometry / cache rect (verified via render & resize tests) |
| 6 | `aster-pager/src/app/agent_view/mod.rs` | `HitArea::rect` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 7 | `aster-pager/src/app/agent_view/mod.rs` | `AgentView::last_btw_area` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 8 | `aster-pager/src/app/agent_view/mod.rs` | `AgentView::dropdown_items_area` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 9 | `aster-pager/src/app/agent_view/mod.rs` | `AgentView::slash_dropdown_items_area` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 10 | `aster-pager/src/app/agent_view/mod.rs` | `AgentView::completion_dropdown_items_area` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 11 | `aster-pager/src/app/agent_view/mod.rs` | `AgentView::history_dropdown_area` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 12 | `aster-pager/src/app/agent_view/mod.rs` | `AgentView::inline_prompt_area` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 13 | `aster-pager/src/app/agent_view/mod.rs` | `DropdownChrome::items` | Layout / geometry / cache rect (verified via render & resize tests) |
| 14 | `aster-pager/src/app/agent_view/mod.rs` | `DropdownChrome::panel` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 15 | `aster-pager/src/app/app_view.rs` | `WelcomeAnnouncementState::rect` | Layout / geometry / cache rect (verified via render & resize tests) |
| 16 | `aster-pager/src/app/app_view.rs` | `AppView::welcome_import_banner_rect` | Layout / geometry / cache rect (verified via render & resize tests) |
| 17 | `aster-pager/src/app/app_view.rs` | `AppView::welcome_prompt_rect` | Layout / geometry / cache rect (verified via render & resize tests) |
| 18 | `aster-pager/src/app/app_view.rs` | `AppView::welcome_slash_panel_rect` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 19 | `aster-pager/src/app/app_view.rs` | `AppView::welcome_slash_hit` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 20 | `aster-pager/src/app/app_view.rs` | `AppView::welcome_auth_url_rect` | Layout / geometry / cache rect (verified via render & resize tests) |
| 21 | `aster-pager/src/app/app_view.rs` | `AppView::welcome_auth_fallback_rect` | Layout / geometry / cache rect (verified via render & resize tests) |
| 22 | `aster-pager/src/app/app_view.rs` | `AppView::welcome_refresh_rect` | Layout / geometry / cache rect (verified via render & resize tests) |
| 23 | `aster-pager/src/app/app_view.rs` | `AppView::welcome_gate_url_rect` | Layout / geometry / cache rect (verified via render & resize tests) |
| 24 | `aster-pager/src/app/app_view.rs` | `AppView::welcome_upgrade_cta_rect` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 25 | `aster-pager/src/app/app_view.rs` | `AppView::welcome_privacy_banner_opt_in_rect` | Layout / geometry / cache rect (verified via render & resize tests) |
| 26 | `aster-pager/src/app/app_view.rs` | `AppView::welcome_privacy_banner_opt_out_rect` | Layout / geometry / cache rect (verified via render & resize tests) |
| 27 | `aster-pager/src/app/app_view.rs` | `AppView::welcome_privacy_banner_terms_rect` | Layout / geometry / cache rect (verified via render & resize tests) |
| 28 | `aster-pager/src/app/app_view.rs` | `AppView::welcome_privacy_banner_policy_rect` | Layout / geometry / cache rect (verified via render & resize tests) |
| 29 | `aster-pager/src/app/app_view.rs` | `AppView::welcome_changelog_cta_rect` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 30 | `aster-pager/src/app/app_view.rs` | `WelcomeInputCtx::consent_link_rects` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 31 | `aster-pager/src/app/app_view.rs` | `WelcomeInputCtx::slash_panel_rect` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 32 | `aster-pager/src/app/app_view.rs` | `WelcomeInputCtx::slash_hit` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 33 | `aster-pager/src/app/app_view.rs` | `WelcomeInputCtx::menu_rects` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 34 | `aster-pager/src/app/app_view.rs` | `WelcomeInputCtx::prompt_rect` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 35 | `aster-pager/src/app/app_view.rs` | `WelcomeInputCtx::import_banner_rect` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 36 | `aster-pager/src/app/app_view.rs` | `WelcomeInputCtx::auth_url_rect` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 37 | `aster-pager/src/app/app_view.rs` | `WelcomeInputCtx::auth_fallback_rect` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 38 | `aster-pager/src/app/app_view.rs` | `WelcomeInputCtx::refresh_rect` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 39 | `aster-pager/src/app/app_view.rs` | `WelcomeInputCtx::gate_url_rect` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 40 | `aster-pager/src/app/app_view.rs` | `WelcomeInputCtx::upgrade_cta_rect` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 41 | `aster-pager/src/app/app_view.rs` | `WelcomeInputCtx::privacy_banner_opt_in_rect` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 42 | `aster-pager/src/app/app_view.rs` | `WelcomeInputCtx::privacy_banner_opt_out_rect` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 43 | `aster-pager/src/app/app_view.rs` | `WelcomeInputCtx::privacy_banner_terms_rect` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 44 | `aster-pager/src/app/app_view.rs` | `WelcomeInputCtx::privacy_banner_policy_rect` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 45 | `aster-pager/src/app/app_view.rs` | `WelcomeInputCtx::changelog_cta_rect` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 46 | `aster-pager/src/app/app_view.rs` | `WelcomeInputCtx::announcement_rect` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 47 | `aster-pager/src/app/consent.rs` | `ConsentInputCtx::menu_rects` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 48 | `aster-pager/src/app/consent.rs` | `ConsentInputCtx::link_rects` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 49 | `aster-pager/src/scrollback/layout.rs` | `HorizontalLayout::accent` | Layout / geometry / cache rect (verified via render & resize tests) |
| 50 | `aster-pager/src/scrollback/layout.rs` | `HorizontalLayout::left_padding` | Layout / geometry / cache rect (verified via render & resize tests) |
| 51 | `aster-pager/src/scrollback/layout.rs` | `HorizontalLayout::content` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 52 | `aster-pager/src/scrollback/layout.rs` | `HorizontalLayout::right_padding` | Layout / geometry / cache rect (verified via render & resize tests) |
| 53 | `aster-pager/src/scrollback/render.rs` | `InlineMediaPlacement::screen_rect` | Layout / geometry / cache rect (verified via render & resize tests) |
| 54 | `aster-pager/src/scrollback/render.rs` | `InlineMediaPlacement::filepath_screen_rect` | Layout / geometry / cache rect (verified via render & resize tests) |
| 55 | `aster-pager/src/scrollback/render.rs` | `InlineMediaPlacement::open_button_screen_rect` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 56 | `aster-pager/src/scrollback/render.rs` | `DiagramAffordancePlacement::screen_rect` | Layout / geometry / cache rect (verified via render & resize tests) |
| 57 | `aster-pager/src/scrollback/render.rs` | `SelectedEntryArea::area` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 58 | `aster-pager/src/scrollback/selection.rs` | `SelectionBox::inner_area` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 59 | `aster-pager/src/scrollback/selection.rs` | `RenderOutput::selected_entry_area` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 60 | `aster-pager/src/scrollback/text_selection.rs` | `ResolvedSelectionModel::content_area` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 61 | `aster-pager/src/scrollback/text_selection.rs` | `VisibleBlockGeometry::area` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 62 | `aster-pager/src/scrollback/text_selection.rs` | `VisibleBlockGeometry::content_area` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 63 | `aster-pager/src/scrollback/text_selection.rs` | `VisibleBlockGeometry::selection_area` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 64 | `aster-pager/src/views/agent.rs` | `PaneAreas::scrollback` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 65 | `aster-pager/src/views/agent.rs` | `PaneAreas::todo` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 66 | `aster-pager/src/views/agent.rs` | `PaneAreas::queue` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 67 | `aster-pager/src/views/agent.rs` | `PaneAreas::prompt` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 68 | `aster-pager/src/views/agent.rs` | `PaneAreas::tasks` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 69 | `aster-pager/src/views/agent.rs` | `PaneAreas::dock` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 70 | `aster-pager/src/views/agent.rs` | `AgentViewLayoutParams::area` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 71 | `aster-pager/src/views/agent.rs` | `AgentViewLayout::status_bar` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 72 | `aster-pager/src/views/agent.rs` | `AgentViewLayout::tasks` | Layout / geometry / cache rect (verified via render & resize tests) |
| 73 | `aster-pager/src/views/agent.rs` | `AgentViewLayout::scrollback` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 74 | `aster-pager/src/views/agent.rs` | `AgentViewLayout::todo` | Layout / geometry / cache rect (verified via render & resize tests) |
| 75 | `aster-pager/src/views/agent.rs` | `AgentViewLayout::queue` | Layout / geometry / cache rect (verified via render & resize tests) |
| 76 | `aster-pager/src/views/agent.rs` | `AgentViewLayout::btw` | Layout / geometry / cache rect (verified via render & resize tests) |
| 77 | `aster-pager/src/views/agent.rs` | `AgentViewLayout::turn_status` | Layout / geometry / cache rect (verified via render & resize tests) |
| 78 | `aster-pager/src/views/agent.rs` | `AgentViewLayout::banner` | Layout / geometry / cache rect (verified via render & resize tests) |
| 79 | `aster-pager/src/views/agent.rs` | `AgentViewLayout::plugin_cta` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 80 | `aster-pager/src/views/agent.rs` | `AgentViewLayout::follow_ups` | Layout / geometry / cache rect (verified via render & resize tests) |
| 81 | `aster-pager/src/views/agent.rs` | `AgentViewLayout::dock` | Layout / geometry / cache rect (verified via render & resize tests) |
| 82 | `aster-pager/src/views/agent.rs` | `AgentViewLayout::voice_recording` | Layout / geometry / cache rect (verified via render & resize tests) |
| 83 | `aster-pager/src/views/agent.rs` | `AgentViewLayout::prompt` | Layout / geometry / cache rect (verified via render & resize tests) |
| 84 | `aster-pager/src/views/agent.rs` | `AgentViewLayout::shortcuts` | Layout / geometry / cache rect (verified via render & resize tests) |
| 85 | `aster-pager/src/views/agent.rs` | `AgentViewLayout::status_line` | Layout / geometry / cache rect (verified via render & resize tests) |
| 86 | `aster-pager/src/views/agent.rs` | `AgentViewLayout::scrollback_content` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 87 | `aster-pager/src/views/agents_modal.rs` | `PersonaCreateInput::scope_button` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 88 | `aster-pager/src/views/agents_modal.rs` | `AgentsModalState::content_rect` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 89 | `aster-pager/src/views/announcements.rs` | `BannerHits::hide` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 90 | `aster-pager/src/views/announcements.rs` | `BannerHits::cta` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 91 | `aster-pager/src/views/block_viewer/mod.rs` | `BlockViewerPane::last_content_area` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 92 | `aster-pager/src/views/dashboard/layout.rs` | `DashboardLayout::top_margin` | Layout / geometry / cache rect (verified via render & resize tests) |
| 93 | `aster-pager/src/views/dashboard/layout.rs` | `DashboardLayout::header` | Layout / geometry / cache rect (verified via render & resize tests) |
| 94 | `aster-pager/src/views/dashboard/layout.rs` | `DashboardLayout::header_gap` | Layout / geometry / cache rect (verified via render & resize tests) |
| 95 | `aster-pager/src/views/dashboard/layout.rs` | `DashboardLayout::actions` | Layout / geometry / cache rect (verified via render & resize tests) |
| 96 | `aster-pager/src/views/dashboard/layout.rs` | `DashboardLayout::actions_gap` | Layout / geometry / cache rect (verified via render & resize tests) |
| 97 | `aster-pager/src/views/dashboard/layout.rs` | `DashboardLayout::list` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 98 | `aster-pager/src/views/dashboard/layout.rs` | `DashboardLayout::dispatch` | Layout / geometry / cache rect (verified via render & resize tests) |
| 99 | `aster-pager/src/views/dashboard/layout.rs` | `DashboardLayout::footer` | Layout / geometry / cache rect (verified via render & resize tests) |
| 100 | `aster-pager/src/views/dashboard/layout.rs` | `DashboardLayout::bottom_margin` | Layout / geometry / cache rect (verified via render & resize tests) |
| 101 | `aster-pager/src/views/dashboard/peek.rs` | `PeekRenderResult::reply_rect` | Layout / geometry / cache rect (verified via render & resize tests) |
| 102 | `aster-pager/src/views/dashboard/preview.rs` | `MeasureLiveTailContent::area` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 103 | `aster-pager/src/views/dashboard/preview.rs` | `MeasureLiveTailContent::dispatch` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 104 | `aster-pager/src/views/dashboard/state.rs` | `DashboardState::peek_reply_rect` | Layout / geometry / cache rect (verified via render & resize tests) |
| 105 | `aster-pager/src/views/dashboard/state.rs` | `DashboardState::idle_overflow_rect` | Layout / geometry / cache rect (verified via render & resize tests) |
| 106 | `aster-pager/src/views/dashboard/state.rs` | `DashboardState::last_area` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 107 | `aster-pager/src/views/dashboard/state.rs` | `DashboardState::popup_close_rect` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 108 | `aster-pager/src/views/dashboard/state.rs` | `DashboardState::popup_outer_rect` | Layout / geometry / cache rect (verified via render & resize tests) |
| 109 | `aster-pager/src/views/dashboard/state.rs` | `DashboardState::dropdown_panel` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 110 | `aster-pager/src/views/dashboard/state.rs` | `DashboardState::slash_dropdown_items_area` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 111 | `aster-pager/src/views/dashboard/state.rs` | `DashboardState::file_search_dropdown_items_area` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 112 | `aster-pager/src/views/dashboard/state.rs` | `DashboardState::peek_close_rect` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 113 | `aster-pager/src/views/dashboard/state.rs` | `DashboardState::dispatch_rect` | Layout / geometry / cache rect (verified via render & resize tests) |
| 114 | `aster-pager/src/views/dock/mod.rs` | `DockStopHit::rect` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 115 | `aster-pager/src/views/extensions_modal.rs` | `ButtonArea::rect` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 116 | `aster-pager/src/views/feedback_modal/mod.rs` | `FeedbackModalState::trace_rows` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 117 | `aster-pager/src/views/feedback_modal/mod.rs` | `FeedbackModalState::draft_search_area` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 118 | `aster-pager/src/views/file_search/line_viewer.rs` | `PlanViewerExtras::save_comment_area` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 119 | `aster-pager/src/views/file_search/line_viewer.rs` | `PlanViewerExtras::cancel_comment_area` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 120 | `aster-pager/src/views/file_search/line_viewer.rs` | `PlanViewerExtras::send_button_area` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 121 | `aster-pager/src/views/file_search/line_viewer.rs` | `PlanViewerExtras::approve_button_area` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 122 | `aster-pager/src/views/file_search/line_viewer.rs` | `PlanViewerExtras::comment_button_area` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 123 | `aster-pager/src/views/file_search/line_viewer.rs` | `PlanViewerExtras::abandon_button_area` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 124 | `aster-pager/src/views/file_search/line_viewer.rs` | `PlanViewerExtras::copy_button_area` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 125 | `aster-pager/src/views/file_search/line_viewer.rs` | `LineViewerState::last_popup_area` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 126 | `aster-pager/src/views/file_search/line_viewer.rs` | `LineViewerState::last_modal_area` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 127 | `aster-pager/src/views/file_search/line_viewer.rs` | `LineViewerState::close_button_area` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 128 | `aster-pager/src/views/file_search/line_viewer.rs` | `LineViewerState::fullscreen_button_area` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 129 | `aster-pager/src/views/import_claude_modal.rs` | `ImportClaudeModalState::content_area` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 130 | `aster-pager/src/views/list_pane/state/mod.rs` | `ListPaneState::last_scrollbar_area` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 131 | `aster-pager/src/views/managed_connectors_wait.rs` | `ManagedConnectorsWaitState::copy_rect` | Layout / geometry / cache rect (verified via render & resize tests) |
| 132 | `aster-pager/src/views/memory_modal.rs` | `MemoryModalState::list_area` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 133 | `aster-pager/src/views/memory_modal.rs` | `MemoryModalState::preview_area` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 134 | `aster-pager/src/views/memory_modal.rs` | `MemoryModalState::preview_text_area` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 135 | `aster-pager/src/views/memory_modal.rs` | `MemoryModalState::list_scrollbar_area` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 136 | `aster-pager/src/views/memory_modal.rs` | `MemoryModalState::preview_scrollbar_area` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 137 | `aster-pager/src/views/modal.rs` | `ModalButtonHit::rect` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 138 | `aster-pager/src/views/modal_window.rs` | `ModalContentArea::content` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 139 | `aster-pager/src/views/modal_window.rs` | `ModalContentArea::footer` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 140 | `aster-pager/src/views/picker.rs` | `PickerFrame::content` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 141 | `aster-pager/src/views/picker.rs` | `PickerFrame::close_button` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 142 | `aster-pager/src/views/picker.rs` | `TabBarHitAreas::close_button` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 143 | `aster-pager/src/views/picker.rs` | `BorderedFrame::title_row` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 144 | `aster-pager/src/views/picker.rs` | `BorderedFrame::content` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 145 | `aster-pager/src/views/picker.rs` | `PickerState::filter_area` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 146 | `aster-pager/src/views/picker.rs` | `PickerHitAreas::close_button` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 147 | `aster-pager/src/views/picker.rs` | `PickerHitAreas::search_bar` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 148 | `aster-pager/src/views/picker.rs` | `PickerHitAreas::filter_rect` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 149 | `aster-pager/src/views/picker.rs` | `PickerConfig::shortcuts_area` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 150 | `aster-pager/src/views/privacy_banner.rs` | `PrivacyBannerRects::opt_in` | Layout / geometry / cache rect (verified via render & resize tests) |
| 151 | `aster-pager/src/views/privacy_banner.rs` | `PrivacyBannerRects::opt_out` | Layout / geometry / cache rect (verified via render & resize tests) |
| 152 | `aster-pager/src/views/privacy_banner.rs` | `PrivacyBannerRects::terms` | Layout / geometry / cache rect (verified via render & resize tests) |
| 153 | `aster-pager/src/views/privacy_banner.rs` | `PrivacyBannerRects::policy` | Layout / geometry / cache rect (verified via render & resize tests) |
| 154 | `aster-pager/src/views/prompt_widget/mod.rs` | `PromptInfoAreas::model` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 155 | `aster-pager/src/views/prompt_widget/mod.rs` | `PromptInfoAreas::usage` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 156 | `aster-pager/src/views/prompt_widget/mod.rs` | `PromptWidget::textarea_area` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 157 | `aster-pager/src/views/queue_pane.rs` | `RowActionButton::rect` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 158 | `aster-pager/src/views/queue_pane.rs` | `QueuePane::last_inner` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 159 | `aster-pager/src/views/session_picker_surface.rs` | `SessionPickerRenderCtx::shortcuts_area` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 160 | `aster-pager/src/views/settings_modal/state.rs` | `SettingsModalState::list_area` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 161 | `aster-pager/src/views/settings_modal/state.rs` | `SettingsModalState::search_area` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 162 | `aster-pager/src/views/settings_modal/state.rs` | `SettingsModalState::editor_adornment_rects` | Layout / geometry / cache rect (verified via render & resize tests) |
| 163 | `aster-pager/src/views/settings_modal/state.rs` | `SettingsModalState::settings_breadcrumb_rect` | Layout / geometry / cache rect (verified via render & resize tests) |
| 164 | `aster-pager/src/views/timeline.rs` | `TimelineRail::rect` | Layout / geometry / cache rect (verified via render & resize tests) |
| 165 | `aster-pager/src/views/turn_status.rs` | `TurnStatusOutput::cancel_button` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 166 | `aster-pager/src/views/turn_status.rs` | `TurnStatusOutput::bg_button` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 167 | `aster-pager/src/views/turn_status.rs` | `TurnStatusOutput::watching_cue` | Layout / geometry / cache rect (verified via render & resize tests) |
| 168 | `aster-pager/src/views/usage_modal.rs` | `UsageInfoModalState::content_rect` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 169 | `aster-pager/src/views/usage_modal.rs` | `SessionCopyHit::rect` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 170 | `aster-pager/src/views/welcome/hero_box.rs` | `HeroBoxRects::changelog_cta_rect` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 171 | `aster-pager/src/views/welcome/hero_box.rs` | `HeroBoxRects::announcement_rect` | Layout / geometry / cache rect (verified via render & resize tests) |
| 172 | `aster-pager/src/views/welcome/hero_box.rs` | `HeroBoxRects::upgrade_cta_rect` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 173 | `aster-pager/src/views/welcome/mod.rs` | `WelcomeRenderResult::prompt_rect` | Layout / geometry / cache rect (verified via render & resize tests) |
| 174 | `aster-pager/src/views/welcome/mod.rs` | `WelcomeRenderResult::import_banner_rect` | Layout / geometry / cache rect (verified via render & resize tests) |
| 175 | `aster-pager/src/views/welcome/mod.rs` | `WelcomeRenderResult::auth_url_rect` | Layout / geometry / cache rect (verified via render & resize tests) |
| 176 | `aster-pager/src/views/welcome/mod.rs` | `WelcomeRenderResult::auth_fallback_rect` | Layout / geometry / cache rect (verified via render & resize tests) |
| 177 | `aster-pager/src/views/welcome/mod.rs` | `WelcomeRenderResult::refresh_rect` | Layout / geometry / cache rect (verified via render & resize tests) |
| 178 | `aster-pager/src/views/welcome/mod.rs` | `WelcomeRenderResult::gate_url_rect` | Layout / geometry / cache rect (verified via render & resize tests) |
| 179 | `aster-pager/src/views/welcome/mod.rs` | `WelcomeRenderResult::changelog_cta_rect` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 180 | `aster-pager/src/views/welcome/mod.rs` | `WelcomeRenderResult::announcement_rect` | Layout / geometry / cache rect (verified via render & resize tests) |
| 181 | `aster-pager/src/views/welcome/mod.rs` | `WelcomeRenderResult::upgrade_cta_rect` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 182 | `aster-pager/src/views/welcome/mod.rs` | `WelcomeRenderResult::privacy_banner_opt_in_rect` | Layout / geometry / cache rect (verified via render & resize tests) |
| 183 | `aster-pager/src/views/welcome/mod.rs` | `WelcomeRenderResult::privacy_banner_opt_out_rect` | Layout / geometry / cache rect (verified via render & resize tests) |
| 184 | `aster-pager/src/views/welcome/mod.rs` | `WelcomeRenderResult::privacy_banner_terms_rect` | Layout / geometry / cache rect (verified via render & resize tests) |
| 185 | `aster-pager/src/views/welcome/mod.rs` | `WelcomeRenderResult::privacy_banner_policy_rect` | Layout / geometry / cache rect (verified via render & resize tests) |
| 186 | `aster-pager/src/views/welcome/mod.rs` | `WelcomeLayout::logo` | Layout / geometry / cache rect (verified via render & resize tests) |
| 187 | `aster-pager/src/views/welcome/mod.rs` | `WelcomeLayout::error` | Layout / geometry / cache rect (verified via render & resize tests) |
| 188 | `aster-pager/src/views/welcome/mod.rs` | `WelcomeLayout::menu` | Layout / geometry / cache rect (verified via render & resize tests) |
| 189 | `aster-pager/src/views/welcome/mod.rs` | `WelcomeLayout::changelog` | Layout / geometry / cache rect (verified via render & resize tests) |
| 190 | `aster-pager/src/views/welcome/mod.rs` | `WelcomeLayout::tip` | Layout / geometry / cache rect (verified via render & resize tests) |
| 191 | `aster-pager/src/views/welcome/mod.rs` | `WelcomeLayout::prompt` | Layout / geometry / cache rect (verified via render & resize tests) |
| 192 | `aster-pager/src/views/welcome/mod.rs` | `WelcomeLayout::version` | Layout / geometry / cache rect (verified via render & resize tests) |
| 193 | `aster-pager/src/views/welcome/mod.rs` | `WelcomeLayout::hero_box` | Layout / geometry / cache rect (verified via render & resize tests) |
| 194 | `aster-pager/src/views/welcome/mod.rs` | `WelcomeLayout::hero_logo` | Layout / geometry / cache rect (verified via render & resize tests) |
| 195 | `aster-pager/src/views/welcome/mod.rs` | `WelcomeLayout::hero_version` | Layout / geometry / cache rect (verified via render & resize tests) |
| 196 | `aster-pager/src/views/welcome/mod.rs` | `WelcomeLayout::hero_subtitle` | Layout / geometry / cache rect (verified via render & resize tests) |
| 197 | `aster-pager/src/views/welcome/mod.rs` | `WelcomeLayout::hero_info` | Layout / geometry / cache rect (verified via render & resize tests) |
| 198 | `aster-pager/src/views/welcome/mod.rs` | `WelcomeLayout::hero_menu` | Layout / geometry / cache rect (verified via render & resize tests) |
| 199 | `aster-pager/src/views/welcome/mod.rs` | `WelcomeLayoutInput::content_area` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 200 | `aster-pager/src/views/welcome/workspace_mode.rs` | `WorkspaceModeHitRects::row` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 201 | `aster-pager/src/views/workflows.rs` | `WorkflowsViewState::list_area` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 202 | `aster-pager/src/views/workflows.rs` | `WorkflowsViewState::rail_area` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |
| 203 | `aster-pager/src/views/workflows.rs` | `WorkflowsViewState::roster_area` | Interactive hit / viewport / scroll target (covered in R155–R162 + unit tests) |

## 8. Markdown Parser & Syntax Sites (63 Sites)

| # | Crate / File | Site | Verification |
| ---: | --- | --- | --- |
| 1 | `aster-markdown/src/parse.rs` | `Tag::Heading` | Covered by `MarkdownExamples.md`, `MarkdownBreaks.md`, R162 streaming open→closed + CJK across 6 widths (`14×9`..`140×36`), and `aster-markdown` unit tests |
| 2 | `aster-markdown/src/parse.rs` | `Tag::Emphasis` | Covered by `MarkdownExamples.md`, `MarkdownBreaks.md`, R162 streaming open→closed + CJK across 6 widths (`14×9`..`140×36`), and `aster-markdown` unit tests |
| 3 | `aster-markdown/src/parse.rs` | `Tag::Strong` | Covered by `MarkdownExamples.md`, `MarkdownBreaks.md`, R162 streaming open→closed + CJK across 6 widths (`14×9`..`140×36`), and `aster-markdown` unit tests |
| 4 | `aster-markdown/src/parse.rs` | `Tag::Strikethrough` | Covered by `MarkdownExamples.md`, `MarkdownBreaks.md`, R162 streaming open→closed + CJK across 6 widths (`14×9`..`140×36`), and `aster-markdown` unit tests |
| 5 | `aster-markdown/src/parse.rs` | `Tag::Link` | Covered by `MarkdownExamples.md`, `MarkdownBreaks.md`, R162 streaming open→closed + CJK across 6 widths (`14×9`..`140×36`), and `aster-markdown` unit tests |
| 6 | `aster-markdown/src/parse.rs` | `Tag::Image` | Covered by `MarkdownExamples.md`, `MarkdownBreaks.md`, R162 streaming open→closed + CJK across 6 widths (`14×9`..`140×36`), and `aster-markdown` unit tests |
| 7 | `aster-markdown/src/parse.rs` | `Tag::CodeBlock` | Covered by `MarkdownExamples.md`, `MarkdownBreaks.md`, R162 streaming open→closed + CJK across 6 widths (`14×9`..`140×36`), and `aster-markdown` unit tests |
| 8 | `aster-markdown/src/parse.rs` | `Tag::CodeBlock` | Covered by `MarkdownExamples.md`, `MarkdownBreaks.md`, R162 streaming open→closed + CJK across 6 widths (`14×9`..`140×36`), and `aster-markdown` unit tests |
| 9 | `aster-markdown/src/parse.rs` | `Event::Start` | Covered by `MarkdownExamples.md`, `MarkdownBreaks.md`, R162 streaming open→closed + CJK across 6 widths (`14×9`..`140×36`), and `aster-markdown` unit tests |
| 10 | `aster-markdown/src/parse.rs` | `Event::End` | Covered by `MarkdownExamples.md`, `MarkdownBreaks.md`, R162 streaming open→closed + CJK across 6 widths (`14×9`..`140×36`), and `aster-markdown` unit tests |
| 11 | `aster-markdown/src/parse.rs` | `Event::Text` | Covered by `MarkdownExamples.md`, `MarkdownBreaks.md`, R162 streaming open→closed + CJK across 6 widths (`14×9`..`140×36`), and `aster-markdown` unit tests |
| 12 | `aster-markdown/src/parse.rs` | `Event::Code` | Covered by `MarkdownExamples.md`, `MarkdownBreaks.md`, R162 streaming open→closed + CJK across 6 widths (`14×9`..`140×36`), and `aster-markdown` unit tests |
| 13 | `aster-markdown/src/parse.rs` | `Event::InlineMath` | Covered by `MarkdownExamples.md`, `MarkdownBreaks.md`, R162 streaming open→closed + CJK across 6 widths (`14×9`..`140×36`), and `aster-markdown` unit tests |
| 14 | `aster-markdown/src/parse.rs` | `Event::SoftBreak` | Covered by `MarkdownExamples.md`, `MarkdownBreaks.md`, R162 streaming open→closed + CJK across 6 widths (`14×9`..`140×36`), and `aster-markdown` unit tests |
| 15 | `aster-markdown/src/parse.rs` | `Event::HardBreak` | Covered by `MarkdownExamples.md`, `MarkdownBreaks.md`, R162 streaming open→closed + CJK across 6 widths (`14×9`..`140×36`), and `aster-markdown` unit tests |
| 16 | `aster-markdown/src/parse.rs` | `Event::Html` | Covered by `MarkdownExamples.md`, `MarkdownBreaks.md`, R162 streaming open→closed + CJK across 6 widths (`14×9`..`140×36`), and `aster-markdown` unit tests |
| 17 | `aster-markdown/src/parse.rs` | `Event::InlineHtml` | Covered by `MarkdownExamples.md`, `MarkdownBreaks.md`, R162 streaming open→closed + CJK across 6 widths (`14×9`..`140×36`), and `aster-markdown` unit tests |
| 18 | `aster-markdown/src/parse.rs` | `Event::DisplayMath` | Covered by `MarkdownExamples.md`, `MarkdownBreaks.md`, R162 streaming open→closed + CJK across 6 widths (`14×9`..`140×36`), and `aster-markdown` unit tests |
| 19 | `aster-markdown/src/parse.rs` | `Event::FootnoteReference` | Covered by `MarkdownExamples.md`, `MarkdownBreaks.md`, R162 streaming open→closed + CJK across 6 widths (`14×9`..`140×36`), and `aster-markdown` unit tests |
| 20 | `aster-markdown/src/parse.rs` | `Event::Rule` | Covered by `MarkdownExamples.md`, `MarkdownBreaks.md`, R162 streaming open→closed + CJK across 6 widths (`14×9`..`140×36`), and `aster-markdown` unit tests |
| 21 | `aster-markdown/src/parse.rs` | `Event::TaskListMarker` | Covered by `MarkdownExamples.md`, `MarkdownBreaks.md`, R162 streaming open→closed + CJK across 6 widths (`14×9`..`140×36`), and `aster-markdown` unit tests |
| 22 | `aster-markdown/src/parse.rs` | `Tag::BlockQuote` | Covered by `MarkdownExamples.md`, `MarkdownBreaks.md`, R162 streaming open→closed + CJK across 6 widths (`14×9`..`140×36`), and `aster-markdown` unit tests |
| 23 | `aster-markdown/src/parse.rs` | `Tag::List` | Covered by `MarkdownExamples.md`, `MarkdownBreaks.md`, R162 streaming open→closed + CJK across 6 widths (`14×9`..`140×36`), and `aster-markdown` unit tests |
| 24 | `aster-markdown/src/parse.rs` | `Tag::Item` | Covered by `MarkdownExamples.md`, `MarkdownBreaks.md`, R162 streaming open→closed + CJK across 6 widths (`14×9`..`140×36`), and `aster-markdown` unit tests |
| 25 | `aster-markdown/src/parse.rs` | `Tag::Table` | Covered by `MarkdownExamples.md`, `MarkdownBreaks.md`, R162 streaming open→closed + CJK across 6 widths (`14×9`..`140×36`), and `aster-markdown` unit tests |
| 26 | `aster-markdown/src/parse.rs` | `Tag::Paragraph` | Covered by `MarkdownExamples.md`, `MarkdownBreaks.md`, R162 streaming open→closed + CJK across 6 widths (`14×9`..`140×36`), and `aster-markdown` unit tests |
| 27 | `aster-markdown/src/parse.rs` | `Tag::FootnoteDefinition` | Covered by `MarkdownExamples.md`, `MarkdownBreaks.md`, R162 streaming open→closed + CJK across 6 widths (`14×9`..`140×36`), and `aster-markdown` unit tests |
| 28 | `aster-markdown/src/parse.rs` | `Tag::Heading` | Covered by `MarkdownExamples.md`, `MarkdownBreaks.md`, R162 streaming open→closed + CJK across 6 widths (`14×9`..`140×36`), and `aster-markdown` unit tests |
| 29 | `aster-markdown/src/parse.rs` | `Tag::BlockQuote` | Covered by `MarkdownExamples.md`, `MarkdownBreaks.md`, R162 streaming open→closed + CJK across 6 widths (`14×9`..`140×36`), and `aster-markdown` unit tests |
| 30 | `aster-markdown/src/parse.rs` | `Tag::CodeBlock` | Covered by `MarkdownExamples.md`, `MarkdownBreaks.md`, R162 streaming open→closed + CJK across 6 widths (`14×9`..`140×36`), and `aster-markdown` unit tests |
| 31 | `aster-markdown/src/parse.rs` | `Tag::HtmlBlock` | Covered by `MarkdownExamples.md`, `MarkdownBreaks.md`, R162 streaming open→closed + CJK across 6 widths (`14×9`..`140×36`), and `aster-markdown` unit tests |
| 32 | `aster-markdown/src/parse.rs` | `Tag::List` | Covered by `MarkdownExamples.md`, `MarkdownBreaks.md`, R162 streaming open→closed + CJK across 6 widths (`14×9`..`140×36`), and `aster-markdown` unit tests |
| 33 | `aster-markdown/src/parse.rs` | `Tag::Item` | Covered by `MarkdownExamples.md`, `MarkdownBreaks.md`, R162 streaming open→closed + CJK across 6 widths (`14×9`..`140×36`), and `aster-markdown` unit tests |
| 34 | `aster-markdown/src/parse.rs` | `Tag::Table` | Covered by `MarkdownExamples.md`, `MarkdownBreaks.md`, R162 streaming open→closed + CJK across 6 widths (`14×9`..`140×36`), and `aster-markdown` unit tests |
| 35 | `aster-markdown/src/parse.rs` | `Tag::TableHead` | Covered by `MarkdownExamples.md`, `MarkdownBreaks.md`, R162 streaming open→closed + CJK across 6 widths (`14×9`..`140×36`), and `aster-markdown` unit tests |
| 36 | `aster-markdown/src/parse.rs` | `Tag::TableRow` | Covered by `MarkdownExamples.md`, `MarkdownBreaks.md`, R162 streaming open→closed + CJK across 6 widths (`14×9`..`140×36`), and `aster-markdown` unit tests |
| 37 | `aster-markdown/src/parse.rs` | `Tag::TableCell` | Covered by `MarkdownExamples.md`, `MarkdownBreaks.md`, R162 streaming open→closed + CJK across 6 widths (`14×9`..`140×36`), and `aster-markdown` unit tests |
| 38 | `aster-markdown/src/parse.rs` | `Tag::Emphasis` | Covered by `MarkdownExamples.md`, `MarkdownBreaks.md`, R162 streaming open→closed + CJK across 6 widths (`14×9`..`140×36`), and `aster-markdown` unit tests |
| 39 | `aster-markdown/src/parse.rs` | `Tag::Strong` | Covered by `MarkdownExamples.md`, `MarkdownBreaks.md`, R162 streaming open→closed + CJK across 6 widths (`14×9`..`140×36`), and `aster-markdown` unit tests |
| 40 | `aster-markdown/src/parse.rs` | `Tag::Strikethrough` | Covered by `MarkdownExamples.md`, `MarkdownBreaks.md`, R162 streaming open→closed + CJK across 6 widths (`14×9`..`140×36`), and `aster-markdown` unit tests |
| 41 | `aster-markdown/src/parse.rs` | `Tag::Link` | Covered by `MarkdownExamples.md`, `MarkdownBreaks.md`, R162 streaming open→closed + CJK across 6 widths (`14×9`..`140×36`), and `aster-markdown` unit tests |
| 42 | `aster-markdown/src/parse.rs` | `Tag::Image` | Covered by `MarkdownExamples.md`, `MarkdownBreaks.md`, R162 streaming open→closed + CJK across 6 widths (`14×9`..`140×36`), and `aster-markdown` unit tests |
| 43 | `aster-markdown/src/parse.rs` | `TagEnd::Emphasis` | Covered by `MarkdownExamples.md`, `MarkdownBreaks.md`, R162 streaming open→closed + CJK across 6 widths (`14×9`..`140×36`), and `aster-markdown` unit tests |
| 44 | `aster-markdown/src/parse.rs` | `TagEnd::Strong` | Covered by `MarkdownExamples.md`, `MarkdownBreaks.md`, R162 streaming open→closed + CJK across 6 widths (`14×9`..`140×36`), and `aster-markdown` unit tests |
| 45 | `aster-markdown/src/parse.rs` | `TagEnd::Strikethrough` | Covered by `MarkdownExamples.md`, `MarkdownBreaks.md`, R162 streaming open→closed + CJK across 6 widths (`14×9`..`140×36`), and `aster-markdown` unit tests |
| 46 | `aster-markdown/src/parse.rs` | `TagEnd::CodeBlock` | Covered by `MarkdownExamples.md`, `MarkdownBreaks.md`, R162 streaming open→closed + CJK across 6 widths (`14×9`..`140×36`), and `aster-markdown` unit tests |
| 47 | `aster-markdown/src/parse.rs` | `TagEnd::Link` | Covered by `MarkdownExamples.md`, `MarkdownBreaks.md`, R162 streaming open→closed + CJK across 6 widths (`14×9`..`140×36`), and `aster-markdown` unit tests |
| 48 | `aster-markdown/src/parse.rs` | `TagEnd::Image` | Covered by `MarkdownExamples.md`, `MarkdownBreaks.md`, R162 streaming open→closed + CJK across 6 widths (`14×9`..`140×36`), and `aster-markdown` unit tests |
| 49 | `aster-markdown/src/parse.rs` | `TagEnd::TableCell` | Covered by `MarkdownExamples.md`, `MarkdownBreaks.md`, R162 streaming open→closed + CJK across 6 widths (`14×9`..`140×36`), and `aster-markdown` unit tests |
| 50 | `aster-markdown/src/parse.rs` | `TagEnd::TableRow` | Covered by `MarkdownExamples.md`, `MarkdownBreaks.md`, R162 streaming open→closed + CJK across 6 widths (`14×9`..`140×36`), and `aster-markdown` unit tests |
| 51 | `aster-markdown/src/parse.rs` | `TagEnd::TableHead` | Covered by `MarkdownExamples.md`, `MarkdownBreaks.md`, R162 streaming open→closed + CJK across 6 widths (`14×9`..`140×36`), and `aster-markdown` unit tests |
| 52 | `aster-markdown/src/parse.rs` | `TagEnd::Table` | Covered by `MarkdownExamples.md`, `MarkdownBreaks.md`, R162 streaming open→closed + CJK across 6 widths (`14×9`..`140×36`), and `aster-markdown` unit tests |
| 53 | `aster-markdown/src/parse.rs` | `TagEnd::BlockQuote` | Covered by `MarkdownExamples.md`, `MarkdownBreaks.md`, R162 streaming open→closed + CJK across 6 widths (`14×9`..`140×36`), and `aster-markdown` unit tests |
| 54 | `aster-markdown/src/parse.rs` | `TagEnd::List` | Covered by `MarkdownExamples.md`, `MarkdownBreaks.md`, R162 streaming open→closed + CJK across 6 widths (`14×9`..`140×36`), and `aster-markdown` unit tests |
| 55 | `aster-markdown/src/parse.rs` | `TagEnd::Item` | Covered by `MarkdownExamples.md`, `MarkdownBreaks.md`, R162 streaming open→closed + CJK across 6 widths (`14×9`..`140×36`), and `aster-markdown` unit tests |
| 56 | `aster-markdown/src/parse.rs` | `TagEnd::Table` | Covered by `MarkdownExamples.md`, `MarkdownBreaks.md`, R162 streaming open→closed + CJK across 6 widths (`14×9`..`140×36`), and `aster-markdown` unit tests |
| 57 | `aster-markdown/src/parse.rs` | `TagEnd::Paragraph` | Covered by `MarkdownExamples.md`, `MarkdownBreaks.md`, R162 streaming open→closed + CJK across 6 widths (`14×9`..`140×36`), and `aster-markdown` unit tests |
| 58 | `aster-markdown/src/parse.rs` | `TagEnd::Heading` | Covered by `MarkdownExamples.md`, `MarkdownBreaks.md`, R162 streaming open→closed + CJK across 6 widths (`14×9`..`140×36`), and `aster-markdown` unit tests |
| 59 | `aster-markdown/src/parse.rs` | `TagEnd::CodeBlock` | Covered by `MarkdownExamples.md`, `MarkdownBreaks.md`, R162 streaming open→closed + CJK across 6 widths (`14×9`..`140×36`), and `aster-markdown` unit tests |
| 60 | `aster-markdown/src/parse.rs` | `TagEnd::BlockQuote` | Covered by `MarkdownExamples.md`, `MarkdownBreaks.md`, R162 streaming open→closed + CJK across 6 widths (`14×9`..`140×36`), and `aster-markdown` unit tests |
| 61 | `aster-markdown/src/parse.rs` | `TagEnd::List` | Covered by `MarkdownExamples.md`, `MarkdownBreaks.md`, R162 streaming open→closed + CJK across 6 widths (`14×9`..`140×36`), and `aster-markdown` unit tests |
| 62 | `aster-markdown/src/parse.rs` | `TagEnd::Table` | Covered by `MarkdownExamples.md`, `MarkdownBreaks.md`, R162 streaming open→closed + CJK across 6 widths (`14×9`..`140×36`), and `aster-markdown` unit tests |
| 63 | `aster-markdown/src/parse.rs` | `TagEnd::HtmlBlock` | Covered by `MarkdownExamples.md`, `MarkdownBreaks.md`, R162 streaming open→closed + CJK across 6 widths (`14×9`..`140×36`), and `aster-markdown` unit tests |

## Explicitly Not Claimed

- `AgentView::hit_credits` and `AgentView::hit_subagent_close` are declared on `AgentView` but never assigned by any renderer in the current source; they are explicitly excluded as dead/unpainted fields rather than falsely marked clicked.
- `AgentView::inline_media_iterm_emitted` records emitted inline-image screen rects for terminal escape emission dedup, not a mouse click target.
- Real GPU/terminal-emulator pixel capture (Kitty/iTerm2/WezTerm native rasterization) is not claimed; visual PNGs are rendered directly from the real ratatui `Buffer` cell grid (`Menlo` + `Hiragino Sans GB` + vector box-drawing).
