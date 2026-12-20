use super::{ModelConfigState, model_summary};
use crate::views::model_config::document::ConfigDraft;
use unicode_width::UnicodeWidthStr;

#[test]
fn narrow_catalog_row_keeps_default_and_context_with_long_model_name() {
    let draft = ConfigDraft::from_source(
        "fixture.acl".into(),
        r#"
default_model = "fixture/gpt"
providers "fixture" {
  models "gpt" {
    name = "长模型名称 Navigation Model with a Long Display Name"
    limit = { context = 100000, output = 4096 }
  }
}
"#
        .into(),
    );
    assert!(draft.load_error.is_none());
    let state = ModelConfigState::from_draft(draft);
    let (wide, _) = model_summary(&state, 0, 100);
    assert!(wide.contains("Long Display Name"), "{wide}");
    assert!(wide.contains("★ default"), "{wide}");
    let (narrow, _) = model_summary(&state, 0, 31);
    assert!(narrow.contains("★ gpt"), "{narrow}");
    assert!(narrow.contains("ctx 100K"), "{narrow}");
    assert!(narrow.width() <= 31, "{narrow}");
}

#[test]
fn compact_provider_columns_leave_a_gutter_and_fit_action_hints() {
    let _theme = crate::theme::cache::pin_theme();
    let draft = ConfigDraft::from_source(
        "fixture.acl".into(),
        r#"
default_model = "fixture/gpt"
providers "fixture" {
  models "gpt" {
    name = "Example"
  }
}
"#
        .into(),
    );
    assert!(draft.load_error.is_none());
    let mut state = ModelConfigState::from_draft(draft);
    for width in [40, 44, 72] {
        let area = super::Rect::new(0, 0, width, 20);
        let mut buf = super::Buffer::empty(area);
        let rows = super::detail_rows(&state);
        super::paint(&mut buf, area, &mut state, rows);
        let row = |y| (0..width).map(|x| buf[(x, y)].symbol()).collect::<String>();
        assert_eq!(row(0).trim_end(), state.status);
        assert!((1..20).any(|y| row(y).trim_end().ends_with("a add")));
        let divider = (0..width).find(|&x| buf[(x, 1)].symbol() == "│");
        let split = divider.unwrap_or(18);
        assert_eq!(buf[(split - 1, 2)].symbol(), " ");
        if divider.is_some() {
            assert_eq!(buf[(split + 1, 2)].symbol(), " ");
        }
    }
}

#[test]
fn model_editor_keeps_focus_and_a_gutter_above_wrapped_actions() {
    use crossterm::event::{KeyCode, KeyEvent, KeyModifiers};
    let _theme = crate::theme::cache::pin_theme();
    let draft = ConfigDraft::from_source(
        "fixture.acl".into(),
        "providers \"fixture\" {\n  models \"gpt\" {}\n}\n".into(),
    );
    let mut state = ModelConfigState::from_draft(draft);
    for code in [KeyCode::Enter, KeyCode::Char('a')] {
        state.handle_key(&KeyEvent::new(code, KeyModifiers::NONE));
        for (width, height) in [(36, 16), (40, 20), (48, 22), (60, 20), (80, 26), (120, 40)] {
            let area = super::Rect::new(0, 0, width, height);
            let mut buf = super::Buffer::empty(area);
            super::render_model_config(&mut buf, area, &mut state, false);
            let first = state.window.shortcut_hits.first().unwrap().rect.y;
            let row = |y| (0..width).map(|x| buf[(x, y)].symbol()).collect::<String>();
            assert!(
                row(first - 1).chars().all(|c| c == ' ' || c == '│'),
                "{width} {}",
                row(first - 1)
            );
            let focus = (0..first - 1).map(row).find(|r| r.contains('>')).unwrap();
            if state.is_editing() {
                assert!(focus.contains("model-2"), "{width} {focus}");
                assert!(!(0..first).any(|y| row(y).contains("a add")));
            } else {
                assert!(focus.contains("gpt"), "{width} {focus}");
                if matches!(width, 48 | 60) {
                    assert!((0..first).any(|y| row(y).contains("fixture (1)")));
                }
            }
        }
    }
}

#[test]
fn compact_model_config_fits_the_longer_column_in_a_tall_terminal() {
    let draft = ConfigDraft::from_source(
        "fixture.acl".into(),
        "providers \"fixture\" {\n models \"gpt\" {}\n}\n".into(),
    );
    let mut state = ModelConfigState::from_draft(draft);
    let area = super::Rect::new(0, 0, 120, 40);
    let mut buf = super::Buffer::empty(area);
    super::render_model_config(&mut buf, area, &mut state, true);
    let popup = state.window.popup_area.unwrap();
    assert!(popup.height < 30);
    let row = |y| {
        (0..area.width)
            .map(|x| buf[(x, y)].symbol())
            .collect::<String>()
    };
    assert!((popup.top()..popup.bottom()).any(|y| row(y).contains("Add provider")));
    let last = state.window.shortcut_hits.first().unwrap().rect.y;
    assert!((last - 3..last).any(|y| !row(y).trim_matches([' ', '│']).is_empty()));
}

#[test]
fn body_targets_follow_visible_columns_and_clear_when_too_small() {
    let _theme = crate::theme::cache::pin_theme();
    let mut state = ModelConfigState::from_draft(ConfigDraft::from_source(
        "fixture.acl".into(),
        "providers \"fixture\" {\n  models \"gpt\" {\n name = \"模型 tools on\"\n }\n}\n".into(),
    ));
    assert!(state.draft.load_error.is_none());
    for width in (24..=120).rev().chain([5]) {
        let area = super::Rect::new(3, 2, width, if width == 5 { 3 } else { 32 });
        let mut buf = super::Buffer::empty(area);
        super::render_model_config(&mut buf, area, &mut state, false);
        assert_eq!(state.body_hits.is_empty(), width == 5);
        for (i, (rect, action)) in state.body_hits.iter().enumerate() {
            assert!(!rect.is_empty());
            assert_eq!(area.intersection(*rect), *rect);
            assert!(
                state.body_hits[..i]
                    .iter()
                    .all(|(other, _)| !rect.intersects(*other))
            );
            let label = (rect.x..rect.right())
                .map(|x| buf[(x, rect.y)].symbol())
                .collect::<String>();
            match action {
                super::BodyAction::ToggleTools(_) => assert_eq!(label, "tools on", "{width}"),
                super::BodyAction::AddModel => assert_eq!(label, "a add"),
                _ => assert!(!label.trim().is_empty()),
            }
        }
    }
}

#[test]
fn narrow_url_editor_follows_graphemes_and_cancel_restores_truncated_value() {
    use crossterm::event::{KeyCode, KeyEvent, KeyModifiers};
    let _theme = crate::theme::cache::pin_theme();
    let draft = ConfigDraft::from_source(
        "fixture.acl".into(),
        "providers \"fixture\" {\n models \"gpt\" {}\n}\n".into(),
    );
    let mut state = ModelConfigState::from_draft(draft);
    let url = "https://example.invalid/long/path/v1";
    state.draft.providers[0].base_url = url.into();
    state.focus = super::Focus::Detail;
    state.detail_index = state
        .detail_fields()
        .iter()
        .position(|f| *f == super::DetailField::BaseUrl)
        .unwrap();
    let row = |state: &mut ModelConfigState| {
        let area = super::Rect::new(2, 1, 36, 16);
        let mut buf = super::Buffer::empty(area);
        super::render_model_config(&mut buf, area, state, false);
        (area.y..area.bottom())
            .map(|y| {
                (area.x..area.right())
                    .map(|x| buf[(x, y)].symbol())
                    .collect::<String>()
            })
            .find(|line| line.contains("API URL"))
            .unwrap()
    };
    let before = row(&mut state);
    assert!(before.contains('…'), "{before}");
    let key = |code| KeyEvent::new(code, KeyModifiers::NONE);
    state.handle_key(&key(KeyCode::Enter));
    assert!(state.paste("界e\u{301}"));
    assert!(row(&mut state).contains("/v1界"));
    state.handle_key(&key(KeyCode::Left));
    state.handle_key(&key(KeyCode::Backspace));
    assert_eq!(state.editor().unwrap().text(), format!("{url}e\u{301}"));
    state.handle_key(&key(KeyCode::Esc));
    assert_eq!(row(&mut state), before);
    assert_eq!(state.draft.providers[0].base_url, url);
}
