use super::*;

#[test]
fn inline_cancel_panel_stays_in_the_last_rows_of_a_short_frame() {
    use aster_pager::views::modal::{CancelTurnViewState, render_cancel_turn_panel};

    let state = CancelTurnViewState {
        active_idx: 0,
        running_count: 2,
    };
    for height in 1..=7 {
        let mut buf = Buffer::empty(Rect::new(0, 0, 124, 7));
        let area = Rect::new(0, 7 - height, 124, height);
        let mut buttons = Vec::new();
        render_cancel_turn_panel(&mut buf, area, &state, true, &mut buttons);
        assert!(buttons.iter().all(|rect| rect.bottom() <= area.bottom()));
        assert_eq!(
            crate::buffer_text(&buf).contains("2 subagents running"),
            height >= 3
        );
    }
}

#[test]
fn inline_status_clips_the_last_row_after_a_shrink() {
    use aster_pager::views::status_line::{
        RowSize, SanitizedText, StatusLineDisplay, StatusLineFrame,
    };
    use std::sync::Arc;

    let mut agent = super::tests::agent();
    let theme = Theme::current();
    let mut buf = Buffer::empty(Rect::new(0, 0, 124, 7));
    let frame = StatusLineFrame::On {
        display: Arc::new(StatusLineDisplay::Text(SanitizedText::new(
            "visible\nhidden",
        ))),
        padding: 1,
    };
    render_config_status_line(
        &mut buf,
        Rect::new(0, 6, 124, 2),
        &mut agent,
        &frame,
        &theme,
    );
    assert_eq!(buf.cell((1, 6)).unwrap().symbol(), "v");
    assert_eq!(
        agent.last_status_line_size,
        Some(RowSize {
            cols: 122,
            lines: 1
        })
    );
}

#[test]
fn inline_rows_outside_the_buffer_leave_visible_content_intact() {
    let agent = super::tests::agent();
    let theme = Theme::current();
    for height in 1..=7 {
        let mut buf = Buffer::empty(Rect::new(0, 0, 124, height));
        let row = Rect::new(1, height, 123, 1);
        let before = buf.clone();
        render_minimal_status(&mut buf, row, &agent, &None, Some((1, 2)), &theme);
        render_prompt_info(&mut buf, row, &agent, 0, "/transcript", &theme);
        render_warning_hint(&mut buf, row, &theme, "warning");
        crate::todo::render_todo_panel(&mut buf, row, &theme, &[Line::from("task")]);
        assert_eq!(buf, before);
    }
}

#[test]
fn prompt_info_distinguishes_missing_usage_and_zero() {
    let mut agent = super::tests::agent();
    let theme = Theme::current();
    let area = Rect::new(0, 0, 120, 1);
    for available in [false, true] {
        agent.context_state = Some(aster_shell::session::ContextInfo {
            total: 1_000_000,
            usage_available: Some(available),
            ..Default::default()
        });
        let mut buffer = Buffer::empty(area);
        render_prompt_info(&mut buffer, area, &agent, 0, "/transcript", &theme);
        let text: String = (0..area.width)
            .filter_map(|x| buffer.cell((x, 0)).map(|cell| cell.symbol()))
            .collect();
        if available {
            assert!(text.contains("0 / 1.0M (0%)"), "{text}");
        } else {
            assert!(text.contains("— / 1.0M"), "{text}");
            assert!(!text.contains('%'), "{text}");
        }
    }
}

#[test]
fn prompt_info_keeps_context_and_transcript_visible_beside_a_long_model() {
    let mut agent = super::tests::agent();
    let model = "mock/team-reasoning-多語驗證-review-release-coverage-large-instruct";
    agent.session.models.current = Some(model.into());
    agent.context_state = Some(aster_shell::session::ContextInfo {
        used: 84_000,
        total: 100_000,
        ..Default::default()
    });
    let theme = Theme::current();
    for width in [68, 96, 140] {
        let area = Rect::new(0, 0, width, 1);
        let mut buffer = Buffer::empty(area);
        render_prompt_info(&mut buffer, area, &agent, 0, "ctrl+o transcript", &theme);
        let text: String = (0..area.width)
            .filter_map(|x| buffer.cell((x, 0)).map(|cell| cell.symbol()))
            .collect();
        assert!(text.starts_with("mock/team-reasoning"), "{width} {text}");
        assert!(text.contains("84K / 100K (84%) /compact"), "{width} {text}");
        assert!(
            text.trim_end().ends_with("ctrl+o transcript"),
            "{width} {text}"
        );
        if width == 140 {
            let painted_model = text.split(" · ").next().unwrap().replace(' ', "");
            assert_eq!(painted_model, model);
        } else {
            assert!(text.contains('…'), "{width} {text}");
        }
    }
}
