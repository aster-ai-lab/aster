use super::*;
use crate::views::mcps_modal::{McpSetupField, McpSetupOption};

#[test]
fn bounded_choice_keeps_last_option_visible_above_error() {
    let setup = McpSetupFormState {
        server_name: "Test".into(),
        field: McpSetupField {
            id: "site".into(),
            label: "Site".into(),
            field_type: "select".into(),
            required: true,
            default: None,
            options: (0..12)
                .map(|i| McpSetupOption {
                    label: format!("Site {i}"),
                    value: i.to_string(),
                })
                .collect(),
        },
        selected: 11,
        error: Some("Retry".into()),
    };
    let area = Rect::new(0, 0, 34, 6);
    let mut buf = Buffer::empty(area);
    render_mcp_setup_form(&mut buf, area, &setup, None, &Theme::current());
    let row = |y: u16| {
        (0..area.width)
            .map(|x| buf[(x, y)].symbol())
            .collect::<String>()
    };
    assert!(row(4).contains("❯ Site 11"));
    assert!(row(5).contains("Retry"));
}

#[test]
fn empty_hooks_keep_tabs_and_close_action_near_the_search_results() {
    let mut state = ExtensionsModalState::new(ExtensionsTab::Hooks);
    state.hooks_data = TabDataState::Loaded(aster_hooks_plugins_types::HooksListResponse {
        hooks: vec![],
        project_trusted: true,
        load_errors: vec![],
    });
    for (width, height) in [(140, 36), (44, 22), (36, 12)] {
        let area = Rect::new(0, 0, width, height);
        let mut buf = Buffer::empty(area);
        render_extensions_modal(&mut buf, area, &mut state, None, false, 0);
        let row = |text: &str| {
            (0..height)
                .find(|&y| {
                    (0..width)
                        .map(|x| buf[(x, y)].symbol())
                        .collect::<String>()
                        .contains(text)
                })
                .unwrap_or_else(|| panic!("missing {text} at {width}"))
        };
        assert!(row("Hooks") < row("No matches"));
        assert!(
            (1..=3).contains(&(row("Tab") - row("No matches"))),
            "{width}"
        );
        assert!(row("Esc") < state.window.popup_area.unwrap().bottom() - 1);
    }
}

#[test]
fn resize_hint_includes_status_and_shortcut_rows() {
    let mut state = ExtensionsModalState::new(ExtensionsTab::Hooks);
    let mut buf = Buffer::empty(Rect::new(0, 0, 36, 12));
    render_extensions_modal(
        &mut buf,
        Rect::new(0, 0, 36, 10),
        &mut state,
        None,
        false,
        0,
    );
    assert!(
        buf.content()
            .iter()
            .map(|c| c.symbol())
            .collect::<String>()
            .contains("Resize to 36x14")
    );
}
