use std::sync::Arc;

use agent_client_protocol as acp;
use crossterm::event::{Event, KeyCode, KeyEvent, KeyModifiers};

use crate::actions::ActionRegistry;
use crate::app::agent_view::AgentPane;
use crate::app::agent_view::test_fixtures::make_agent;
use crate::views::modal::ActiveModal;

use crate::app::app_view::SessionPickerEntry;
fn entry(id: &str, summary: &str, repo: &str) -> SessionPickerEntry {
    SessionPickerEntry {
        id: id.into(),
        summary: summary.into(),
        first_prompt: None,
        updated_at: chrono::DateTime::UNIX_EPOCH,
        created_at: chrono::DateTime::UNIX_EPOCH,
        cwd: format!("/{repo}"),
        hostname: None,
        source: "local".into(),
        model_id: Some("fixture/gpt".into()),
        num_messages: 1,
        last_active_at: None,
        branch: None,
        repo_name: repo.into(),
        worktree_label: None,
        last_turn_summary: None,
        last_recap: None,
        session_kind: None,
        card_detail: None,
    }
}

#[test]
fn resume_preview_tracks_the_grouped_selection_and_folds_on_resize() {
    use ratatui::buffer::Buffer;
    use ratatui::layout::Rect;

    use crate::theme::Theme;

    let mut agent = make_agent();
    agent.session.cwd = "/fixture".into();
    let mut modal = crate::views::modal::session_picker_modal(None);
    let ActiveModal::SessionPicker { entries, state, .. } = &mut modal else {
        panic!("expected a session picker");
    };
    // In modal order, the input's second entry comes first after its repo header.
    *entries = Some(vec![
        entry("other-session-id", "其他会话", "elsewhere"),
        entry("fixture-session-id", "当前会话", "fixture"),
    ]);
    state.selected = 1;
    agent.active_modal = Some(modal);

    for (width, height, detail) in [(140, 40, true), (68, 18, false)] {
        let area = Rect::new(0, 0, width, height);
        let mut buffer = Buffer::empty(area);
        agent.draw_active_modal(area, &mut buffer, Theme::default(), false);
        let rows: Vec<String> = buffer
            .content()
            .chunks(width as usize)
            .map(|cells| cells.iter().map(|cell| cell.symbol()).collect())
            .collect();
        assert!(rows.iter().any(|line| line.contains("Resume session")));
        assert_eq!(
            rows.iter().any(|line| line.contains("fixture-session-id")),
            detail
        );
        assert!(!rows.iter().any(|line| line.contains("other-session-id")));
    }
}

/// Ctrl+M, then Enter on a reasoning model: the effort sub-menu opens on the model's default effort row.
#[test]
fn arg_picker_effort_phase_opens_on_default_row() {
    let mut agent = make_agent();
    let id = acp::ModelId::new(Arc::from("reasoning-x"));
    agent.session.models.available.insert(
        id.clone(),
        acp::ModelInfo::new(id, "Reasoning X").meta(
            serde_json::json!({ "supportsReasoningEffort": true, "reasoningEffort": "high", "reasoningEfforts": [{ "value":"low", "label":"low" },{ "value":"medium", "label":"medium" },{ "value":"high", "label":"high" },{ "value":"xhigh", "label":"xhigh" },{ "value":"max", "label":"max" }] })
                .as_object()
                .cloned(),
        ),
    );
    // Ctrl+M is the multiline toggle while the prompt is focused; the picker binding lives on the agent screen
    agent.set_active_pane(AgentPane::Scrollback, true);

    let registry = ActionRegistry::defaults();
    agent.handle_input(
        &Event::Key(KeyEvent::new(KeyCode::Char('m'), KeyModifiers::CONTROL)),
        &registry,
    );
    assert!(
        matches!(
            agent.active_modal.as_ref(),
            Some(ActiveModal::ArgPicker { command, args_query, .. })
                if command == "model" && args_query.is_empty()
        ),
        "Ctrl+M must open the /model picker in the model phase"
    );

    agent.handle_input(
        &Event::Key(KeyEvent::new(KeyCode::Enter, KeyModifiers::NONE)),
        &registry,
    );
    let Some(ActiveModal::ArgPicker {
        args_query,
        items,
        state,
        ..
    }) = agent.active_modal.as_ref()
    else {
        panic!("expected the /model picker to chain into the effort phase");
    };
    assert_eq!("Reasoning X ", args_query);
    // The shared effort dropdown now offers a "Use the model default" row first.
    assert_eq!(3, state.selected);
    assert_eq!(
        Some("Reasoning X high"),
        items.get(3).map(|item| item.insert_text.as_str())
    );
}

fn plain_model(id: &str, name: &str) -> (acp::ModelId, acp::ModelInfo) {
    let id = acp::ModelId::new(Arc::from(id));
    (id.clone(), acp::ModelInfo::new(id, name))
}

/// Ctrl+M opens the live `/model` popup. With an empty filter, Left/Right must
/// change the provider tab and the rows, not just move a cursor.
#[test]
fn model_picker_arrows_switch_provider_and_filter_rows() {
    let mut agent = make_agent();
    let (codex, codex_info) = plain_model("codex/glm", "codex · glm");
    let (grok, grok_info) = plain_model("grok/grok-4", "grok · grok-4");
    agent.session.models.available.insert(codex, codex_info);
    agent
        .session
        .models
        .available
        .insert(grok.clone(), grok_info);
    agent.session.models.current = Some(grok);
    agent.set_active_pane(AgentPane::Scrollback, true);

    let registry = ActionRegistry::defaults();
    agent.handle_input(
        &Event::Key(KeyEvent::new(KeyCode::Char('m'), KeyModifiers::CONTROL)),
        &registry,
    );

    let Some(ActiveModal::ArgPicker {
        command,
        items,
        window,
        ..
    }) = agent.active_modal.as_ref()
    else {
        panic!("Ctrl+M must open the model picker");
    };
    assert_eq!(command, "model");
    assert_eq!(
        window.active_tab, 1,
        "current grok model opens the grok tab"
    );
    assert!(
        items.iter().all(|item| item.match_text.contains("grok")),
        "opening tab must list only the current provider: {items:?}"
    );

    agent.handle_input(
        &Event::Key(KeyEvent::new(KeyCode::Left, KeyModifiers::NONE)),
        &registry,
    );
    let Some(ActiveModal::ArgPicker { items, window, .. }) = agent.active_modal.as_ref() else {
        panic!("picker must stay open after Left");
    };
    assert_eq!(window.active_tab, 0);
    assert_eq!(items.len(), 1);
    assert!(
        items[0].match_text.contains("codex"),
        "Left from grok wraps to codex, got {:?}",
        items[0].match_text
    );

    agent.handle_input(
        &Event::Key(KeyEvent::new(KeyCode::Right, KeyModifiers::NONE)),
        &registry,
    );
    let Some(ActiveModal::ArgPicker { items, window, .. }) = agent.active_modal.as_ref() else {
        panic!("picker must stay open after Right");
    };
    assert_eq!(window.active_tab, 1);
    assert!(items.iter().all(|item| item.match_text.contains("grok")));
}

/// The effort phase must offer the aster budget levels advertised on model meta,
/// with `high` highlighted when that level is the model default.
#[test]
fn model_picker_effort_phase_lists_aster_budget_levels() {
    let mut agent = make_agent();
    let id = acp::ModelId::new(Arc::from("codex/glm"));
    let efforts = ["low", "medium", "high", "xhigh", "max"]
        .into_iter()
        .map(|level| {
            serde_json::json!({
                "value": level,
                "id": level,
                "label": level,
                "default": level == "high",
            })
        })
        .collect::<Vec<_>>();
    agent.session.models.available.insert(
        id.clone(),
        acp::ModelInfo::new(id, "codex · glm").meta(
            serde_json::json!({
                "supportsReasoningEffort": true,
                "reasoningEffort": "high",
                "reasoningEfforts": efforts,
            })
            .as_object()
            .cloned(),
        ),
    );
    let (other, info) = plain_model("other/model", "Other model");
    agent.session.models.available.insert(other, info);
    agent.set_active_pane(AgentPane::Scrollback, true);

    let registry = ActionRegistry::defaults();
    agent.handle_input(
        &Event::Key(KeyEvent::new(KeyCode::Char('m'), KeyModifiers::CONTROL)),
        &registry,
    );
    let area = ratatui::layout::Rect::new(0, 0, 80, 24);
    let mut buf = ratatui::buffer::Buffer::empty(area);
    agent.draw_active_modal(area, &mut buf, crate::theme::Theme::current(), false);
    assert!(
        matches!(&agent.active_modal, Some(ActiveModal::ArgPicker {window,..}) if window.tab_rects.iter().flatten().count()==2)
    );
    agent.handle_input(
        &Event::Key(KeyEvent::new(KeyCode::Enter, KeyModifiers::NONE)),
        &registry,
    );

    agent.draw_active_modal(area, &mut buf, crate::theme::Theme::current(), false);
    assert!(
        matches!(&agent.active_modal, Some(ActiveModal::ArgPicker {window,..}) if window.tab_rects.is_empty())
    );
    let Some(ActiveModal::ArgPicker { items, state, .. }) = agent.active_modal.as_ref() else {
        panic!("Enter on a reasoning model must open the effort phase");
    };
    let shown: Vec<&str> = items.iter().map(|item| item.display.as_str()).collect();
    assert_eq!(shown, ["Default", "low", "medium", "high", "xhigh", "max"]);
    assert_eq!(state.selected, 3, "high is the advertised default row");
    assert_eq!(items[3].insert_text, "codex · glm high");
}

#[test]
fn model_footer_clicks_follow_focus_and_edit_mode() {
    use crate::views::model_config::{ConfigDraft, ModelConfigState, render_model_config};
    use crossterm::event::{MouseButton, MouseEvent, MouseEventKind};
    use ratatui::{buffer::Buffer, layout::Rect};

    let _theme = crate::theme::cache::pin_theme();
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("模型 test.acl");
    let source = "providers \"fixture\" {\n  models \"gpt\" {}\n}\n";
    std::fs::write(&path, source).unwrap();
    let mut agent = make_agent();
    agent.active_modal = Some(ActiveModal::ModelConfig {
        state: Box::new(ModelConfigState::from_draft(ConfigDraft::load(
            path.clone(),
        ))),
    });
    let registry = ActionRegistry::defaults();
    for label in [
        "enter models",
        "space toggle",
        "enter edit",
        "esc cancel",
        "a add model",
        "enter apply",
        "x remove",
        "s save",
        "esc close",
    ] {
        let Some(ActiveModal::ModelConfig { state }) = &mut agent.active_modal else {
            panic!("closed before {label}");
        };
        let area = Rect::new(2, 1, 36, 16);
        let mut buf = Buffer::empty(area);
        render_model_config(&mut buf, area, state, false);
        assert!(
            buf.content().iter().any(|cell| cell.symbol() == ">"),
            "missing focus before {label}"
        );
        if state.is_editing() {
            assert_eq!(state.window.shortcut_hits.len(), 2);
        }
        if label == "s save" {
            assert_eq!(state.draft.providers[0].models.len(), 1);
            assert!(!state.draft.providers[0].models[0].tool_call);
        }
        let hit = state
            .window
            .shortcut_hits
            .iter()
            .find(|hit| {
                (hit.rect.x..hit.rect.right())
                    .map(|x| buf[(x, hit.rect.y)].symbol())
                    .collect::<String>()
                    == label
            })
            .unwrap_or_else(|| panic!("missing {label}"));
        assert!(hit.clickable);
        let click = MouseEvent {
            kind: MouseEventKind::Down(MouseButton::Left),
            column: hit.rect.right() - 1,
            row: hit.rect.y,
            modifiers: KeyModifiers::NONE,
        };
        agent.handle_modal_mouse_with_registry(&click, &registry);
    }
    assert!(agent.active_modal.is_none());
    assert!(!ConfigDraft::load(path).providers[0].models[0].tool_call);
}

#[test]
fn settings_footer_clears_the_filter_before_closing() {
    use crate::settings::{PagerLocalSnapshot, SettingsRegistry};
    use crate::views::settings_modal::{
        SettingsModalMode, SettingsModalState, render_settings_modal,
    };
    use aster_shell::agent::config::UiConfig;
    use ratatui::{buffer::Buffer, layout::Rect};
    let _theme = crate::theme::cache::pin_theme();
    let previous = crate::appearance::cache::load_vim_mode();
    for (vim, search) in [(false, "/ search"), (true, "i search")] {
        crate::appearance::cache::set_vim_mode(vim);
        let mut agent = make_agent();
        let registry = ActionRegistry::defaults();
        agent.active_modal = Some(ActiveModal::Settings {
            state: Box::new(SettingsModalState::new(
                Arc::new(SettingsRegistry::defaults()),
                UiConfig::default(),
                PagerLocalSnapshot::default(),
            )),
        });
        for label in [search, "Backspace edit", "Esc clear", "F2/Esc close"] {
            let Some(ActiveModal::Settings { state }) = &mut agent.active_modal else {
                panic!("closed before {label}")
            };
            match label {
                "Backspace edit" => {
                    assert!(matches!(state.mode(), SettingsModalMode::FilterFocused));
                    state.set_query("ab");
                }
                "Esc clear" => assert_eq!(state.query(), "a"),
                "F2/Esc close" => assert!(state.query().is_empty()),
                _ => {}
            }
            let area = Rect::new(2, 1, 36, 16);
            let mut buf = Buffer::empty(area);
            render_settings_modal(&mut buf, area, state, false, None);
            let event = crate::views::modal_window::footer_tests::click(&buf, &state.window, label);
            agent.handle_modal_mouse_with_registry(&event, &registry);
        }
        assert!(agent.active_modal.is_none());
    }
    crate::appearance::cache::set_vim_mode(previous);
}

#[test]
fn short_picker_exposes_entries_and_routes_footer_clicks() {
    use crate::app::{actions::Action, app_view::InputOutcome};
    use crate::views::modal_window::footer_tests::click;
    use ratatui::{buffer::Buffer, layout::Rect};
    let mut agent = make_agent();
    let registry = ActionRegistry::defaults();
    let area = Rect::new(0, 0, 36, 16);
    agent.active_modal = Some(crate::views::modal::howto_list_modal(None));
    for label in ["Enter select", "Esc back", "Esc close"] {
        let mut buf = Buffer::empty(area);
        agent.draw_active_modal(area, &mut buf, crate::theme::Theme::current(), false);
        let window = match agent.active_modal.as_ref().unwrap() {
            ActiveModal::DocPicker { window, .. } | ActiveModal::DocViewer { window, .. } => window,
            _ => panic!("unexpected guide state"),
        };
        agent.handle_modal_mouse_with_registry(&click(&buf, window, label), &registry);
    }
    assert!(agent.active_modal.is_none());
    agent.active_modal = Some(crate::views::modal::session_picker_modal(None));
    if let Some(ActiveModal::SessionPicker {
        entries,
        loading,
        state,
        ..
    }) = &mut agent.active_modal
    {
        *entries = Some(vec![entry("session", "Visible entry", "fixture")]);
        *loading = false;
        state.selected = 1;
        state.search_active = false;
    }
    let mut original_area = None;
    for label in [
        "/ search",
        "Esc list",
        "f filter",
        "d delete",
        "n cancel",
        "d delete",
        "y confirm delete",
    ] {
        let mut buf = Buffer::empty(area);
        agent.draw_active_modal(area, &mut buf, crate::theme::Theme::current(), false);
        let Some(ActiveModal::SessionPicker { window, state, .. }) = &agent.active_modal else {
            panic!("picker closed")
        };
        assert!(
            buf.content()
                .iter()
                .map(|cell| cell.symbol())
                .collect::<String>()
                .contains("Visible entry")
        );
        let popup = window.popup_area.expect("visible picker");
        assert_eq!(*original_area.get_or_insert(popup), popup);
        assert_eq!(state.search_active, label == "Esc list");
        let outcome =
            agent.handle_modal_mouse_with_registry(&click(&buf, window, label), &registry);
        match label {
            "f filter" => assert!(matches!(
                outcome,
                InputOutcome::Action(Action::CycleSessionSourceFilter)
            )),
            "y confirm delete" => assert!(
                matches!(outcome,InputOutcome::Action(Action::DeleteSession{session_id,..}) if session_id=="session")
            ),
            _ => assert!(matches!(outcome, InputOutcome::Changed)),
        }
    }
}

#[test]
fn short_note_keeps_controls_near_the_text_in_a_tall_terminal() {
    use crate::views::modal_window::{ModalWindowState, footer_tests::click};
    use ratatui::{buffer::Buffer, layout::Rect};
    let mut agent = make_agent();
    agent.active_modal = Some(ActiveModal::RememberNoteReview {
        raw_content: "Initial".into(),
        enhanced_content: Some("**Revised**".into()),
        showing_enhanced: false,
        scroll: 0,
        window: ModalWindowState::new(),
        cached_lines: None,
        cwd: "/fixture".into(),
        agent_id: crate::app::agent::AgentId(1),
        rewrite_nonce: 1,
    });
    let narrow = Rect::new(0, 0, 26, 18);
    let mut initial = None;
    for label in ["Tab enhanced", "Tab original"] {
        let mut buf = Buffer::empty(narrow);
        agent.draw_active_modal(narrow, &mut buf, crate::theme::Theme::current(), true);
        let Some(ActiveModal::RememberNoteReview { window, .. }) = &agent.active_modal else {
            panic!("missing note")
        };
        let mouse = click(&buf, window, label);
        let position = (window.popup_area, mouse.column, mouse.row);
        assert_eq!(*initial.get_or_insert(position), position);
        agent.handle_modal_mouse_with_registry(&mouse, &ActionRegistry::defaults());
    }
    let area = Rect::new(0, 0, 120, 40);
    for (text, label) in [
        ("Initial", "Tab enhanced"),
        ("Revised", "Tab original"),
        ("Initial", "Esc cancel"),
    ] {
        let mut buf = Buffer::empty(area);
        agent.draw_active_modal(area, &mut buf, crate::theme::Theme::current(), false);
        let Some(ActiveModal::RememberNoteReview { window, .. }) = &agent.active_modal else {
            panic!("missing note")
        };
        assert!(!window.shortcut_hits.iter().any(|hit| matches!(
            hit.id,
            crate::views::modal_window::footer_key::UP
                | crate::views::modal_window::footer_key::DOWN
        )));
        let line = buf
            .content()
            .chunks(area.width as usize)
            .position(|row| {
                row.iter()
                    .map(|c| c.symbol())
                    .collect::<String>()
                    .contains(text)
            })
            .expect("note body");
        let mouse = click(&buf, window, label);
        assert!((2..=3).contains(&(mouse.row as usize - line)));
        agent.handle_modal_mouse_with_registry(&mouse, &ActionRegistry::defaults());
    }
    assert!(agent.active_modal.is_none());
}

#[test]
fn memory_note_arrows_track_the_rendered_scroll_limits() {
    use crate::views::modal_window::{ModalWindowState, footer_key, footer_tests::click};
    use ratatui::{buffer::Buffer, layout::Rect};
    let mut agent = make_agent();
    agent.active_modal = Some(ActiveModal::RememberNoteReview {
        raw_content: "one line\n\n".repeat(50),
        enhanced_content: None,
        showing_enhanced: false,
        scroll: 0,
        window: ModalWindowState::new(),
        cached_lines: None,
        cwd: "/fixture".into(),
        agent_id: crate::app::agent::AgentId(1),
        rewrite_nonce: 1,
    });
    let area = Rect::new(0, 0, 48, 22);
    for (offset, label) in [(0, "↓"), (1, "↑"), (0, "↓")] {
        let mut buf = Buffer::empty(area);
        agent.draw_active_modal(area, &mut buf, crate::theme::Theme::current(), false);
        let Some(ActiveModal::RememberNoteReview { window, scroll, .. }) = &agent.active_modal
        else {
            panic!("missing note")
        };
        assert_eq!(*scroll, offset);
        let up = window
            .shortcut_hits
            .iter()
            .find(|hit| hit.id == footer_key::UP)
            .unwrap();
        assert_eq!(up.clickable, offset > 0);
        let mouse = click(&buf, window, label);
        agent.handle_modal_mouse_with_registry(&mouse, &ActionRegistry::defaults());
    }
    let Some(ActiveModal::RememberNoteReview {
        raw_content,
        cached_lines,
        scroll,
        ..
    }) = &mut agent.active_modal
    else {
        panic!("missing note")
    };
    *raw_content = "first\n\nlast".into();
    *cached_lines = None;
    *scroll = 0;

    for (height, offset, button) in [
        (6, 0, Some("↓")),
        (6, 1, None),
        (20, 0, None),
        (6, 0, Some("↓")),
    ] {
        let area = Rect::new(0, 0, 22, height);
        let mut buf = Buffer::empty(area);
        agent.draw_active_modal(area, &mut buf, crate::theme::Theme::current(), true);
        let Some(ActiveModal::RememberNoteReview { window, scroll, .. }) = &agent.active_modal
        else {
            panic!("missing note")
        };
        assert_eq!(*scroll, offset);
        for (key, enabled) in [
            (footer_key::DOWN, button.is_some()),
            (footer_key::UP, offset > 0),
        ] {
            let hit = window.shortcut_hits.iter().find(|hit| hit.id == key);
            assert_eq!(hit.is_some(), height == 6);
            assert_eq!(hit.is_some_and(|hit| hit.clickable), enabled);
        }
        if let Some(label) = button {
            let mouse = click(&buf, window, label);
            agent.handle_modal_mouse_with_registry(&mouse, &ActionRegistry::defaults());
        }
    }
}

#[test]
fn memory_toggle_waits_for_the_reply_and_restores_actions_on_failure() {
    use crate::app::{actions::Action, app_view::InputOutcome};
    use crate::views::{memory_modal::MemoryModalState, modal_window::footer_tests::click};
    use ratatui::{buffer::Buffer, layout::Rect};

    let _theme = crate::theme::cache::pin_theme();
    let registry = ActionRegistry::defaults();
    for compact in [false, true] {
        for enabled in [true, false] {
            let mut agent = make_agent();
            let mut memory = MemoryModalState::new(Vec::new());
            memory.memory_enabled = enabled;
            agent.active_modal = Some(ActiveModal::MemoryBrowser {
                state: Box::new(memory),
            });
            let area = Rect::new(1, 2, 32, 12);
            let toggle = if enabled { "t turn off" } else { "t turn on" };
            for label in [toggle, "^F fullscreen", "^F normal", "Esc close"] {
                let mut buf = Buffer::empty(area);
                agent.draw_active_modal(area, &mut buf, crate::theme::Theme::current(), compact);
                let Some(ActiveModal::MemoryBrowser { state }) = &agent.active_modal else {
                    panic!("closed before {label}");
                };
                if label.starts_with("^F") {
                    assert!(
                        state
                            .window
                            .shortcut_hits
                            .iter()
                            .all(|hit| hit.id != crate::views::modal_window::footer_key::TOGGLE)
                    );
                }
                if label == "Esc close" {
                    assert_eq!(state.memory_enabled, enabled);
                    let _restored = click(&buf, &state.window, toggle);
                }
                let event = click(&buf, &state.window, label);
                let outcome = agent.handle_modal_mouse_with_registry(&event, &registry);
                match label {
                    "^F fullscreen" => assert!(matches!(
                        outcome,
                        InputOutcome::Action(Action::PersistMemoryFullscreen(true))
                    )),
                    "^F normal" => {
                        assert!(matches!(
                            outcome,
                            InputOutcome::Action(Action::PersistMemoryFullscreen(false))
                        ));
                        let Some(ActiveModal::MemoryBrowser { state }) = &mut agent.active_modal
                        else {
                            panic!("lost memory modal");
                        };
                        state.apply_toggle_result(Err("Could not change memory.".into()));
                    }
                    "Esc close" => assert!(agent.active_modal.is_none()),
                    _ => assert!(
                        matches!(outcome, InputOutcome::Action(Action::MemoryToggle { enabled: next }) if next != enabled)
                    ),
                }
            }
        }
    }
}

#[test]
fn crowded_provider_tabs_page_by_mouse_without_covering_models() {
    use crossterm::event::{MouseButton, MouseEvent, MouseEventKind};
    use ratatui::{buffer::Buffer, layout::Rect};
    let mut agent = make_agent();
    let registry = ActionRegistry::defaults();
    for provider in 0..12 {
        let (id, info) = plain_model(
            &format!("provider-{provider:02}/one"),
            &format!("Model {provider:02}"),
        );
        if provider == 0 {
            agent.session.models.current = Some(id.clone());
        }
        agent.session.models.available.insert(id, info);
    }
    agent.set_active_pane(AgentPane::Scrollback, true);
    agent.handle_input(
        &Event::Key(KeyEvent::new(KeyCode::Char('m'), KeyModifiers::CONTROL)),
        &registry,
    );
    let mut expected = 0;
    for (w, h, arrow) in [
        (32, 12, "↓"),
        (32, 10, "↓"),
        (32, 10, "↑"),
        (32, 12, "↑"),
        (120, 40, ""),
    ] {
        let area = Rect::new(2, 1, w, h);
        let mut buf = Buffer::empty(area);
        agent.draw_active_modal(area, &mut buf, crate::theme::Theme::current(), false);
        let Some(ActiveModal::ArgPicker {
            state,
            items,
            window,
            ..
        }) = &agent.active_modal
        else {
            panic!("expected model picker");
        };
        assert_eq!(window.active_tab, expected);
        assert_eq!(items[0].match_text, format!("Model {expected:02}"));
        let active = window.tab_rects[expected].unwrap();
        assert_eq!(buf[(active.x, active.y)].symbol(), "p");
        let hits = state.hit_areas.as_ref().unwrap();
        assert!(!hits.item_rects.is_empty());
        assert!(
            window
                .tab_rects
                .iter()
                .flatten()
                .all(|tab| tab.bottom() <= hits.search_bar.y)
        );
        if arrow.is_empty() {
            assert!(window.tab_rects.iter().all(Option::is_some));
            break;
        }
        let (index, rect) = window
            .tab_rects
            .iter()
            .enumerate()
            .find_map(|(i, hit)| {
                hit.filter(|rect| buf[(rect.x, rect.y)].symbol() == arrow)
                    .map(|rect| (i, rect))
            })
            .expect("adjacent provider page");
        assert_eq!(buf[(active.x - 1, active.y)].symbol(), " ");
        assert_ne!(index, expected);
        expected = index;
        agent.handle_modal_mouse_with_registry(
            &MouseEvent {
                kind: MouseEventKind::Down(MouseButton::Left),
                column: rect.x,
                row: rect.y,
                modifiers: KeyModifiers::NONE,
            },
            &registry,
        );
    }
}

#[test]
fn model_picker_stays_sized_to_largest_provider_while_filtering() {
    use crate::views::modal_window::footer_key;
    use ratatui::{buffer::Buffer, layout::Rect};
    for compact in [false, true] {
        let mut agent = make_agent();
        let registry = ActionRegistry::defaults();
        for name in ["a/one", "b/two", "b/three", "b/four"] {
            let (id, info) = plain_model(name, name);
            agent.session.models.available.insert(id, info);
        }
        agent.set_active_pane(AgentPane::Scrollback, true);
        let area = Rect::new(0, 0, 120, 40);
        let mut popup = None;
        for (key, count) in [
            (KeyEvent::new(KeyCode::Char('m'), KeyModifiers::CONTROL), 1),
            (KeyEvent::new(KeyCode::Right, KeyModifiers::NONE), 3),
            (KeyEvent::new(KeyCode::Char('z'), KeyModifiers::NONE), 0),
        ] {
            agent.handle_input(&Event::Key(key), &registry);
            let mut buf = Buffer::empty(area);
            agent.draw_active_modal(area, &mut buf, crate::theme::Theme::current(), compact);
            let Some(ActiveModal::ArgPicker {
                state,
                window,
                items,
                ..
            }) = &agent.active_modal
            else {
                panic!("model picker closed")
            };
            let rect = window.popup_area.unwrap();
            assert!(rect.height <= 12);
            assert_eq!(*popup.get_or_insert(rect), rect);
            assert_eq!(items.len(), count);
            assert_eq!(state.hit_areas.as_ref().unwrap().item_rects.len(), count);
            let select = window
                .shortcut_hits
                .iter()
                .find(|hit| hit.id == footer_key::ENTER)
                .unwrap();
            assert_eq!(select.clickable, count > 0);
            for hit in &window.shortcut_hits {
                if matches!(hit.id, footer_key::UP | footer_key::DOWN) {
                    assert_eq!(hit.clickable, count > 1);
                }
            }
        }
    }
}

#[test]
fn tiny_pickers_keep_selection_and_search_clear_of_footer_after_click() {
    use crate::views::{
        modal,
        modal_window::{ModalWindowState, footer_tests::click},
        picker::PickerState,
        shortcuts_help as sh,
    };
    use ratatui::{buffer::Buffer, layout::Rect};
    let _guard = crate::theme::cache::pin_theme();
    let registry = ActionRegistry::defaults();
    for compact in [false, true] {
        let mut agent = make_agent();
        let entries = sh::build_entries(&[], &registry, false);
        let help = ActiveModal::ShortcutsHelp {
            state: sh::build_initial_picker_state(&entries),
            entries,
            window: ModalWindowState::new(),
            filter_active: false,
            collapsed_sections: sh::default_collapsed(),
            expanded_ids: Default::default(),
            mode: sh::ShortcutsHelpMode::Browse,
        };
        let commands = ActiveModal::CommandPalette {
            entries: modal::default_palette_entries(
                agent.sharing_enabled,
                &agent.prompt.slash_controller,
            ),
            state: PickerState::input_active(),
            window: ModalWindowState::new(),
        };
        for dialog in [commands, help, modal::howto_list_modal(None)] {
            agent.active_modal = Some(dialog);
            let area = Rect::new(0, 0, 24, 8);
            let mut previous = None;
            for _ in 0..2 {
                let mut buf = Buffer::empty(area);
                agent.draw_active_modal(area, &mut buf, crate::theme::Theme::current(), compact);
                let (state, window) = match agent.active_modal.as_ref().unwrap() {
                    ActiveModal::CommandPalette { state, window, .. }
                    | ActiveModal::ShortcutsHelp { state, window, .. }
                    | ActiveModal::DocPicker { state, window, .. } => (state, window),
                    _ => panic!("picker closed"),
                };
                let hit = state.hit_areas.as_ref().unwrap();
                assert!(hit.entry_indices.contains(&state.selected));
                for button in &window.shortcut_hits {
                    assert!(hit.search_bar.intersection(button.rect).is_empty());
                    assert!(
                        hit.item_rects
                            .iter()
                            .all(|row| row.intersection(button.rect).is_empty())
                    );
                }
                if let Some(old) = previous {
                    assert_ne!(old, state.selected);
                    break;
                }
                previous = Some(state.selected);
                agent.handle_modal_mouse_with_registry(&click(&buf, window, "↓"), &registry);
            }
        }
    }
}

#[test]
fn picker_navigation_stays_on_one_row_at_the_separator_boundary() {
    use crate::views::modal_window::{Shortcut, shortcuts_rows_needed};
    let controls = ["↑", "↓", "Enter", "Esc"].map(|label| Shortcut {
        label,
        clickable: true,
        id: 0,
    });
    for width in 20..=25 {
        assert_eq!(shortcuts_rows_needed(&controls, width), 1, "width={width}");
    }
}

#[test]
fn tiny_markdown_dialogs_show_text_below_the_heading() {
    use crate::views::modal_window::ModalWindowState;
    use ratatui::{buffer::Buffer, layout::Rect};
    let mut agent = make_agent();
    let text = "## Title\n\nVisible body";
    for dialog in [
        ActiveModal::DocViewer {
            title: "Guide".into(),
            content: text.into(),
            scroll: 0,
            window: ModalWindowState::new(),
            cached_lines: None,
            previous_palette: None,
            standalone: true,
        },
        ActiveModal::RememberNoteReview {
            raw_content: text.into(),
            enhanced_content: Some("Revised".into()),
            showing_enhanced: false,
            scroll: 0,
            window: ModalWindowState::new(),
            cached_lines: None,
            cwd: "/fixture".into(),
            agent_id: crate::app::agent::AgentId(1),
            rewrite_nonce: 1,
        },
    ] {
        agent.active_modal = Some(dialog);
        for compact in [false, true] {
            let area = Rect::new(0, 0, 24, 8);
            let mut buf = Buffer::empty(area);
            agent.draw_active_modal(area, &mut buf, crate::theme::Theme::current(), compact);
            let screen = buf
                .content()
                .iter()
                .map(|cell| cell.symbol())
                .collect::<String>();
            assert!(screen.contains("Visible body"), "{screen}");
            assert!(screen.contains("Esc"));
        }
    }
}

#[test]
fn tall_dialogs_keep_short_content_near_actions_without_clipping_long_documents() {
    use crate::views::{
        modal,
        modal_window::{ModalWindowState, footer_tests::click},
    };
    use ratatui::{buffer::Buffer, layout::Rect};
    let _guard = crate::theme::cache::pin_theme();
    let mut agent = make_agent();
    let area = Rect::new(0, 0, 120, 40);
    for compact in [false, true] {
        for dialog in [
            modal::session_picker_modal(None),
            ActiveModal::DocViewer {
                title: "Guide".into(),
                content: "Visible".into(),
                scroll: 0,
                window: ModalWindowState::new(),
                cached_lines: None,
                previous_palette: None,
                standalone: true,
            },
            ActiveModal::RememberNoteReview {
                raw_content: "Visible".into(),
                enhanced_content: Some("Revised".into()),
                showing_enhanced: false,
                scroll: 0,
                window: ModalWindowState::new(),
                cached_lines: None,
                cwd: "/fixture".into(),
                agent_id: crate::app::agent::AgentId(1),
                rewrite_nonce: 1,
            },
        ] {
            agent.active_modal = Some(dialog);
            let mut buf = Buffer::empty(area);
            agent.draw_active_modal(area, &mut buf, crate::theme::Theme::current(), compact);
            let (window, expected) = match agent.active_modal.as_ref().unwrap() {
                ActiveModal::DocViewer { window, .. }
                | ActiveModal::RememberNoteReview { window, .. } => (window, "Visible"),
                ActiveModal::SessionPicker { window, .. } => (window, "Loading"),
                _ => panic!("unexpected dialog"),
            };
            let rect = window.popup_area.unwrap();
            assert!(rect.height <= 12, "{expected} {rect:?}");
            let screen = buf
                .content()
                .iter()
                .map(|cell| cell.symbol())
                .collect::<String>();
            assert!(screen.contains(expected));
            for hit in &window.shortcut_hits {
                assert_eq!(hit.rect.intersection(rect), hit.rect);
            }
        }
        agent.active_modal = Some(ActiveModal::DocViewer {
            title: "Guide".into(),
            content: "Long paragraph\n\n".repeat(90),
            scroll: 0,
            window: ModalWindowState::new(),
            cached_lines: None,
            previous_palette: None,
            standalone: true,
        });
        let mut buf = Buffer::empty(area);
        agent.draw_active_modal(area, &mut buf, crate::theme::Theme::current(), compact);
        let Some(ActiveModal::DocViewer { window, .. }) = agent.active_modal.as_ref() else {
            panic!("missing guide")
        };
        assert_eq!(
            window.popup_area.unwrap().height,
            if compact { 40 } else { 32 }
        );
        agent.handle_modal_mouse_with_registry(
            &click(&buf, window, "↓"),
            &ActionRegistry::defaults(),
        );
        assert!(matches!(
            agent.active_modal,
            Some(ActiveModal::DocViewer { scroll: 1.., .. })
        ));
    }
}

#[test]
fn model_body_clicks_change_only_the_visible_draft() {
    use crate::views::model_config::{ConfigDraft, ModelConfigState, render_model_config};
    use crossterm::event::{MouseButton, MouseEvent, MouseEventKind};
    use ratatui::{buffer::Buffer, layout::Rect};

    let _theme = crate::theme::cache::pin_theme();
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("模型 test.acl");
    let source = "providers \"fixture\" {\n  models \"gpt\" {}\n}\n";
    std::fs::write(&path, source).unwrap();
    let registry = ActionRegistry::defaults();
    let mut agent = make_agent();
    agent.active_modal = Some(ActiveModal::ModelConfig {
        state: Box::new(ModelConfigState::from_draft(ConfigDraft::load(
            path.clone(),
        ))),
    });
    let area = Rect::new(3, 2, 100, 32);
    for label in [
        "[ ] Codex",
        "tools on",
        "tools off",
        "+ Add provider",
        "+ Add model",
        "+ Add provider",
    ] {
        let Some(ActiveModal::ModelConfig { state }) = &mut agent.active_modal else {
            panic!()
        };
        let mut buf = Buffer::empty(area);
        render_model_config(&mut buf, area, state, false);
        let (column, row) = (area.y..area.bottom())
            .find_map(|y| {
                (area.x..=area.right() - label.len() as u16).find_map(|x| {
                    label
                        .chars()
                        .enumerate()
                        .all(|(i, c)| buf[(x + i as u16, y)].symbol() == c.to_string())
                        .then_some((x + label.len() as u16 - 1, y))
                })
            })
            .unwrap_or_else(|| panic!("missing {label}"));
        let mut click = MouseEvent {
            kind: MouseEventKind::Down(MouseButton::Right),
            column,
            row,
            modifiers: KeyModifiers::NONE,
        };
        agent.handle_modal_mouse_with_registry(&click, &registry);
        click.kind = MouseEventKind::Down(MouseButton::Left);
        agent.handle_modal_mouse_with_registry(&click, &registry);
        agent.handle_modal_mouse_with_registry(&click, &registry);
        let Some(ActiveModal::ModelConfig { state }) = &agent.active_modal else {
            panic!()
        };
        match label {
            "[ ] Codex" => assert_eq!(state.draft.import_accounts.len(), 1),
            "tools on" => assert!(!state.draft.providers[0].models[0].tool_call),
            "tools off" => assert!(state.draft.providers[0].models[0].tool_call),
            "+ Add provider" => assert_eq!(state.draft.providers.len(), 2),
            _ => {
                assert_eq!(state.draft.providers[1].models.len(), 1);
                assert!(state.is_editing());
            }
        }
    }
    assert_eq!(std::fs::read_to_string(path).unwrap(), source);
}

#[test]
fn compact_picker_titles_fit_and_restore_after_resize() {
    use crate::views::modal;
    use ratatui::{buffer::Buffer, layout::Rect};
    let _theme = crate::theme::cache::pin_theme();
    let mut agent = make_agent();
    for (dialog, full, short) in [
        (
            modal::session_picker_modal(None),
            "Resume session",
            "Resume",
        ),
        (modal::howto_list_modal(None), "How-to Guides", "Guides"),
    ] {
        agent.active_modal = Some(dialog);
        let boundary = full.len() as u16 + 12;
        for width in [boundary, 20, boundary - 1, boundary] {
            let area = Rect::new(2, 1, width, 18);
            let mut buf = Buffer::empty(area);
            agent.draw_active_modal(area, &mut buf, crate::theme::Theme::current(), true);
            let expected = if width >= boundary { full } else { short };
            let title = buf
                .content()
                .chunks(usize::from(width))
                .map(|row| row.iter().map(|c| c.symbol()).collect::<String>())
                .find(|s| s.contains('┌'))
                .unwrap();
            assert!(
                title.contains(expected) && !title.contains('…'),
                "{width}: {title}"
            );
        }
    }
}

#[test]
fn compact_argument_picker_keeps_distinguishing_suffixes() {
    use crate::slash::command::ArgItem;
    use crate::views::{modal_window::ModalWindowState, picker::PickerState};
    use ratatui::{buffer::Buffer, layout::Rect};
    let _theme = crate::theme::cache::pin_theme();
    let mut agent = make_agent();
    for (command, labels, description) in [
        ("theme", ["aster-night", "aster-day"], "(active)"),
        ("model", ["mock/gpt", "mock/alt"], "From provider"),
    ] {
        let items: Vec<_> = labels
            .iter()
            .enumerate()
            .map(|(i, label)| ArgItem {
                display: label.to_string(),
                match_text: label.to_string(),
                insert_text: label.to_string(),
                description: if i == 0 || command == "model" {
                    description.into()
                } else {
                    String::new()
                },
            })
            .collect();
        agent.active_modal = Some(ActiveModal::ArgPicker {
            command: command.into(),
            args_query: String::new(),
            original_items: items.clone(),
            items,
            state: PickerState::input_active(),
            previous_palette: None,
            window: ModalWindowState::new(),
        });
        for width in [20, 88, 21] {
            let area = Rect::new(0, 0, width, 18);
            let mut buf = Buffer::empty(area);
            agent.draw_active_modal(area, &mut buf, crate::theme::Theme::current(), true);
            let visible: String = buf.content().iter().map(|c| c.symbol()).collect();
            for label in labels {
                assert!(visible.contains(label), "{label} {width}: {visible}");
            }
            if command == "theme" && width == 88 {
                let Some(ActiveModal::ArgPicker { window, .. }) = &agent.active_modal else {
                    panic!("missing theme picker");
                };
                assert!(window.popup_area.unwrap().height <= 10);
            }
            if command == "theme" || width == 88 {
                assert!(
                    visible.contains(description),
                    "{description} {width}: {visible}"
                );
            }
        }
    }
}

#[test]
fn compact_commands_distinguish_worktree_and_keep_guide_choices_visible() {
    use crate::views::{modal, modal_window::ModalWindowState, picker::PickerState};
    use ratatui::{buffer::Buffer, layout::Rect};
    let _guard = crate::theme::cache::pin_theme();
    let mut agent = make_agent();
    let area = Rect::new(1, 2, 20, 14);
    let commands = ActiveModal::CommandPalette {
        entries: modal::default_palette_entries(
            agent.sharing_enabled,
            &agent.prompt.slash_controller,
        ),
        state: PickerState::input_active(),
        window: ModalWindowState::new(),
    };
    for (dialog, names) in [
        (commands, ["New Session", "New Worktree"]),
        (modal::howto_list_modal(None), ["Getting", "Authenti"]),
    ] {
        agent.active_modal = Some(dialog);
        let mut buf = Buffer::empty(area);
        agent.draw_active_modal(area, &mut buf, crate::theme::Theme::current(), true);
        let text: String = buf.content().iter().map(|cell| cell.symbol()).collect();
        for name in names {
            assert!(text.contains(name), "{name}: {text}");
        }
        assert!(!text.contains("$ASTER_HO"));
    }
}

#[test]
fn narrow_model_picker_keeps_current_status_on_a_separate_row() {
    use ratatui::{buffer::Buffer, layout::Rect};
    let _guard = crate::theme::cache::pin_theme();
    let mut agent = make_agent();
    for name in ["mock/gpt", "mock/alt"] {
        let (id, info) = plain_model(name, name);
        agent.session.models.available.insert(id.clone(), info);
        if name == "mock/gpt" {
            agent.session.models.current = Some(id);
        }
    }
    agent.set_active_pane(AgentPane::Scrollback, true);
    agent.handle_input(
        &Event::Key(KeyEvent::new(KeyCode::Char('m'), KeyModifiers::CONTROL)),
        &ActionRegistry::defaults(),
    );
    for width in [20, 88, 21] {
        let area = Rect::new(0, 0, width, 18);
        let mut buf = Buffer::empty(area);
        agent.draw_active_modal(area, &mut buf, crate::theme::Theme::current(), true);
        let rows: Vec<String> = buf
            .content()
            .chunks(width as usize)
            .map(|r| r.iter().map(|c| c.symbol()).collect())
            .collect();
        let model = rows.iter().position(|r| r.contains("mock/gpt")).unwrap();
        assert!(
            rows[model + usize::from(width < 30)].contains("(current)"),
            "{width}: {rows:?}"
        );
        assert!(rows.iter().any(|r| r.contains("mock/alt")), "{rows:?}");
    }
}

#[test]
fn narrow_resume_prioritizes_session_names_and_keeps_the_search_query_visible() {
    use crate::theme::Theme;
    use ratatui::{buffer::Buffer, layout::Rect};

    let mut agent = make_agent();
    agent.session.cwd = "/fixture".into();
    let mut modal = crate::views::modal::session_picker_modal(None);
    let ActiveModal::SessionPicker { entries, state, .. } = &mut modal else {
        panic!("expected session picker");
    };
    let mut session = entry("example", "Render the example", "fixture");
    session.updated_at = chrono::Utc::now();
    *entries = Some(vec![session]);
    state.selected = 1;
    state.search_active = true;
    state.set_query("Render");
    agent.active_modal = Some(modal);

    for width in [20, 21, 24, 32, 88, 20] {
        let area = Rect::new(0, 0, width, 18);
        let mut buf = Buffer::empty(area);
        agent.draw_active_modal(area, &mut buf, Theme::default(), false);
        let rows: Vec<String> = buf
            .content()
            .chunks(width as usize)
            .map(|cells| cells.iter().map(|cell| cell.symbol()).collect())
            .collect();
        assert!(
            rows.iter()
                .any(|row| row.contains("Render") && row.contains(" f ")),
            "{width} {rows:?}"
        );
        assert!(
            rows.iter().any(|row| row.contains("Render th")),
            "{width} {rows:?}"
        );
        if width == 88 {
            assert!(rows.iter().any(|row| row.contains("just now")));
        }
    }
}

#[test]
fn expanded_resume_shows_details_above_the_shortcut_rows() {
    use crate::theme::Theme;
    use ratatui::{buffer::Buffer, layout::Rect};

    let mut agent = make_agent();
    agent.session.cwd = "/fixture".into();
    let mut modal = crate::views::modal::session_picker_modal(None);
    let ActiveModal::SessionPicker { entries, state, .. } = &mut modal else {
        panic!("expected session picker");
    };
    *entries = Some(vec![entry("abcdef", "Render the example", "fixture")]);
    state.selected = 1;
    state.expanded.insert(0);
    agent.active_modal = Some(modal);

    for compact in [true, false] {
        for width in [20, 21, 24, 32] {
            let area = Rect::new(0, 0, width, 14);
            let mut buf = Buffer::empty(area);
            agent.draw_active_modal(area, &mut buf, Theme::default(), compact);
            let rows: Vec<String> = buf
                .content()
                .chunks(width as usize)
                .map(|cells| cells.iter().map(|cell| cell.symbol()).collect())
                .collect();
            assert!(
                rows.iter()
                    .any(|row| row.contains("ID") && row.contains("abc")),
                "{width} {compact} {rows:?}"
            );
            assert!(rows.iter().any(|row| row.contains("Esc")));
        }
    }
}

#[test]
fn resume_footer_click_collapses_the_selected_expanded_session() {
    use crate::app::{actions::Action, app_view::InputOutcome};
    use crate::views::modal_window::footer_tests::click;
    use ratatui::{buffer::Buffer, layout::Rect};

    let mut agent = make_agent();
    agent.session.cwd = "/fixture".into();
    let mut modal = crate::views::modal::session_picker_modal(None);
    let ActiveModal::SessionPicker { entries, state, .. } = &mut modal else {
        panic!("expected session picker");
    };
    *entries = Some(vec![entry("selected", "Example", "fixture")]);
    state.selected = 1;
    state.expanded.insert(0);
    agent.active_modal = Some(modal);
    for (width, height, label) in [(20, 14, "←"), (88, 30, "← collapse")] {
        let area = Rect::new(0, 0, width, height);
        let mut buf = Buffer::empty(area);
        agent.draw_active_modal(area, &mut buf, crate::theme::Theme::default(), true);
        let Some(ActiveModal::SessionPicker { window, .. }) = &agent.active_modal else {
            panic!("missing picker");
        };
        let mouse = click(&buf, window, label);
        assert!(matches!(
            agent.handle_modal_mouse_with_registry(&mouse, &ActionRegistry::defaults()),
            InputOutcome::Action(Action::ExpandSessionCard { session_id, .. }) if session_id == "selected"
        ));
    }
}

#[test]
fn resume_search_keeps_its_origin_and_reclaims_empty_rows() {
    use ratatui::{buffer::Buffer, layout::Rect};

    let mut agent = make_agent();
    agent.session.cwd = "/fixture".into();
    for compact in [false, true] {
        for (width, height) in [(20, 14), (32, 18), (88, 30), (140, 42)] {
            let area = Rect::new(2, 1, width, height);
            let mut modal = crate::views::modal::session_picker_modal(None);
            let ActiveModal::SessionPicker {
                entries,
                state,
                loading,
                ..
            } = &mut modal
            else {
                panic!("expected session picker");
            };
            *entries = Some(vec![
                entry("a", "Second meeting", "fixture"),
                entry("b", "第三个会话", "fixture"),
                entry("c", "First", "another"),
            ]);
            *loading = false;
            state.selected = 1;
            agent.active_modal = Some(modal);
            let mut origin = None;
            for query in ["", "Second", "Secondxyz", "第三", ""] {
                let Some(ActiveModal::SessionPicker { state, .. }) = &mut agent.active_modal else {
                    panic!("missing picker");
                };
                state.set_query(query);
                state.search_active = true;
                state.expanded.clear();
                match query {
                    "Second" => {
                        state.expanded.insert(0);
                    }
                    "第三" => {
                        state.expanded.insert(1);
                    }
                    _ => {}
                }
                let mut buf = Buffer::empty(area);
                agent.draw_active_modal(area, &mut buf, crate::theme::Theme::default(), compact);
                let Some(ActiveModal::SessionPicker { state, window, .. }) = &agent.active_modal
                else {
                    panic!("missing picker");
                };
                let search = state.hit_areas.as_ref().unwrap().search_bar;
                assert_eq!(
                    *origin.get_or_insert((search.x, search.y)),
                    (search.x, search.y),
                    "{area:?} {compact} {query}"
                );
                let popup = window.popup_area.unwrap();
                assert_eq!(popup.intersection(area), popup);
                if query == "Secondxyz" {
                    assert!(popup.height <= 12, "{area:?} {popup:?}");
                    let text = buf
                        .content()
                        .iter()
                        .map(|cell| cell.symbol())
                        .collect::<String>();
                    assert!(text.contains("No matches"), "{text}");
                }
            }
        }
    }
}

#[test]
fn filtered_commands_keep_search_fixed_and_fit_short_results() {
    use crate::views::{modal, modal_window::ModalWindowState, picker::PickerState};
    use ratatui::{buffer::Buffer, layout::Rect};
    let _guard = crate::theme::cache::pin_theme();
    let mut agent = make_agent();
    for compact in [true, false] {
        for area in [Rect::new(2, 3, 88, 30), Rect::new(1, 2, 32, 18)] {
            let mut origin = None;
            for query in ["", "How-to Guides", "zzzzzzzzz"] {
                let mut state = PickerState::input_active();
                state.set_query(query);
                agent.active_modal = Some(ActiveModal::CommandPalette {
                    entries: modal::default_palette_entries(
                        agent.sharing_enabled,
                        &agent.prompt.slash_controller,
                    ),
                    state,
                    window: ModalWindowState::new(),
                });
                let mut buf = Buffer::empty(area);
                agent.draw_active_modal(area, &mut buf, crate::theme::Theme::current(), compact);
                let Some(ActiveModal::CommandPalette { state, window, .. }) = &agent.active_modal
                else {
                    panic!("missing commands");
                };
                let search = state.hit_areas.as_ref().unwrap().search_bar;
                assert_eq!(*origin.get_or_insert(search), search);
                let popup = window.popup_area.unwrap();
                assert_eq!(popup.intersection(area), popup);
                use crate::views::modal_window::footer_key;
                for id in [
                    footer_key::UP,
                    footer_key::DOWN,
                    footer_key::ENTER,
                    footer_key::ESC,
                ] {
                    let action = window
                        .shortcut_hits
                        .iter()
                        .find(|hit| hit.id == id)
                        .unwrap();
                    let enabled = match id {
                        footer_key::UP | footer_key::DOWN => query.is_empty(),
                        footer_key::ENTER => query != "zzzzzzzzz",
                        _ => true,
                    };
                    assert_eq!(action.clickable, enabled, "{query} {id:?}");
                }
                if !query.is_empty() {
                    assert!(popup.height <= 13, "{compact} {area:?} {popup:?}");
                }
            }
        }
    }
}
