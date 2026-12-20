use super::tests::buffer_text;
use super::*;
use crate::views::modal_window::{
    ModalWindowOutcome, footer_key, footer_tests::click, handle_modal_mouse,
};

#[test]
fn empty_notice_keeps_actions_and_status_on_short_screens() {
    for compact in [false, true] {
        let area = Rect::new(1, 2, 32, 12);
        let mut state = MemoryModalState::new(Vec::new());
        state.status = Some(MemoryStatusLine {
            text: "Unable to save note".into(),
            is_error: true,
            ticks_remaining: None,
        });
        let mut buf = Buffer::empty(area);
        render_memory_modal(&mut buf, area, &mut state, compact);
        let text = buffer_text(&buf);
        for expected in ["Auto-save", "/remember", "/dream", "Unable to save note"] {
            assert!(text.contains(expected), "{text}");
        }
        for (label, id) in [
            ("t turn off", footer_key::TOGGLE),
            ("^F fullscreen", footer_key::FULLSCREEN),
            ("Esc close", footer_key::ESC),
        ] {
            let event = click(&buf, &state.window, label);
            assert_eq!(
                handle_modal_mouse(&mut state.window, event.kind, event.column, event.row),
                ModalWindowOutcome::ShortcutActivated(id)
            );
        }
    }
}

#[test]
fn disabled_memory_does_not_advertise_unavailable_keys() {
    use MemoryDisabledReason::{NotConfigured, ProcessDisabled, RolloutRestricted, Unknown};
    for reason in [NotConfigured, ProcessDisabled, RolloutRestricted, Unknown] {
        let mut state = MemoryModalState::new(Vec::new()).with_enabled(false, Some(reason));
        for (w, h) in [(32, 12), (120, 40)] {
            let area = Rect::new(0, 0, w, h);
            let mut buf = Buffer::empty(area);
            render_memory_modal(&mut buf, area, &mut state, false);
            let text = buffer_text(&buf);
            assert!(
                !text.contains("Press s") && !text.contains("press t"),
                "{text}"
            );
            assert!(!text.contains("t turn on"), "{text}");
            for key in ['s', 't'] {
                assert!(matches!(
                    handle_memory_key(
                        &mut state,
                        &KeyEvent::new(KeyCode::Char(key), KeyModifiers::NONE)
                    ),
                    InputOutcome::Unchanged
                ));
            }
        }
    }
}

#[test]
fn notice_height_tracks_wrapped_content_without_moving_for_status() {
    let area = Rect::new(0, 0, 120, 40);
    for compact in [false, true] {
        let mut state = MemoryModalState::new(Vec::new());
        let mut buf = Buffer::empty(area);
        render_memory_modal(&mut buf, area, &mut state, compact);
        let popup = state.window.popup_area.unwrap();
        assert!(popup.height < area.height / 2);
        assert_eq!(popup.y, (area.height - popup.height) / 2);
        let text = buffer_text(&buf)
            .split_whitespace()
            .filter(|word| *word != "│")
            .collect::<Vec<_>>()
            .join(" ");
        assert!(
            text.contains("MEMORY.md index that fills in as notes are saved."),
            "{text}"
        );
        state.status = Some(MemoryStatusLine {
            text: "Saved".into(),
            is_error: false,
            ticks_remaining: None,
        });
        render_memory_modal(&mut buf, area, &mut state, compact);
        assert_eq!(state.window.popup_area, Some(popup));
        assert!(buffer_text(&buf).contains("Saved"));
        state.fullscreen = true;
        render_memory_modal(&mut buf, area, &mut state, compact);
        assert_eq!(state.window.popup_area.unwrap().height, area.height);
    }
}

#[test]
fn medium_fullscreen_keeps_the_scope_guide_and_status() {
    let area = Rect::new(0, 0, 48, 22);
    for compact in [false, true] {
        let mut state = MemoryModalState::new(Vec::new());
        state.fullscreen = true;
        state.status = Some(MemoryStatusLine {
            text: "Saved".into(),
            is_error: false,
            ticks_remaining: None,
        });
        let mut buf = Buffer::empty(area);
        render_memory_modal(&mut buf, area, &mut state, compact);
        let text = buffer_text(&buf);
        for expected in ["Workspace", "Global", "MEMORY.md", "Saved"] {
            assert!(text.contains(expected), "{text}");
        }
    }
}

#[test]
fn eight_rows_keep_memory_notice_status_and_actions() {
    for width in 24..=48 {
        for enabled in [true, false] {
            for compact in [false, true] {
                let area = Rect::new(1, 2, width, 8);
                let mut buf = Buffer::empty(area);
                let mut state = MemoryModalState::new(Vec::new()).with_enabled(enabled, None);
                state.status = Some(MemoryStatusLine {
                    text: "Save failed".into(),
                    is_error: true,
                    ticks_remaining: None,
                });
                render_memory_modal(&mut buf, area, &mut state, compact);
                let text = buffer_text(&buf);
                let prefix = if enabled { "Nothing" } else { "Memory is" };
                assert!(
                    text.contains(prefix) && text.contains("Save failed"),
                    "{width} {compact} {text}"
                );
                for (label, id) in [
                    ("Esc close", footer_key::ESC),
                    ("^F fullscreen", footer_key::FULLSCREEN),
                    (
                        if enabled { "t turn off" } else { "t turn on" },
                        footer_key::TOGGLE,
                    ),
                ] {
                    let event = click(&buf, &state.window, label);
                    assert_eq!(
                        handle_modal_mouse(&mut state.window, event.kind, event.column, event.row),
                        ModalWindowOutcome::ShortcutActivated(id)
                    );
                }
            }
        }
    }
}

#[test]
fn short_memory_messages_fit_without_partial_sentences() {
    use MemoryDisabledReason::*;
    for reason in [
        None,
        Some(SessionToggle),
        Some(ConfigOptOut),
        Some(ProcessDisabled),
        Some(RolloutRestricted),
        Some(NotConfigured),
        Some(Unknown),
    ] {
        let mut state = MemoryModalState::new(Vec::new()).with_enabled(false, reason);
        for width in [18, 20, 26, 32, 48] {
            for rows in 2..=8 {
                for (enabled, pending) in
                    [(false, false), (true, false), (false, true), (true, true)]
                {
                    state.memory_enabled = enabled;
                    state.pending_toggle = pending.then_some((!enabled, None));
                    let (_, height) = memory_notice(&state, width, rows);
                    assert!(
                        (1..=usize::from(rows)).contains(&height),
                        "{reason:?} {width} {rows} {enabled} {pending} {height}"
                    );
                }
            }
        }
    }
}

#[test]
fn short_memory_list_keeps_search_anchored_and_footer_clickable() {
    let _guard = crate::theme::cache::pin_theme();
    for compact in [false, true] {
        let (_dir, mut state) = super::tests::long_note_state();
        let area = Rect::new(2, 3, 70, 32);
        let mut top = None;
        for (mode, query) in [
            (MemoryModalMode::Browse, ""),
            (MemoryModalMode::FilterFocused, "zzzzzzz"),
            (MemoryModalMode::Browse, "zzzzzzz"),
            (MemoryModalMode::Browse, ""),
        ] {
            state.mode = mode;
            state.set_query(query);
            state.invalidate_filter();
            state.clamp_selected();
            let mut buf = Buffer::empty(area);
            render_memory_modal(&mut buf, area, &mut state, compact);
            let text = buffer_text(&buf);
            assert!(
                text.contains(if query.is_empty() {
                    "long.md"
                } else {
                    "No notes match"
                }),
                "{text}"
            );
            assert_eq!(*top.get_or_insert(state.list_area.y), state.list_area.y);
            assert!(
                (3..=5).contains(&state.list_area.height),
                "{:?}",
                state.list_area
            );
            if state.mode == MemoryModalMode::Browse {
                let event = click(&buf, &state.window, "Esc close");
                assert_eq!(
                    handle_modal_mouse(&mut state.window, event.kind, event.column, event.row),
                    ModalWindowOutcome::ShortcutActivated(footer_key::ESC)
                );
            }
        }
    }
}

#[test]
fn no_matches_hint_fits_and_backspace_edits_one_character() {
    let (_dir, mut state) = super::tests::long_note_state();
    state.set_query("无匹配zz");
    state.invalidate_filter();
    state.clamp_selected();
    let area = Rect::new(0, 0, 20, 14);
    let mut buf = Buffer::empty(area);
    render_memory_modal(&mut buf, area, &mut state, true);
    let text = buffer_text(&buf);
    assert!(
        text.contains("No matches") && text.contains("Backspace edits"),
        "{text}"
    );
    handle_memory_key(
        &mut state,
        &KeyEvent::new(KeyCode::Backspace, KeyModifiers::NONE),
    );
    assert_eq!(state.query(), "无匹配z");
}
