# Mouse input inventory

R149 extends the R143 syntax scan across the same 862 files. The first
40 functions take MouseEvent directly or by reference. Another 28
accept MouseEventKind. Twelve of these 28 are test helpers. Source
paths start at crates/terminal/crates/codegen. Counts include event
dispatch, scroll, drag and filtering. They are not button counts.

## Queue click evidence

The QueuePane fields are RowActionButton instances. The painted row
owns each action through RowActionButton::hit in views/queue_pane.rs.
The dispatch locations below are relative to aster-pager/src/app/mouse.rs.

| Field | Method | Dispatch | Startup | Active turn |
|---|---|---|---|---|
| send_now | send_now_click | 615 | Hidden | 4 sends |
| edit_button | edit_click | 620 | 4 edits | 4 edits |
| delete_button | delete_click | 583 | 4 removals | 4 removals |

## Functions

| Parameter | Source | Function | Test helper |
|---|---|---|---|
| MouseEvent | `aster-pager-render/src/input/mouse.rs` L152 | `ScrollDirection::from_mouse_event` | No |
| MouseEvent | `aster-pager/src/app/agent_view/elicitation.rs` L220 | `AgentView::handle_elicitation_mouse` | No |
| MouseEvent | `aster-pager/src/app/agent_view/interactions.rs` L269 | `AgentView::handle_cancel_turn_mouse` | No |
| MouseEvent | `aster-pager/src/app/agent_view/interactions.rs` L589 | `AgentView::handle_question_mouse` | No |
| MouseEvent | `aster-pager/src/app/agent_view/jump.rs` L100 | `AgentView::handle_jump_mouse` | No |
| MouseEvent | `aster-pager/src/app/agent_view/media.rs` L657 | `AgentView::handle_gboom_mouse` | No |
| MouseEvent | `aster-pager/src/app/agent_view/modals.rs` L151 | `AgentView::handle_feedback_modal_mouse` | No |
| MouseEvent | `aster-pager/src/app/agent_view/modals.rs` L348 | `AgentView::handle_agents_modal_mouse` | No |
| MouseEvent | `aster-pager/src/app/agent_view/modals.rs` L412 | `AgentView::handle_persona_detail_mouse` | No |
| MouseEvent | `aster-pager/src/app/agent_view/modals.rs` L1113 | `AgentView::handle_extensions_modal_mouse` | No |
| MouseEvent | `aster-pager/src/app/agent_view/modals.rs` L1123 | `AgentView::handle_extensions_modal_mouse_with_copy` | No |
| MouseEvent | `aster-pager/src/app/agent_view/rewind.rs` L124 | `AgentView::handle_rewind_mouse` | No |
| MouseEvent | `aster-pager/src/app/agent_view/selection.rs` L469 | `AgentView::route_plan_prompt_mouse_drag` | No |
| MouseEvent | `aster-pager/src/app/agent_view/selection.rs` L494 | `AgentView::begin_pending_text_drag` | No |
| MouseEvent | `aster-pager/src/app/agent_view/selection.rs` L498 | `AgentView::begin_pending_btw_text_drag` | No |
| MouseEvent | `aster-pager/src/app/agent_view/selection.rs` L502 | `AgentView::begin_pending_text_drag_on` | No |
| MouseEvent | `aster-pager/src/app/agent_view/selection.rs` L548 | `AgentView::update_text_drag` | No |
| MouseEvent | `aster-pager/src/app/agent_view/selection.rs` L580 | `AgentView::arm_text_drag` | No |
| MouseEvent | `aster-pager/src/app/agent_view/selection.rs` L619 | `AgentView::convert_deferred_text_press` | No |
| MouseEvent | `aster-pager/src/app/agent_view/selection.rs` L649 | `AgentView::update_active_text_drag` | No |
| MouseEvent | `aster-pager/src/app/agent_view/selection.rs` L674 | `AgentView::handle_scrollback_drag_motion` | No |
| MouseEvent | `aster-pager/src/app/agent_view/selection.rs` L916 | `AgentView::begin_pending_block_drag` | No |
| MouseEvent | `aster-pager/src/app/agent_view/selection.rs` L943 | `AgentView::promote_pending_block_drag` | No |
| MouseEvent | `aster-pager/src/app/agent_view/selection.rs` L969 | `AgentView::update_active_block_drag` | No |
| MouseEvent | `aster-pager/src/app/agent_view/viewer.rs` L411 | `AgentView::handle_line_viewer_mouse` | No |
| MouseEvent | `aster-pager/src/app/agent_view/viewer.rs` L1190 | `AgentView::handle_block_viewer_mouse` | No |
| MouseEvent | `aster-pager/src/app/modals.rs` L1560 | `AgentView::handle_modal_mouse_with_registry` | No |
| MouseEvent | `aster-pager/src/app/mouse.rs` L141 | `AgentView::handle_mouse` | No |
| MouseEvent | `aster-pager/src/app/x10_filter.rs` L81 | `is_mangled_shape` | No |
| MouseEvent | `aster-pager/src/views/agents_modal.rs` L2723 | `handle_agents_mouse` | No |
| MouseEvent | `aster-pager/src/views/dashboard/state.rs` L3368 | `DashboardState::handle_mouse` | No |
| MouseEvent | `aster-pager/src/views/dashboard/state.rs` L3836 | `DashboardState::handle_location_picker_mouse` | No |
| MouseEvent | `aster-pager/src/views/feedback_modal/mod.rs` L979 | `FeedbackModalState::handle_mouse` | No |
| MouseEvent | `aster-pager/src/views/managed_connectors_wait.rs` L88 | `ManagedConnectorsWaitState::handle_mouse` | No |
| MouseEvent | `aster-pager/src/views/persona_detail.rs` L870 | `handle_persona_detail_mouse` | No |
| MouseEvent | `aster-pager/src/views/prompt_widget/mod.rs` L1441 | `PromptWidget::click_slash_dropdown` | No |
| MouseEvent | `aster-pager/src/views/prompt_widget/mod.rs` L2374 | `PromptWidget::handle_mouse` | No |
| MouseEvent | `aster-pager/src/views/prompt_widget/mod.rs` L2378 | `PromptWidget::handle_mouse_scroll` | No |
| MouseEvent | `aster-pager/src/views/prompt_widget/mod.rs` L2382 | `PromptWidget::handle_mouse_inner` | No |
| MouseEvent | `aster-pager/src/views/shortcuts_help.rs` L1081 | `handle_mouse` | No |
| MouseEventKind | `aster-pager/src/app/agent_view/dock_input_tests.rs` L14 | `mouse` | Yes |
| MouseEventKind | `aster-pager/src/app/agent_view/header_tests.rs` L71 | `mouse` | Yes |
| MouseEventKind | `aster-pager/src/app/agent_view/links.rs` L384 | `mouse_button_event` | Yes |
| MouseEventKind | `aster-pager/src/app/agent_view/task_icon_mouse_tests.rs` L23 | `mouse` | Yes |
| MouseEventKind | `aster-pager/src/app/agent_view/viewer_tests.rs` L24 | `mouse` | Yes |
| MouseEventKind | `aster-pager/src/app/app_view_tests.rs` L632 | `left_mouse` | Yes |
| MouseEventKind | `aster-pager/src/app/app_view_tests.rs` L5914 | `scroll_event` | Yes |
| MouseEventKind | `aster-pager/src/app/dispatch/tests/router.rs` L2468 | `mouse_event` | Yes |
| MouseEventKind | `aster-pager/src/app/event_loop.rs` L5831 | `scroll_event` | Yes |
| MouseEventKind | `aster-pager/src/app/event_loop.rs` L5858 | `mouse_event` | Yes |
| MouseEventKind | `aster-pager/src/app/x10_filter.rs` L159 | `mouse` | Yes |
| MouseEventKind | `aster-pager/src/views/block_viewer/selection.rs` L221 | `BlockViewerPane::handle_mouse` | No |
| MouseEventKind | `aster-pager/src/views/import_claude_modal.rs` L195 | `ImportClaudeModalState::handle_mouse` | No |
| MouseEventKind | `aster-pager/src/views/list_pane/state/methods.rs` L2020 | `ListPaneState::handle_mouse_event` | No |
| MouseEventKind | `aster-pager/src/views/managed_connectors_wait_tests.rs` L18 | `mouse` | Yes |
| MouseEventKind | `aster-pager/src/views/memory_modal.rs` L1644 | `handle_memory_mouse` | No |
| MouseEventKind | `aster-pager/src/views/memory_modal.rs` L1778 | `handle_preview_drag` | No |
| MouseEventKind | `aster-pager/src/views/modal.rs` L1090 | `apply_doc_mouse_scroll` | No |
| MouseEventKind | `aster-pager/src/views/modal_window.rs` L1262 | `handle_modal_mouse` | No |
| MouseEventKind | `aster-pager/src/views/queue_pane.rs` L757 | `QueuePane::handle_mouse` | No |
| MouseEventKind | `aster-pager/src/views/settings_modal/input.rs` L769 | `handle_settings_mouse` | No |
| MouseEventKind | `aster-pager/src/views/settings_modal/input.rs` L961 | `handle_picker_mouse` | No |
| MouseEventKind | `aster-pager/src/views/settings_modal/input.rs` L1037 | `handle_group_mouse` | No |
| MouseEventKind | `aster-pager/src/views/settings_modal/input.rs` L1082 | `handle_editor_mouse` | No |
| MouseEventKind | `aster-pager/src/views/tasks_pane.rs` L1161 | `TasksPane::handle_mouse` | No |
| MouseEventKind | `aster-pager/src/views/todo_pane.rs` L489 | `TodoPane::handle_mouse` | No |
| MouseEventKind | `aster-pager/src/views/usage_modal.rs` L297 | `route_usage_modal_mouse` | No |
| MouseEventKind | `aster-pager/src/views/usage_modal.rs` L414 | `handle_usage_modal_mouse` | No |
