use super::{HINT_INSET, render_tip, tip_height};
use ratatui::{buffer::Buffer, layout::Rect};

#[test]
fn measured_rows_fit_wrapped_tip_without_overwriting_composer() {
    for (width, tip) in [
        (
            18,
            "Search history with Ctrl+r. Press Enter to confirm. END",
        ),
        (24, "输入 /help 查看命令列表，按 Esc 返回。END"),
        (
            32,
            "012345678901234567890123456789012345678901234567890123456789 END",
        ),
    ] {
        let height = tip_height(width - HINT_INSET, tip);
        let mut buf = Buffer::empty(Rect::new(0, 0, width, height + 1));
        buf[(0, height)].set_symbol(">");
        render_tip(Rect::new(0, 0, width, height), &mut buf, tip, HINT_INSET);
        let last: String = (0..width).map(|x| buf[(x, height - 1)].symbol()).collect();
        assert!(last.trim_end().ends_with("END"), "{last}");
        assert_eq!(buf[(0, height)].symbol(), ">");
    }
    assert_eq!(tip_height(0, "tip"), 0);
}

#[test]
fn ephemeral_text_has_contrast_and_keeps_explicit_span_colors() {
    use crate::theme::Theme;
    use ratatui::{
        style::Style,
        text::{Line, Span},
    };
    let theme = Theme::current();
    let area = Rect::new(0, 0, 20, 2);
    let mut buf = Buffer::empty(area);
    let line = Line::from(vec![
        Span::raw("Saved "),
        Span::styled("Enter", Style::default().fg(theme.accent_user)),
    ]);
    super::render_ephemeral_tip(area, &mut buf, &line);
    let first = &buf[(HINT_INSET, 0)];
    assert_ne!(first.fg, first.bg);
    assert_eq!(buf[(HINT_INSET + 6, 0)].fg, theme.accent_user);
}

#[test]
fn active_tips_preserve_whole_actions_across_resizes() {
    use crate::tips::*;
    let _guard = crate::theme::cache::pin_theme();
    for (tip, action) in [
        (clear_detector::undo_tip(), "ctrl+z undo"),
        (plan_nudge::plan_nudge_tip(), "shift+tab plan"),
        (clipboard_focus::clipboard_image_tip(), "ctrl+v paste image"),
        (send_now::send_now_tip(), "Enter send now"),
        (word_select::word_select_tip(), "Ctrl+Y word select"),
        (small_screen::small_screen_tip(), "/compact-mode"),
        (ssh_wrap::ssh_wrap_tip(), "/doctor for fixes"),
        (export_copy::export_copy_tip(), "/copy /export"),
    ] {
        let mut state = EphemeralTipState::default();
        let original = tip.line.to_string();
        let ttl = tip.ticks_remaining;
        assert!(state.show(tip, &mut Default::default()));
        for width in [100, 20, 8, 100] {
            let area = Rect::new(2, 1, width, 1);
            let mut buf = Buffer::empty(area);
            super::render_active_tip(area, &mut buf, &state);
            let row = buf.content().iter().map(|c| c.symbol()).collect::<String>();
            let first = action.split_whitespace().next().unwrap();
            let expected = match width {
                100 => original.as_str(),
                20 => action,
                _ if first.len() <= 7 => first,
                _ => "",
            };
            assert_eq!(row.trim(), expected);
            assert_eq!(state.ticks_remaining(), Some(ttl));
        }
    }
}
