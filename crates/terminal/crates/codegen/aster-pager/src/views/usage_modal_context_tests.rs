use super::{UsageInfoContext, UsageInfoModalState, UsageInfoTab, context_tab_lines};
use crate::scrollback::blocks::ContextInfoBlock;
use crate::theme::Theme;
use aster_shell::session::ContextInfo;

#[test]
fn narrow_context_tip_wraps_and_tracks_the_shell_warning() {
    let mut state = UsageInfoModalState::new(
        UsageInfoTab::ContextUsage,
        UsageInfoContext {
            session_id: Some("fixture".into()),
            usage_visible: true,
            chat_kind: false,
            billing_redirect_url: None,
            subscription_tier: None,
        },
    );
    let theme = Theme::default();
    for (used, expected) in [
        (79_000, "/model to switch window size."),
        (80_000, "/compact to free headroom."),
    ] {
        state.context = Some(ContextInfoBlock::new(
            ContextInfo::from_notification(used, 100_000),
            "fixture/gpt",
        ));
        let lines = context_tab_lines(&state, &theme, 40, 20);
        assert!(lines.iter().all(|line| line.width() <= 40));
        let text = lines
            .iter()
            .map(ToString::to_string)
            .collect::<Vec<_>>()
            .join(" ");
        assert!(text.contains(expected), "{text}");
    }

    let mut snapshot = ContextInfo::from_notification(70_000, 100_000);
    snapshot.breakdown_available = true;
    snapshot.auto_compact_threshold_percent = 65;
    state.context = Some(ContextInfoBlock::new(snapshot, "fixture/gpt"));
    let lines = context_tab_lines(&state, &theme, 35, 20);
    let text = lines
        .iter()
        .map(ToString::to_string)
        .collect::<Vec<_>>()
        .join(" ");
    assert!(
        text.contains("Auto-compact triggers next turn (at 65%)"),
        "{text}"
    );
    assert!(!text.contains("Tip:"), "{text}");
}

#[test]
fn usage_footer_routes_tabs_copy_and_close_without_conflating_ids() {
    use super::{UsageModalOutcome, render_usage_modal, route_usage_modal_mouse};
    use ratatui::{buffer::Buffer, layout::Rect};
    let mut state = UsageInfoModalState::new(
        UsageInfoTab::UsageLimit,
        UsageInfoContext {
            session_id: Some("fixture".into()),
            usage_visible: true,
            chat_kind: false,
            billing_redirect_url: None,
            subscription_tier: None,
        },
    );
    for label in ["Tab switch", "c copy session ID", "Esc close"] {
        let area = Rect::new(1, 2, 36, 16);
        let mut buf = Buffer::empty(area);
        render_usage_modal(&mut buf, area, &mut state, None, false, &Theme::default());
        let event = crate::views::modal_window::footer_tests::click(&buf, &state.window, label);
        let outcome = route_usage_modal_mouse(&mut state, event.kind, event.column, event.row);
        match label {
            "Tab switch" => assert_eq!(state.active_tab, UsageInfoTab::SessionInfo),
            "c copy session ID" => assert!(matches!(outcome, UsageModalOutcome::CopySessionId)),
            _ => assert!(matches!(outcome, UsageModalOutcome::Close)),
        }
    }
}

#[test]
fn narrow_usage_preserves_error_tail_and_wrapped_copy_targets() {
    use super::{
        SessionInfoField, UsageModalOutcome, handle_usage_modal_mouse, render_usage_modal,
    };
    use crossterm::event::{MouseButton, MouseEventKind};
    use ratatui::{buffer::Buffer, layout::Rect};
    let area = Rect::new(0, 0, 36, 24);
    let mut state = UsageInfoModalState::new(
        UsageInfoTab::ContextUsage,
        UsageInfoContext {
            session_id: Some("fixture".into()),
            usage_visible: true,
            chat_kind: false,
            billing_redirect_url: None,
            subscription_tier: None,
        },
    );
    let mut buf = Buffer::empty(area);
    let theme = Theme::default();
    state.context_error = Some("Usage data unavailable. Retry after reconnecting.".into());
    render_usage_modal(&mut buf, area, &mut state, None, false, &theme);
    assert!(state.plain_lines.len() > 1);
    assert!(state.plain_lines.last().unwrap().ends_with("reconnecting."));
    state.set_tab(UsageInfoTab::SessionInfo);
    let value = "long-session-field-".repeat(5);
    state.session_fields = Some(vec![SessionInfoField {
        label: "Session",
        value: value.clone(),
        compact: false,
    }]);
    render_usage_modal(&mut buf, area, &mut state, None, false, &theme);
    let hit = state.copy_hits.first().unwrap().rect;
    assert!(hit.height > 1, "{hit:?}");
    for y in hit.y..hit.bottom() {
        handle_usage_modal_mouse(
            &mut state,
            MouseEventKind::Down(MouseButton::Left),
            hit.x,
            y,
        );
        assert_eq!(
            handle_usage_modal_mouse(&mut state, MouseEventKind::Up(MouseButton::Left), hit.x, y),
            UsageModalOutcome::CopyText(value.clone())
        );
    }
}

#[test]
fn no_session_notice_keeps_a_small_centered_window() {
    use ratatui::{buffer::Buffer, layout::Rect};
    let area = Rect::new(0, 0, 120, 40);
    let mut state = UsageInfoModalState::new(
        UsageInfoTab::ContextUsage,
        UsageInfoContext {
            session_id: None,
            usage_visible: true,
            chat_kind: false,
            billing_redirect_url: None,
            subscription_tier: None,
        },
    );
    for compact in [false, true] {
        for tab in [UsageInfoTab::ContextUsage, UsageInfoTab::SessionInfo] {
            state.set_tab(tab);
            let mut buf = Buffer::empty(area);
            super::render_usage_modal(&mut buf, area, &mut state, None, compact, &Theme::default());
            let popup = state.window.popup_area.unwrap();
            assert!(popup.height <= 12);
            assert_eq!(popup.y, (area.height - popup.height) / 2);
            assert!(state.content_rect.height > 0);
            assert_eq!(state.plain_lines, ["No active session."]);
            let event =
                crate::views::modal_window::footer_tests::click(&buf, &state.window, "Esc close");
            assert!(matches!(
                super::route_usage_modal_mouse(&mut state, event.kind, event.column, event.row),
                super::UsageModalOutcome::Close
            ));
        }
    }
}

#[test]
fn short_dashboard_content_keeps_a_centered_viewport_across_loading() {
    use ratatui::{buffer::Buffer, layout::Rect};
    let area = Rect::new(3, 4, 100, 60);
    for compact in [false, true] {
        let mut state = UsageInfoModalState::new(
            UsageInfoTab::UsageLimit,
            UsageInfoContext {
                session_id: Some("sid-123".into()),
                usage_visible: true,
                chat_kind: false,
                billing_redirect_url: None,
                subscription_tier: Some("Aster Code".into()),
            },
        );
        for tab in [
            UsageInfoTab::UsageLimit,
            UsageInfoTab::ContextUsage,
            UsageInfoTab::SessionInfo,
        ] {
            state.set_tab(tab);
            for loaded in [false, true] {
                if loaded {
                    match tab {
                        UsageInfoTab::UsageLimit => {
                            state.session_usage_text = Some("No calls yet.".into())
                        }
                        UsageInfoTab::ContextUsage => state.context_error = Some("Offline".into()),
                        UsageInfoTab::SessionInfo => {
                            state.session_fields = Some(vec![super::SessionInfoField {
                                label: "Model",
                                value: "fixture".into(),
                                compact: true,
                            }])
                        }
                    }
                }
                let mut buf = Buffer::empty(area);
                super::render_usage_modal(
                    &mut buf,
                    area,
                    &mut state,
                    None,
                    compact,
                    &Theme::default(),
                );
                let popup = state.window.popup_area.unwrap();
                assert_eq!((popup.y, popup.height), (26, 16));
                assert!(!state.plain_lines.is_empty());
                assert!(state.plain_lines.len() <= usize::from(state.content_rect.height));
            }
        }
    }
}

#[test]
fn context_tab_opens_with_totals_even_in_one_body_row() {
    use ratatui::{buffer::Buffer, layout::Rect};
    let mut state = UsageInfoModalState::new(
        UsageInfoTab::ContextUsage,
        UsageInfoContext {
            session_id: Some("fixture".into()),
            usage_visible: true,
            chat_kind: false,
            billing_redirect_url: None,
            subscription_tier: None,
        },
    );
    for compact in [false, true] {
        for (w, h) in [(100, 36), (24, 8), (32, 10), (80, 24)] {
            let area = Rect::new(1, 2, w, h);
            state.context = Some(ContextInfoBlock::new(
                ContextInfo::from_notification(80_000, 100_000),
                "fixture/gpt",
            ));
            let mut buf = Buffer::empty(area);
            super::render_usage_modal(&mut buf, area, &mut state, None, compact, &Theme::default());
            let rect = state.content_rect;
            assert!(rect.height > 0);
            let row: String = (rect.left()..rect.right())
                .map(|x| buf[(x, rect.y)].symbol())
                .collect();
            assert!(row.contains("80.0k / 100k"), "{w} {h} {row}");
            assert!(state.plain_lines.iter().any(|s| s.contains("fixture/gpt")));
        }
    }
}

#[test]
fn usage_copy_session_id_fits_and_clicks_across_width_changes() {
    use super::{UsageModalOutcome, render_usage_modal, route_usage_modal_mouse};
    use ratatui::{buffer::Buffer, layout::Rect};
    let mut state = UsageInfoModalState::new(
        UsageInfoTab::ContextUsage,
        UsageInfoContext {
            session_id: Some("fixture".into()),
            usage_visible: true,
            chat_kind: false,
            billing_redirect_url: None,
            subscription_tier: None,
        },
    );
    for compact in [true, false] {
        for (width, label) in [
            (36, "c copy session ID"),
            (20, "c copy ID"),
            (36, "c copy session ID"),
        ] {
            let area = Rect::new(1, 2, width, 18);
            let mut buf = Buffer::empty(area);
            render_usage_modal(&mut buf, area, &mut state, None, compact, &Theme::default());
            let event = crate::views::modal_window::footer_tests::click(&buf, &state.window, label);
            assert!(matches!(
                route_usage_modal_mouse(&mut state, event.kind, event.column, event.row),
                UsageModalOutcome::CopySessionId
            ));
        }
    }
}

#[test]
fn context_chart_fits_the_viewport_without_hiding_the_breakdown() {
    use ratatui::{buffer::Buffer, layout::Rect};
    let mut state = UsageInfoModalState::new(
        UsageInfoTab::ContextUsage,
        UsageInfoContext {
            session_id: Some("fixture".into()),
            usage_visible: true,
            chat_kind: false,
            billing_redirect_url: None,
            subscription_tier: None,
        },
    );
    state.context = Some(ContextInfoBlock::new(
        ContextInfo::from_notification(1_200, 128_000),
        "fixture/gpt",
    ));
    for compact in [false, true] {
        for (w, h) in [(96, 34), (24, 8), (32, 12), (44, 16), (80, 20), (96, 34)] {
            let area = Rect::new(1, 2, w, h);
            let mut buf = Buffer::empty(area);
            super::render_usage_modal(&mut buf, area, &mut state, None, compact, &Theme::default());
            let text = state.plain_lines.join(" ");
            assert!(
                text.contains("Reported input")
                    && text.contains("Free")
                    && text.contains("/compact"),
                "{text}"
            );
            let glyph = crate::glyphs::diamond_hollow();
            let chart_rows = state
                .plain_lines
                .iter()
                .filter(|line| line.matches(glyph).count() > 1)
                .count();
            assert!(
                chart_rows <= usize::from(state.content_rect.height),
                "{w}×{h}, chart {chart_rows}, body {:?}",
                state.content_rect
            );
            if h == 34 {
                assert_eq!(chart_rows, 5);
            }
        }
    }
}
