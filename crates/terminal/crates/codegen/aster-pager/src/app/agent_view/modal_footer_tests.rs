use super::test_fixtures::make_agent;
use crate::actions::ActionRegistry;
use crate::views::{
    extensions_modal as extensions, import_claude_modal as import, memory_modal as memory,
    modal::ActiveModal, modal_window::footer_tests::click,
};
use crossterm::event::{Event, MouseEventKind};
use ratatui::{buffer::Buffer, layout::Rect};

#[test]
fn import_footer_toggles_and_folds_at_minimum_size() {
    let _theme = crate::theme::cache::pin_theme();
    let area = Rect::new(0, 0, 36, 16);
    let mut state =
        import::ImportClaudeModalState::new(import::tests::sample_plan(), "/tmp".into());
    let initial = state.selected_count();
    for (label, folded) in [
        ("← parent", false),
        ("← fold", true),
        ("→ expand", false),
        ("space toggle", false),
    ] {
        let mut buf = Buffer::empty(area);
        import::render_import_claude_modal(
            &mut buf,
            area,
            &mut state,
            &crate::theme::Theme::current(),
            false,
        );
        let mouse = click(&buf, &state.window, label);
        state.handle_mouse(mouse.kind, mouse.column, mouse.row);
        assert_eq!(!state.collapsed.is_empty(), folded);
    }
    assert!(state.selected_count() < initial);
}

#[test]
fn memory_footer_requires_a_fresh_confirmation_and_keeps_mouse_travel_safe() {
    let _theme = crate::theme::cache::pin_theme();
    let mut agent = make_agent();
    let (_dir, state) = memory::tests::long_note_state();
    agent.active_modal = Some(ActiveModal::MemoryBrowser {
        state: Box::new(state),
    });
    let reg = ActionRegistry::defaults();
    for label in [
        "/ search",
        "Esc exit filter",
        "x delete",
        "any key cancel",
        "Esc close",
    ] {
        let Some(ActiveModal::MemoryBrowser { state }) = &mut agent.active_modal else {
            panic!("memory closed early");
        };
        let area = Rect::new(0, 0, 36, 16);
        let mut buf = Buffer::empty(area);
        memory::render_memory_modal(&mut buf, area, state, false);
        let mut mouse = click(&buf, &state.window, label);
        agent.handle_modal_mouse_with_registry(&mouse, &reg);
        if label == "x delete" {
            agent.handle_modal_mouse_with_registry(&mouse, &reg);
            for kind in [
                MouseEventKind::Up(crossterm::event::MouseButton::Left),
                MouseEventKind::Moved,
            ] {
                mouse.kind = kind;
                agent.handle_modal_mouse_with_registry(&mouse, &reg);
            }
        }
    }
    assert!(agent.active_modal.is_none());
}

#[test]
fn extension_footer_switches_fields_then_cancels_only_the_form() {
    let _theme = crate::theme::cache::pin_theme();
    let mut agent = make_agent();
    let mut state = extensions::ExtensionsModalState::new(extensions::ExtensionsTab::McpServers);
    state.input = Some(extensions::tests::mcp_add_input());
    agent.extensions_modal = Some(state);
    let area = Rect::new(0, 0, 36, 16);
    for (label, index) in [("Tab/Shift+Tab field", 0), ("Esc cancel", 1)] {
        let state = agent.extensions_modal.as_mut().unwrap();
        assert_eq!(state.input.as_ref().unwrap().focused_index(), index);
        let mut buf = Buffer::empty(area);
        extensions::render_extensions_modal(&mut buf, area, state, None, false, 0);
        let mouse = click(&buf, &state.window, label);
        agent.handle_extensions_modal_mouse(&mouse);
    }
    assert!(agent.extensions_modal.unwrap().input.is_none());
}

#[test]
fn empty_workflow_footer_only_offers_close() {
    let _theme = crate::theme::cache::pin_theme();
    let mut agent = make_agent();
    agent.show_workflows = true;
    let area = Rect::new(0, 0, 36, 16);
    let mut buf = Buffer::empty(area);
    crate::views::workflows::render_workflows(
        &mut buf,
        area,
        &[],
        &mut agent.workflows_view,
        0,
        &Default::default(),
    );
    let window = &agent.workflows_view.window;
    assert_eq!(window.shortcut_hits.len(), 1);
    let mouse = click(&buf, window, "esc close");
    agent.handle_input(&Event::Mouse(mouse), &ActionRegistry::defaults());
    assert!(!agent.show_workflows);
}

#[test]
fn connectors_footer_requests_open_without_launching_a_browser() {
    let _theme = crate::theme::cache::pin_theme();
    let mut agent = make_agent();
    let mut state = extensions::ExtensionsModalState::new(extensions::ExtensionsTab::McpServers);
    let area = Rect::new(0, 0, 36, 16);
    let mut buf = Buffer::empty(area);
    extensions::render_extensions_modal(&mut buf, area, &mut state, None, false, 0);
    let mouse = click(
        &buf,
        &state.window,
        extensions::MCP_SERVERS_OPEN_CONNECTORS_FOOTER,
    );
    agent.extensions_modal = Some(state);
    assert!(matches!(
        agent.handle_extensions_modal_mouse(&mouse),
        crate::app::app_view::InputOutcome::Action(
            crate::app::actions::Action::OpenManagedConnectors
        )
    ));
}

#[test]
fn extensions_footer_has_no_row_actions_on_loading_empty_or_error() {
    let _theme = crate::theme::cache::pin_theme();
    use extensions::{ExtensionsModalState, ExtensionsTab, TabDataState};
    for tab in [
        ExtensionsTab::Hooks,
        ExtensionsTab::Plugins,
        ExtensionsTab::Skills,
        ExtensionsTab::McpServers,
    ] {
        let mut empty = ExtensionsModalState::new(tab);
        empty.hooks_data = TabDataState::Loaded(aster_hooks_plugins_types::HooksListResponse {
            hooks: vec![],
            project_trusted: true,
            load_errors: vec![],
        });
        empty.plugins_data = TabDataState::Loaded(aster_hooks_plugins_types::PluginsListResponse {
            plugins: vec![],
        });
        empty.mcps_data = TabDataState::Loaded(vec![]);
        empty.skills_data = TabDataState::Loaded(vec![]);
        let mut failed = ExtensionsModalState::new(tab);
        failed.hooks_data = TabDataState::Error("offline".into());
        failed.plugins_data = TabDataState::Error("offline".into());
        failed.skills_data = TabDataState::Error("offline".into());
        failed.mcps_data = TabDataState::Error("offline".into());
        for mut state in [ExtensionsModalState::new(tab), empty, failed] {
            let area = Rect::new(0, 0, 36, 16);
            let mut buf = Buffer::empty(area);
            extensions::render_extensions_modal(&mut buf, area, &mut state, None, false, 0);
            let actions = extensions::extensions_action_keys(tab);
            let _ = click(&buf, &state.window, "Esc close");
            for hit in &state.window.shortcut_hits {
                if let Some(index) = hit.id.checked_sub(100) {
                    assert!(
                        matches!(actions[index].0, 'a' | 'r' | 'f'),
                        "{tab:?} {:?}",
                        actions[index]
                    );
                }
            }
        }
    }
}

#[test]
fn extensions_footer_confirmation_and_success_never_click_through() {
    use crate::app::{actions::Action, app_view::InputOutcome};
    use extensions::{
        ActionResultNotice, ConfirmationAction, ExtensionsModalState, ExtensionsTab, ModalMessage,
    };
    let _theme = crate::theme::cache::pin_theme();
    let area = Rect::new(0, 0, 36, 16);
    for label in ["Esc cancel", "y confirm", "Esc back", "Esc close"] {
        let mut agent = make_agent();
        let mut state = ExtensionsModalState::new(ExtensionsTab::McpServers);
        match label {
            "Esc close" => {
                state.result_notice = Some(ActionResultNotice {
                    message: "Server list refreshed".into(),
                    entry_index: None,
                    ticks_remaining: 20,
                })
            }
            "Esc back" => state.modal_message = Some(ModalMessage::Error("offline".into())),
            _ => {
                state.modal_message = Some(ModalMessage::Confirmation {
                    message: "Remove review?".into(),
                    action: ConfirmationAction::DeleteMcpServer {
                        server_name: "review".into(),
                    },
                    pending_entry_index: Some(1),
                })
            }
        }
        let mut buf = Buffer::empty(area);
        extensions::render_extensions_modal(&mut buf, area, &mut state, None, false, 0);
        let mouse = click(&buf, &state.window, label);
        agent.extensions_modal = Some(state);
        let result = agent.handle_extensions_modal_mouse(&mouse);
        match label {
            "y confirm" => assert!(
                matches!(result,InputOutcome::Action(Action::DeleteMcpServer{server_name}) if server_name=="review")
            ),
            "Esc close" => assert!(agent.extensions_modal.is_none()),
            _ => {
                assert!(matches!(result, InputOutcome::Changed));
                assert!(
                    agent
                        .extensions_modal
                        .as_ref()
                        .unwrap()
                        .modal_message
                        .is_none()
                );
            }
        }
    }
}

#[test]
fn extensions_footer_vim_search_can_exit_without_closing() {
    let _theme = crate::theme::cache::pin_theme();
    let area = Rect::new(0, 0, 36, 16);
    let mut agent = make_agent();
    agent.extensions_modal = Some(extensions::ExtensionsModalState::new(
        extensions::ExtensionsTab::Hooks,
    ));
    let vim = crate::appearance::cache::load_vim_mode();
    crate::appearance::cache::set_vim_mode(true);
    for (label, searching) in [("i search", true), ("Esc exit search", false)] {
        let state = agent.extensions_modal.as_mut().unwrap();
        let mut buf = Buffer::empty(area);
        extensions::render_extensions_modal(&mut buf, area, state, None, false, 0);
        let mouse = click(&buf, &state.window, label);
        agent.handle_extensions_modal_mouse(&mouse);
        assert_eq!(
            agent
                .extensions_modal
                .as_ref()
                .unwrap()
                .picker_state
                .search_active,
            searching
        );
    }
    crate::appearance::cache::set_vim_mode(vim);
}

#[test]
fn extension_validation_keeps_fields_in_place_and_marks_short_placeholders() {
    let _theme = crate::theme::cache::pin_theme();
    for (width, height) in [(36, 16), (40, 18), (60, 20), (80, 24), (108, 36)] {
        let area = Rect::new(0, 0, width, height);
        for (tab, entry, field) in [
            (
                extensions::ExtensionsTab::McpServers,
                "a add",
                "URL / Command",
            ),
            (extensions::ExtensionsTab::Plugins, "a install", "Source"),
            (extensions::ExtensionsTab::Hooks, "a add", "Path"),
            (
                extensions::ExtensionsTab::Marketplace,
                "a add source",
                "Source",
            ),
        ] {
            let mut agent = make_agent();
            agent.extensions_modal = Some(extensions::ExtensionsModalState::new(tab));
            let draw = |state: &mut extensions::ExtensionsModalState| {
                let mut buf = Buffer::empty(area);
                extensions::render_extensions_modal(&mut buf, area, state, None, false, 0);
                buf
            };
            let row = |buf: &Buffer, needle: &str| {
                (0..height).find(|&y| {
                    (0..width)
                        .map(|x| buf[(x, y)].symbol())
                        .collect::<String>()
                        .contains(needle)
                })
            };
            let state = agent.extensions_modal.as_mut().unwrap();
            let start = click(&draw(state), &state.window, entry);
            agent.handle_extensions_modal_mouse(&start);
            let state = agent.extensions_modal.as_mut().unwrap();
            let before = draw(state);
            let submit = click(&before, &state.window, "Enter submit");
            agent.handle_extensions_modal_mouse(&submit);
            let state = agent.extensions_modal.as_mut().unwrap();
            let after = draw(state);
            let label = row(&before, field).expect("field label");
            assert_eq!(row(&after, field), Some(label), "{tab:?} {width}×{height}");
            assert!(row(&after, &format!("Required: {field}")).is_some());
            if tab == extensions::ExtensionsTab::McpServers && width == 36 {
                let next = click(&after, &state.window, "Tab/Shift+Tab field");
                agent.handle_extensions_modal_mouse(&next);
                let second = draw(agent.extensions_modal.as_mut().unwrap());
                assert!(row(&second, "…").is_some());
                assert_eq!(row(&before, "Name"), row(&second, "Name"));
            }
        }
    }
}

#[test]
fn mcp_setup_mouse_selects_painted_choices_without_submitting() {
    use crate::views::mcps_modal::{McpSetupField, McpSetupOption};
    use crossterm::event::{MouseButton, MouseEvent};
    let _theme = crate::theme::cache::pin_theme();
    let mut agent = make_agent();
    let mut state = extensions::ExtensionsModalState::new(extensions::ExtensionsTab::McpServers);
    state.mcp_setup = Some(extensions::McpSetupFormState {
        server_name: "Test".into(),
        field: McpSetupField {
            id: "site".into(),
            label: "Site".into(),
            field_type: "select".into(),
            required: true,
            default: None,
            options: (0..24)
                .map(|i| McpSetupOption {
                    label: format!("Site {i}"),
                    value: i.to_string(),
                })
                .collect(),
        },
        selected: 23,
        error: Some("Retry".into()),
    });
    agent.extensions_modal = Some(state);
    for (w, h) in [(80, 24), (36, 12)] {
        let area = Rect::new(1, 2, w, h);
        let mut buf = Buffer::empty(area);
        let state = agent.extensions_modal.as_mut().unwrap();
        let setup = state.mcp_setup.as_mut().unwrap();
        setup.selected = 23;
        setup.error = Some("Retry".into());
        extensions::render_extensions_modal(&mut buf, area, state, None, false, 0);
        let row = |y| {
            (area.x..area.right())
                .map(|x| buf[(x, y)].symbol())
                .collect::<String>()
        };
        let y = (area.y..area.bottom())
            .find(|&y| row(y).contains("Site 22"))
            .expect("previous choice");
        assert!(row(y + 1).contains("❯ Site 23"));
        assert!(row(y + 2).contains("Retry"));
        let mut event = MouseEvent {
            kind: MouseEventKind::Down(MouseButton::Left),
            column: area.x + w / 2,
            row: y,
            modifiers: crossterm::event::KeyModifiers::NONE,
        };
        agent.handle_extensions_modal_mouse(&event);
        let state = agent.extensions_modal.as_mut().unwrap();
        let setup = state.mcp_setup.as_ref().unwrap();
        assert_eq!(setup.selected, 22);
        assert!(setup.error.is_none());
        extensions::render_extensions_modal(&mut buf, area, state, None, false, 0);
        let selected = (area.x..area.right())
            .map(|x| buf[(x, y)].symbol())
            .collect::<String>();
        assert!(selected.contains("❯ Site 22"));
        agent.handle_extensions_modal_mouse(&event);
        event.kind = MouseEventKind::ScrollDown;
        agent.handle_extensions_modal_mouse(&event);
        let state = agent.extensions_modal.as_mut().unwrap();
        assert_eq!(state.mcp_setup.as_ref().unwrap().selected, 23);
        let small = Rect::new(1, 2, 35, 11);
        extensions::render_extensions_modal(&mut buf, small, state, None, false, 0);
        event.kind = MouseEventKind::Down(MouseButton::Left);
        agent.handle_extensions_modal_mouse(&event);
        assert_eq!(
            agent
                .extensions_modal
                .as_ref()
                .unwrap()
                .mcp_setup
                .as_ref()
                .unwrap()
                .selected,
            23
        );
    }
}
