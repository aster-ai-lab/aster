use ratatui::buffer::Buffer;
use ratatui::layout::{Constraint, Flex, Layout, Rect};
use ratatui::style::{Modifier, Style};
use ratatui::text::Span;

use crate::theme::Theme;

use super::logo::logo_visual_width;

// Reserve a label, an ellipsis and one separating cell before [x].
pub(crate) fn import_dismiss_rect(row: Rect) -> Option<Rect> {
    (row.width >= 6).then(|| Rect::new(row.right() - 3, row.y, 3, 1))
}

fn cols(text: &str) -> u16 {
    unicode_width::UnicodeWidthStr::width(text) as u16
}

/// Render the welcome menu rows as `label … shortcut`, padded within each row.
/// Returns the Rect for each item row (for hit-testing clicks and hover).
pub fn render_menu(
    area: Rect,
    buf: &mut Buffer,
    theme: &Theme,
    items: &[(&str, &str)],
    selected: Option<usize>,
    mouse_pos: Option<(u16, u16)>,
    min_width_hint: u16,
) -> Vec<Rect> {
    let label_style = Style::default()
        .fg(theme.text_primary)
        .add_modifier(Modifier::BOLD);
    let label_selected_style = Style::default()
        .fg(theme.text_primary)
        .bg(theme.bg_highlight)
        .add_modifier(Modifier::BOLD);
    let key_style = Style::default().fg(theme.gray_bright);
    let key_selected_style = Style::default()
        .fg(theme.gray_bright)
        .bg(theme.bg_highlight);

    // Width: label + gap + key
    // Keep a 4-col gap between label and key for readability
    let content_min: u16 = items
        .iter()
        .map(|(key, label)| cols(key) + cols(label) + 4)
        .max()
        .unwrap_or(0);
    let menu_width = logo_visual_width(area.height)
        .max(30)
        .max(content_min)
        .max(min_width_hint);

    let [_, menu_centered, _] = Layout::horizontal([
        Constraint::Min(0),
        Constraint::Length(menu_width),
        Constraint::Min(0),
    ])
    .flex(Flex::Center)
    .areas(area);

    if menu_centered.is_empty() {
        return Vec::new();
    }
    // Keep hit targets indexed by action even when only one page fits.
    let page_size = usize::from(menu_centered.height);
    let first = selected.filter(|&i| i < items.len()).unwrap_or(0) / page_size * page_size;
    let mut rects = vec![Rect::default(); items.len()];
    for (y, (i, ((key, label), hit))) in (menu_centered.y..menu_centered.bottom())
        .zip(items.iter().zip(&mut rects).enumerate().skip(first))
    {
        let is_selected = selected == Some(i);
        let row_rect = Rect {
            x: menu_centered.x,
            y,
            width: menu_centered.width,
            height: 1,
        };
        *hit = row_rect;
        let dismiss = if key.ends_with("[x]") {
            import_dismiss_rect(row_rect)
        } else {
            None
        };
        let key = if cols(key).saturating_add(1 + cols(label).min(4)) <= row_rect.width {
            *key
        } else if dismiss.is_some() {
            "[x]"
        } else {
            ""
        };
        let key_width = cols(key);
        let label_budget = row_rect.width - key_width - u16::from(!key.is_empty());
        let label = crate::render::line_utils::truncate_str(label, label_budget.into());
        let label_len = cols(&label);

        // Fill row background when selected/hovered
        if is_selected {
            let hover_bg = Style::default().bg(theme.bg_highlight);
            for x in menu_centered.x..menu_centered.x + menu_centered.width {
                if let Some(cell) = buf.cell_mut((x, y)) {
                    cell.set_style(hover_bg);
                }
            }
        }

        // Label, flush with the left edge of the menu column.
        let lstyle = if is_selected {
            label_selected_style
        } else {
            label_style
        };
        buf.set_span(
            menu_centered.x,
            y,
            &Span::styled(&*label, lstyle),
            label_len,
        );

        // Key shortcut flush with the right edge of the menu column.
        let kstyle = if is_selected {
            key_selected_style
        } else {
            key_style
        };
        if !key.is_empty() {
            buf.set_span(
                row_rect.right() - key_width,
                y,
                &Span::styled(key, kstyle),
                key_width,
            );
        }

        if let Some(dismiss) = dismiss {
            let dismiss_start = dismiss.x;
            let dismiss_end = dismiss.right();
            let mouse_on_dismiss = mouse_pos
                .is_some_and(|(mx, my)| my == y && mx >= dismiss_start && mx < dismiss_end);
            let dismiss_color = if mouse_on_dismiss {
                theme.text_primary
            } else {
                theme.gray_bright
            };
            let dismiss_style = if is_selected {
                Style::default()
                    .fg(dismiss_color)
                    .bg(theme.bg_highlight)
                    .add_modifier(Modifier::BOLD)
            } else {
                Style::default()
                    .fg(dismiss_color)
                    .add_modifier(Modifier::BOLD)
            };
            for (offset, ch) in "[x]".chars().enumerate() {
                let col = dismiss_start + offset as u16;
                if let Some(cell) = buf.cell_mut((col, y)) {
                    cell.set_char(ch);
                    cell.set_style(dismiss_style);
                }
            }
        }

        // Terminal theme (Reset band slots): the selection/hover cue is
        // reverse video; the row is all default-fg text so it inverts
        // uniformly. RGB themes keep their bg_highlight band.
        if is_selected && theme.is_bandless() {
            buf.set_style(row_rect, Style::default().add_modifier(Modifier::REVERSED));
        }
    }

    rects
}
