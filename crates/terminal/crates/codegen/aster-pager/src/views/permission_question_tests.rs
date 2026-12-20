use super::{tests::empty_view_state, *};

#[test]
fn acp_question_appears_once_and_wraps_without_losing_context() {
    let _guard = crate::theme::cache::pin_theme();
    let mut state = empty_view_state(None);
    state.question = Some(QuestionPermissionMeta {
        allow_free_text: true,
    });
    state.title = "选择文档输出格式，或输入其他格式。".into();
    state.description = vec![state.title.clone(), "Markdown or HTML".into()];
    for width in [24, 80] {
        let area = Rect::new(
            0,
            0,
            width,
            permission_view_height(&state, 30, usize::from(width - 5)),
        );
        let mut buf = Buffer::empty(area);
        let _ = render_permission_view(
            &mut buf,
            area,
            &state,
            "",
            None,
            None,
            &Theme::current(),
            true,
        );
        let text: String = buf.content().iter().map(|cell| cell.symbol()).collect();
        let compact = text.replace([' ', '┃'], "");
        assert_eq!(compact.matches(&state.title).count(), 1, "{text}");
        assert!(compact.contains("MarkdownorHTML"), "{text}");
        assert!(!state.has_collapsible_display(usize::from(width - 5)));
    }
    state.description.extend(vec!["more".into(); 6]);
    assert!(state.has_collapsible_display(75));
}

#[test]
fn typing_after_tabbing_to_third_choice_shows_only_one_radio_selection() {
    let mut state = tests::question_view_state(&["Markdown", "HTML", "纯文本"], true);
    state.active_idx = 2;
    state.focus = PermissionFocus::FollowupInput;
    for width in [48, 100] {
        let text = tests::render_to_text(&state, Rect::new(0, 0, width, 22));
        assert_eq!(
            text.matches(crate::glyphs::filled_dot()).count(),
            1,
            "{text}"
        );
        assert!(text.replace(' ', "").contains("纯文本"), "{text}");
    }
}
