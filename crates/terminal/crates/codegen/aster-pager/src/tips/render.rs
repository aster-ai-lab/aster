use ratatui::{
    buffer::Buffer,
    layout::Rect,
    style::{Color, Modifier, Style},
    text::{Line, Span},
    widgets::{Paragraph, Widget},
};

use crate::render::SafeBuf;
use crate::theme::Theme;

/// Columns between the composer's border and the text of the rows above it.
pub const HINT_INSET: u16 = 1;

/// Compute the number of rows a tip needs when rendered at the given `width`.
pub fn tip_height(width: u16, tip: &str) -> u16 {
    u16::try_from(tip_lines(width, tip).len()).unwrap_or(u16::MAX)
}

fn tip_lines(width: u16, tip: &str) -> Vec<Line<'static>> {
    if width == 0 {
        return Vec::new();
    }
    let theme = Theme::current();
    let line = Line::from(vec![
        Span::styled(
            "Tip: ",
            Style::default().fg(theme.gray).add_modifier(Modifier::BOLD),
        ),
        Span::styled(tip, Style::default().fg(theme.gray)),
    ]);
    crate::render::wrapping::word_wrap_lines([line], usize::from(width))
}

/// Rows above the composer line up one column inside its border, not out at its edge.
/// Callers paint the full slot and place text here, so the background still covers column zero.
pub fn hint_text_area(area: Rect) -> Rect {
    Rect {
        x: area.x + HINT_INSET,
        width: area.width.saturating_sub(HINT_INSET),
        ..area
    }
}

/// Render a tip into the provided area, word-wrapping if it exceeds the width.
pub fn render_tip(area: Rect, buf: &mut Buffer, tip: &str, inset: u16) {
    if area.height == 0 {
        return;
    }

    let theme = Theme::current();
    let text = Rect {
        x: area.x + inset,
        width: area.width.saturating_sub(inset),
        ..area
    };

    clear_rect(buf, area, theme.bg_base);
    Paragraph::new(tip_lines(text.width, tip))
        .style(Style::default().bg(theme.bg_base))
        .render(text, buf);
}

/// Blank every cell of `area` (chars, colors, and modifiers) in `color`. Modifiers MUST be reset here: ratatui's
/// `Cell::set_style` only *merges* modifiers (`insert(add)` / `remove(sub)`).
fn clear_rect(buf: &mut Buffer, area: Rect, color: Color) {
    for row in 0..area.height {
        for col in 0..area.width {
            if let Some(cell) = buf.cell_mut((area.x + col, area.y + row)) {
                cell.set_char(' ');
                cell.fg = color;
                cell.bg = color;
                cell.modifier = Modifier::empty();
            }
        }
    }
}

/// Resolve the current hint at paint time so resizing does not restart its lifetime.
pub(crate) fn render_active_tip(area: Rect, buf: &mut Buffer, state: &super::EphemeralTipState) {
    use super::{
        clear_detector, clipboard_focus, export_copy, plan_nudge, send_now, small_screen, ssh_wrap,
        word_select,
    };

    let (Some(key), Some(line)) = (state.current_key(), state.line()) else {
        return;
    };
    let width = usize::from(hint_text_area(area).width);
    if line.width() <= width {
        return render_ephemeral_tip(area, buf, line);
    }
    let (action, description) = match key {
        clear_detector::UNDO_TIP_KEY => (clear_detector::undo_chord_label(), " undo"),
        plan_nudge::PLAN_NUDGE_KEY => (plan_nudge::plan_chord_label(), " plan"),
        clipboard_focus::CLIPBOARD_IMAGE_TIP_KEY => {
            (clipboard_focus::paste_label(), " paste image")
        }
        send_now::SEND_NOW_TIP_KEY => ("Enter".into(), " send now"),
        word_select::WORD_SELECT_TIP_KEY => {
            (word_select::WORD_SELECT_ACCEPT_CHORD.into(), " word select")
        }
        small_screen::SMALL_SCREEN_TIP_KEY => ("/compact-mode".into(), ""),
        ssh_wrap::SSH_WRAP_TIP_KEY => ("/doctor".into(), " for fixes"),
        export_copy::EXPORT_COPY_TIP_KEY => ("/copy".into(), " /export"),
        _ => return render_ephemeral_tip(area, buf, line),
    };
    let theme = Theme::current();
    let mut compact = Line::default();
    let action = Span::styled(
        action,
        Style::default()
            .fg(theme.text_secondary)
            .add_modifier(Modifier::BOLD),
    );
    if action.width() <= width {
        compact.push_span(action);
        let label = Span::styled(description, Style::default().fg(theme.gray));
        if compact.width() + label.width() <= width {
            compact.push_span(label);
        }
    }
    render_ephemeral_tip(area, buf, &compact);
}

/// Render a pre-styled tip line into the banner rect.
/// The whole rect is cleared first; it can be taller than one row when a wrapped session tip reserved it.
/// The line paints on the first row, truncated at width.
pub fn render_ephemeral_tip(area: Rect, buf: &mut Buffer, line: &Line<'static>) {
    if area.height == 0 || area.width == 0 {
        return;
    }
    let theme = Theme::current();
    clear_rect(buf, area, theme.bg_base);
    let text = hint_text_area(area);
    // Unstyled spans inherit the cleared cell's foreground, which equals its background.
    buf.set_style(
        Rect { height: 1, ..text },
        Style::default().fg(theme.text_primary),
    );
    buf.set_line_safe(text.x, text.y, line, text.width);
}

#[cfg(test)]
mod tests {
    use super::*;

    fn row_text(buf: &Buffer, area: Rect, y: u16) -> String {
        (0..area.width)
            .map(|x| buf.cell((area.x + x, y)).expect("cell in area").symbol())
            .collect()
    }

    #[test]
    fn clears_full_rect_and_truncates_to_width() {
        let area = Rect::new(0, 0, 8, 2);
        let mut buf = Buffer::empty(area);
        // Pre-dirty both rows to simulate stale banner content underneath.
        buf.set_string(0, 0, "XXXXXXXX", Style::default());
        buf.set_string(0, 1, "XXXXXXXX", Style::default());

        let line = Line::from("0123456789"); // wider than the rect
        render_ephemeral_tip(area, &mut buf, &line);

        assert_eq!(
            row_text(&buf, area, 0),
            " 0123456",
            "inset by one, truncated at width"
        );
        assert_eq!(
            row_text(&buf, area, 1),
            "        ",
            "stale rows below the line are cleared"
        );
    }

    #[test]
    fn zero_sized_area_is_a_noop() {
        let area = Rect::new(0, 0, 8, 1);
        let mut buf = Buffer::empty(area);
        buf.set_string(0, 0, "XXXXXXXX", Style::default());
        render_ephemeral_tip(Rect::new(0, 0, 8, 0), &mut buf, &Line::from("tip"));
        assert_eq!(row_text(&buf, area, 0), "XXXXXXXX", "untouched");
    }

    #[test]
    fn clears_leaked_modifiers_from_underpaint() {
        let area = Rect::new(0, 0, 40, 1);
        let mut buf = Buffer::empty(area);
        buf.set_string(
            0,
            0,
            "Tip: never gonna give you up",
            Style::default().add_modifier(Modifier::BOLD),
        );

        let prefix = "Status · ";
        let chord = "Enter";
        let dim = Style::default();
        let bold = Style::default().add_modifier(Modifier::BOLD);
        let line = Line::from(vec![
            Span::styled(prefix, dim),
            Span::styled(chord, bold),
            Span::styled(" to continue", dim),
        ]);
        render_ephemeral_tip(area, &mut buf, &line);

        assert_eq!(row_text(&buf, area, 0).trim(), "Status · Enter to continue");
        let bold_cols: Vec<u16> = (0..area.width)
            .filter(|&x| {
                buf.cell((x, 0))
                    .expect("cell in area")
                    .modifier
                    .contains(Modifier::BOLD)
            })
            .collect();
        let chord_start = 1 + prefix.chars().count() as u16;
        assert_eq!(
            bold_cols,
            (chord_start..chord_start + chord.chars().count() as u16).collect::<Vec<u16>>(),
            "only the Enter chord may be bold — no leak from the underpaint"
        );
    }
}

#[cfg(test)]
#[path = "render_tests.rs"]
mod render_tests;
