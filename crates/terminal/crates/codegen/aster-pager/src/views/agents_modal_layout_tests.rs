use super::*;

#[test]
fn short_agents_modal_reserves_body_space_before_the_footer() {
    let _guard = crate::theme::cache::pin_theme();
    let area = Rect::new(0, 0, 48, 16);
    let theme = Theme::current();
    let mut state = tests::make_persona_state(Vec::new(), "", 0);
    state.message = Some(AgentsModalMessage::error("未找到匹配的角色"));
    state.persona_input = Some(PersonaCreateInput::new());
    let mut buf = Buffer::empty(area);
    render_agents_modal(&mut buf, area, &mut state, false, &theme);
    let body = state.content_rect.unwrap();
    let mut text = String::new();
    for y in body.y..body.bottom() {
        let mut x = body.x;
        while x < body.right() {
            let symbol = buf[(x, y)].symbol();
            text.push_str(symbol);
            x += symbol.width().max(1) as u16;
        }
    }
    for expected in [
        "未找到匹配的角色",
        "Name:",
        "Description:",
        "Instructions:",
        "Scope:",
    ] {
        assert!(
            text.contains(expected),
            "{expected} missing in {body:?} {text:?}"
        );
    }
}

#[test]
fn long_persona_text_stays_inside_the_body() {
    let _guard = crate::theme::cache::pin_theme();
    let theme = Theme::current();
    for height in [1, 3, 6, 12] {
        let body = Rect::new(5, 2, 33, height);
        let mut state = tests::make_persona_state(Vec::new(), "", 0);
        state.message = Some(AgentsModalMessage::error("未找到".repeat(24)));
        for mode in 0..3 {
            state.persona_input = (mode == 1).then(PersonaCreateInput::new);
            state.persona_confirm = (mode == 2).then(|| PersonaConfirmAction::Delete {
                name: "长名称".repeat(18),
                path: PathBuf::from("workspace with spaces").join("角色".repeat(24)),
            });
            let mut buf = Buffer::empty(Rect::new(0, 0, 52, 18));
            let blank = buf.clone();
            let rows = persona_rows(&state, usize::from(body.width));
            render_personas_tab(&mut buf, &body, &mut state, &theme, &rows);
            assert_ne!(buf, blank);
            for y in 0..buf.area.height {
                for x in 0..buf.area.width {
                    if !body.contains((x, y).into()) {
                        assert_eq!(
                            buf[(x, y)],
                            blank[(x, y)],
                            "mode={mode} height={height} x={x} y={y}"
                        );
                    }
                }
            }
        }
    }
}

#[test]
fn agents_footer_switches_forms_and_never_types_actions_into_search() {
    let _guard = crate::theme::cache::pin_theme();
    let mut state = tests::make_persona_state(Vec::new(), "", 0);
    let area = Rect::new(1, 2, 36, 16);
    for label in [
        "n new",
        "Tab switch field",
        "Esc cancel",
        "Tab switch tab",
        "/ search",
        "Enter done",
        "/ search",
        "Esc clear",
        "Esc close",
    ] {
        let mut buf = Buffer::empty(area);
        render_agents_modal(&mut buf, area, &mut state, false, &Theme::current());
        if state.search_active {
            assert_eq!(state.window.shortcut_hits.len(), 3);
        }
        let event = modal_window::footer_tests::click(&buf, &state.window, label);
        let outcome = handle_agents_mouse(&mut state, &event);
        match label {
            "n new" => assert!(state.persona_input.is_some()),
            "Tab switch field" => assert_eq!(
                state.persona_input.as_ref().unwrap().active_field(),
                CreateField::Description
            ),
            "Esc cancel" => assert!(state.persona_input.is_none()),
            "Tab switch tab" => assert_eq!(state.active_tab, AgentsTab::Agents),
            "/ search" => assert!(state.search_active),
            "Esc close" => assert!(matches!(outcome, AgentsModalOutcome::Close)),
            _ => assert!(!state.search_active),
        }
    }
}

#[test]
fn hidden_persona_cannot_be_opened_from_the_footer_or_keyboard() {
    let mut state = tests::make_persona_state(
        vec![PersonaDetail {
            name: "reviewer".into(),
            description: None,
            has_inputs: false,
            has_outputs: false,
            source_path: None,
            scope_label: None,
        }],
        "no match",
        0,
    );
    let actions = build_personas_tab_shortcuts(&state);
    assert!(!actions.iter().any(|a| matches!(
        a.id,
        footer_key::ENTER | footer_key::DELETE | footer_key::RIGHT
    )));
    assert!(actions.iter().any(|a| a.id == footer_key::NEW));
    assert!(matches!(
        handle_agents_key(
            &mut state,
            &KeyEvent::new(KeyCode::Enter, KeyModifiers::NONE)
        ),
        AgentsModalOutcome::Unchanged
    ));
    state.set_search_query("");
    let actions = build_personas_tab_shortcuts(&state);
    assert!(actions.iter().any(|a| a.id == footer_key::ENTER));
    assert!(!actions.iter().any(|a| a.id == footer_key::DELETE));
}

#[test]
fn vim_footer_click_enters_search_from_each_tab() {
    let _guard = crate::theme::cache::pin_theme();
    let area = Rect::new(0, 0, 36, 16);
    let vim = crate::appearance::cache::load_vim_mode();
    crate::appearance::cache::set_vim_mode(true);
    for tab in [AgentsTab::Agents, AgentsTab::Personas] {
        let mut state = tests::make_persona_state(Vec::new(), "", 0);
        state.active_tab = tab;
        let mut buf = Buffer::empty(area);
        render_agents_modal(&mut buf, area, &mut state, false, &Theme::current());
        let mouse = modal_window::footer_tests::click(&buf, &state.window, "i search");
        handle_agents_mouse(&mut state, &mouse);
        assert!(state.search_active);
        assert!(state.search_query().is_empty());
    }
    crate::appearance::cache::set_vim_mode(vim);
}

#[test]
fn tall_agent_tabs_share_a_compact_body_with_room_for_the_last_persona() {
    let _guard = crate::theme::cache::pin_theme();
    let area = Rect::new(0, 0, 120, 48);
    let mut state = tests::make_persona_state(tests::three_personas(), "", 0);
    let mut previous = None;
    for tab in [AgentsTab::Agents, AgentsTab::Personas] {
        state.active_tab = tab;
        let mut buf = Buffer::empty(area);
        render_agents_modal(&mut buf, area, &mut state, false, &Theme::current());
        let body = state.content_rect.unwrap();
        assert!((6..=7).contains(&body.height), "{body:?}");
        if let Some(y) = previous {
            assert_eq!(y, body.y);
        }
        previous = Some(body.y);
    }
    assert_eq!(state.row_map.len(), 3);
}

#[test]
fn create_error_keeps_scope_help_at_odd_and_even_heights() {
    let _guard = crate::theme::cache::pin_theme();
    let mut state = tests::make_persona_state(Vec::new(), "", 0);
    state.persona_input = Some(PersonaCreateInput::new());
    state.message = Some(AgentsModalMessage::error("Name required"));
    for height in [17, 18, 39, 40] {
        let area = Rect::new(0, 0, 120, height);
        let mut buf = Buffer::empty(area);
        render_agents_modal(&mut buf, area, &mut state, false, &Theme::current());
        let body = state.content_rect.unwrap();
        let help = (body.y..body.bottom()).any(|y| {
            let line = (body.x..body.right())
                .map(|x| buf[(x, y)].symbol())
                .collect::<String>();
            line.contains("change scope")
        });
        assert!(help, "{height}: {body:?}");
    }
}
