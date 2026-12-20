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

#[test]
fn minimal_hints_fit_whole_commands_and_modes_even_when_narrow() {
    use aster_pager::app::agent_view::PromptInputMode;
    let mut agent = super::tests::agent();
    agent.session.models.current = Some("mock/gpt".into());
    agent.context_state = Some(aster_shell::session::ContextInfo {
        total: 128_000,
        usage_available: Some(false),
        ..Default::default()
    });
    let theme = Theme::current();
    for width in 4..=80 {
        let area = Rect::new(0, 0, width, 1);
        let mut buf = Buffer::empty(area);
        render_idle_hint(&mut buf, area, None, &theme);
        let idle = crate::buffer_text(&buf);
        if width >= 5 {
            assert!(idle.trim_end().ends_with("/help"), "{width} {idle:?}");
        }
        for mode in [
            PromptInputMode::Normal,
            PromptInputMode::Bash,
            PromptInputMode::Remember,
        ] {
            agent.prompt_input_mode = mode;
            for hint in ["ctrl+o transcript", "/transcript"] {
                buf.reset();
                render_prompt_info(&mut buf, area, &agent, 0, hint, &theme);
                let line = crate::buffer_text(&buf);
                let text = line.trim_end();
                if mode == PromptInputMode::Normal && hint == TRANSCRIPT_HINT && width >= 17 {
                    assert!(text.starts_with("mock/gpt · "), "{width} {text:?}");
                }
                assert!(!text.ends_with('·'), "{width} {text}");
                for seg in text.split(" · ") {
                    assert!(
                        matches!(
                            seg,
                            "" | "!"
                                | "#"
                                | "mock/gpt"
                                | "— / 128K"
                                | "ctrl+o"
                                | "ctrl+o transcript"
                                | "/transcript"
                                | "Run shell command"
                                | "Save memory note"
                                | "Shell"
                                | "Memory"
                        ) || (seg.ends_with('…') && seg != "…"),
                        "{width} {seg:?} in {text:?}"
                    );
                }
                if mode == PromptInputMode::Bash && width >= 5 {
                    assert!(
                        text.starts_with("Shell") || text.starts_with("Run shell command"),
                        "{width} {text:?}"
                    );
                }
            }
        }
    }
}

#[test]
fn narrow_permission_indicator_and_transcript_counts_stay_complete() {
    let mut agent = super::tests::agent();
    minimal_api::set_plan_mode_pending(&mut agent, Some(true));
    minimal_api::set_yolo_mode_for_test(&mut agent.session, true);
    let theme = Theme::current();
    for width in 4..=40 {
        let area = Rect::new(0, 0, width, 1);
        let mut buf = Buffer::empty(area);
        render_prompt_info(&mut buf, area, &agent, 3, TRANSCRIPT_HINT, &theme);
        let text = crate::buffer_text(&buf);
        assert!(text.contains("YOLO"), "{width} {text}");
        assert_eq!(text.contains("plan"), width >= 11);
        buf.reset();
        render_minimal_status(&mut buf, area, &agent, &None, Some((62, 120)), &theme);
        let text = crate::buffer_text(&buf);
        if width < 6 {
            assert_eq!(text.trim(), "…");
        } else {
            assert!(text.trim_end().ends_with("62/120"), "{width} {text}");
        }
    }
}

#[test]
fn narrow_todos_keep_the_overflow_chord_and_mark_clipped_text() {
    use aster_shell::tools::{TodoItem, TodoStatus};
    let mut agent = super::tests::agent();
    agent.todo.update_todos(
        ["检查历史消息滚动和窗口缩放", "second", "third"]
            .into_iter()
            .map(|content| TodoItem {
                content: content.into(),
                priority: Default::default(),
                status: TodoStatus::Pending,
                meta: None,
            })
            .collect(),
    );
    for width in [14, 20, 24] {
        let lines = crate::todo::todo_panel_lines(&agent, 2, false, width);
        let area = Rect::new(0, 0, width, 2);
        let mut buf = Buffer::empty(area);
        crate::todo::render_todo_panel(&mut buf, area, &Theme::current(), &lines);
        let text = crate::buffer_text(&buf);
        assert!(
            text.lines().next().unwrap().trim_end().ends_with('…'),
            "{text}"
        );
        assert!(text.trim_end().ends_with("ctrl+t"), "{text}");
        assert!(text.contains("+2"), "{text}");
    }
}

#[test]
fn narrow_warning_marks_clipped_text() {
    let area = Rect::new(0, 0, 20, 1);
    let mut buf = Buffer::empty(area);
    render_warning_hint(
        &mut buf,
        area,
        &Theme::current(),
        "Long warning • 请检查当前运行状态",
    );
    assert!(crate::buffer_text(&buf).trim_end().ends_with('…'));
}

#[test]
#[serial_test::serial]
fn short_feedback_keeps_close_key_visible() {
    use aster_pager::views::feedback_modal::{FeedbackModalState, OpenFeedbackModal};
    let area = Rect::new(0, 0, 20, 4);
    let mut buf = Buffer::empty(area);
    let mut modal = FeedbackModalState::new(OpenFeedbackModal::default());
    crate::feedback::render(&mut buf, area, &mut modal, &Theme::current(), false);
    assert!(crate::buffer_text(&buf).contains("Esc"));
}
