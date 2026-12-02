//! Dropdown list renderer for @-completion results.
//!
//! Rows highlight the selection and the fuzzy-matched characters, long paths truncate with `…`, and a scrollbar appears when results overflow.

use std::io::Read;
use std::path::Path;

use ratatui::buffer::Buffer;
use ratatui::layout::Rect;
use ratatui::style::{Modifier, Style};
use ratatui::text::{Line, Span};

use aster_workspace::file_system::FuzzyMatchResult;

use crate::render::scrollbar::render_scrollbar_styled;
use crate::theme::Theme;

use super::context::normalize_display_path;
use super::state::FileSearchState;

/// Maximum number of visible rows in the dropdown (excluding separator).
pub const MAX_DROPDOWN_ROWS: u16 = 8;

/// Render the file search dropdown items into the given area. This renders only the result rows;
/// the caller (AgentView) clears the panel and draws the borders, separator, and count hint. The
/// `area` covers just the item rows.
pub fn render_dropdown(buf: &mut Buffer, area: Rect, file_search: &FileSearchState, theme: &Theme) {
    if area.height == 0 || area.width < 4 || !file_search.is_visible() {
        return;
    }

    let results = file_search.results();
    let topk = &results.topk;
    let selected = file_search.selected();
    let scroll = file_search.scroll_offset();
    let dir_mode = file_search.is_dir_mode();

    // Reserve 2 columns on the right for the scrollbar (gap and track)
    let needs_scrollbar = topk.len() > area.height as usize;
    let content_width = if needs_scrollbar {
        area.width.saturating_sub(2)
    } else {
        area.width
    };

    let visible_rows = area.height as usize;

    let hovered = file_search.hovered();
    let hover_bg = theme.bg_hover;

    for row in 0..visible_rows {
        let idx = scroll + row;
        if idx >= topk.len() {
            break;
        }

        let Some(item) = topk.get(idx) else {
            break;
        };
        let y = area.y + row as u16;
        let is_selected = idx == selected;
        let is_hovered = hovered == Some(idx) && !is_selected;

        render_fuzzy_item(
            buf,
            area.x,
            y,
            content_width,
            item,
            is_selected,
            is_hovered,
            hover_bg,
            dir_mode,
            theme,
        );
    }

    if needs_scrollbar {
        let scrollbar_area = Rect {
            x: area.x + area.width - 1,
            y: area.y,
            width: 1,
            height: area.height,
        };
        let track_style = Style::default().bg(theme.bg_dark);
        let thumb_style = Style::default().fg(theme.gray_dim).bg(theme.bg_dark);
        render_scrollbar_styled(
            buf,
            Some(scrollbar_area),
            topk.len() as u16,
            area.height,
            scroll as u16,
            track_style,
            thumb_style,
        );
    }
}

/// Bounded byte limit when peeking a selected file for the `@` dropdown preview pane.
const FILE_PREVIEW_MAX_BYTES: u64 = 4096;

/// Minimum dropdown width to split into a file list (left) + bounded code snippet preview (right).
const FILE_PREVIEW_MIN_WIDTH: u16 = 92;
pub(crate) const FILE_PREVIEW_MIN_ROWS: u16 = 4;

pub(crate) fn can_split_preview(width: u16, file_search: &FileSearchState) -> bool {
    width >= FILE_PREVIEW_MIN_WIDTH && !file_search.is_dir_mode()
}

/// Like [`render_dropdown`], but on wide panels splits horizontally to show a bounded, non-binary
/// line-numbered preview of the selected file alongside the fuzzy match list.
pub fn render_dropdown_with_preview(
    buf: &mut Buffer,
    area: Rect,
    file_search: &FileSearchState,
    cwd: &Path,
    theme: &Theme,
) {
    if area.height < FILE_PREVIEW_MIN_ROWS
        || !can_split_preview(area.width, file_search)
        || !file_search.is_visible()
    {
        render_dropdown(buf, area, file_search, theme);
        return;
    }
    let Some(item) = file_search.results().topk.get(file_search.selected()) else {
        render_dropdown(buf, area, file_search, theme);
        return;
    };
    let item_path = item.path.to_string();
    let rel = normalize_display_path(&item_path);
    let Some(preview_lines) = read_bounded_preview_lines(cwd, rel, area.height as usize) else {
        render_dropdown(buf, area, file_search, theme);
        return;
    };

    let left_w = ((area.width as usize * 52) / 100)
        .max(36)
        .min(area.width.saturating_sub(32) as usize) as u16;
    let left_area = Rect {
        width: left_w,
        ..area
    };
    render_dropdown(buf, left_area, file_search, theme);

    let divider_x = area.x + left_w;
    let div_style = Style::default().fg(theme.gray_dim).bg(theme.bg_light);
    for row in area.y..area.y + area.height {
        if let Some(cell) = buf.cell_mut((divider_x, row)) {
            cell.set_symbol("\u{2502}");
            cell.set_style(div_style);
        }
    }

    let preview_x = divider_x.saturating_add(2);
    let preview_w = area.right().saturating_sub(preview_x);
    if preview_w < 12 {
        return;
    }

    let header_name = Path::new(rel)
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or(rel);
    let header_shown = crate::util::truncate_to_width(header_name, preview_w as usize);
    buf.set_line(
        preview_x,
        area.y,
        &Line::from(Span::styled(
            header_shown.into_owned(),
            Style::default()
                .fg(theme.accent_user)
                .bg(theme.bg_light)
                .add_modifier(Modifier::BOLD),
        )),
        preview_w,
    );

    let num_style = Style::default().fg(theme.gray_dim).bg(theme.bg_light);
    let code_style = Style::default().fg(theme.text_secondary).bg(theme.bg_light);
    let code_budget = (preview_w as usize).saturating_sub(5);
    for (idx, text) in preview_lines
        .into_iter()
        .take(area.height.saturating_sub(1) as usize)
        .enumerate()
    {
        let y = area.y + 1 + idx as u16;
        let line_no = format!("{:>3} ", idx + 1);
        let expanded = text.replace('\t', "  ");
        let shown = crate::util::truncate_to_width(&expanded, code_budget);
        let line = Line::from(vec![
            Span::styled(line_no, num_style),
            Span::styled(shown.into_owned(), code_style),
        ]);
        buf.set_line(preview_x, y, &line, preview_w);
    }
}

/// Read up to `max_lines` UTF-8 text lines from `cwd / rel` within a strict 4 KB budget.
/// Returns `None` for directories, symlinks escaping via `..`, unreadable files, or binary content.
fn read_bounded_preview_lines(cwd: &Path, rel: &str, max_lines: usize) -> Option<Vec<String>> {
    let rel_path = Path::new(rel);
    if rel_path.is_absolute()
        || rel_path
            .components()
            .any(|c| matches!(c, std::path::Component::ParentDir))
    {
        return None;
    }
    let full = cwd.join(rel_path);
    let meta = std::fs::metadata(&full).ok()?;
    if !meta.is_file() {
        return None;
    }
    let file = std::fs::File::open(&full).ok()?;
    let mut bytes = Vec::with_capacity(FILE_PREVIEW_MAX_BYTES as usize);
    file.take(FILE_PREVIEW_MAX_BYTES)
        .read_to_end(&mut bytes)
        .ok()?;
    if bytes.is_empty() || bytes.contains(&0) {
        return None;
    }
    // Trim any incomplete trailing UTF-8 sequence caused by the byte cap.
    let text = match std::str::from_utf8(&bytes) {
        Ok(valid) => valid,
        Err(err) => std::str::from_utf8(bytes.get(..err.valid_up_to())?).ok()?,
    };
    let lines: Vec<String> = text
        .lines()
        .take(max_lines)
        .map(ToOwned::to_owned)
        .collect();
    (!lines.is_empty()).then_some(lines)
}

/// Desired height for the dropdown: the separator row plus min(results, max_rows).
pub fn dropdown_height(file_search: &FileSearchState, max_rows: u16) -> u16 {
    if !file_search.is_visible() {
        return 0;
    }
    let result_rows = (file_search.result_count() as u16).min(max_rows);
    1 + result_rows // separator + results
}

/// Non-selected prefix: same width as the arrow, just spaces.
const ITEM_PREFIX: &str = "  ";
const PREFIX_WIDTH: u16 = crate::glyphs::PROMPT_ARROW_WIDTH;

/// Render a single fuzzy match item with character-level match highlighting.
#[allow(clippy::too_many_arguments)]
fn render_fuzzy_item(
    buf: &mut Buffer,
    x: u16,
    y: u16,
    width: u16,
    item: &FuzzyMatchResult,
    is_selected: bool,
    is_hovered: bool,
    hover_bg: ratatui::style::Color,
    dir_mode: bool,
    theme: &Theme,
) {
    if width < PREFIX_WIDTH + 1 {
        return;
    }

    let path_str = item.path.to_string();
    let path = normalize_display_path(&path_str);

    let embed = crate::views::modal_window::embedded_row_style(theme, is_selected);
    let row_bg = match embed {
        Some(e) => e.bg,
        None if is_selected => theme.bg_visual,
        None if is_hovered => hover_bg,
        None => theme.bg_light,
    };
    let text_fg = embed.map_or(theme.text_primary, |e| e.fg(theme.text_primary));
    let bold = if is_selected {
        Modifier::BOLD
    } else {
        Modifier::empty()
    };

    // Fill the row with background.
    for col in x..x + width {
        if let Some(cell) = buf.cell_mut((col, y)) {
            cell.set_char(' ');
            cell.set_style(Style::default().bg(row_bg));
        }
    }

    // Arrow on the selected row, blank gutter on the rest.
    let prefix = if is_selected {
        crate::glyphs::prompt_arrow()
    } else {
        ITEM_PREFIX
    };
    let prefix_style = Style::default().fg(text_fg).bg(row_bg).add_modifier(bold);
    for (i, ch) in prefix.chars().enumerate() {
        let px = x + i as u16;
        if px < x + width
            && let Some(cell) = buf.cell_mut((px, y))
        {
            cell.set_char(ch);
            cell.set_style(if is_selected {
                prefix_style
            } else {
                Style::default().bg(row_bg)
            });
        }
    }

    // Styles: primary FG for text (not dimmed), BLUE for match chars.
    // Selected rows get bold via the modifier.
    let match_style = Style::default()
        .fg(embed.map_or(theme.fuzzy_accent, |e| e.fg(theme.fuzzy_accent)))
        .bg(row_bg)
        .add_modifier(bold);
    let normal_style = Style::default().fg(text_fg).bg(row_bg).add_modifier(bold);

    // Render path characters after prefix, with match highlighting.
    let mut indices = item.indices.as_slice();
    let mut col = x + PREFIX_WIDTH;
    let max_col = x + width;

    for (char_idx, (byte_idx, ch)) in path.char_indices().enumerate() {
        let ch_width = unicode_width::UnicodeWidthChar::width(ch).unwrap_or(0) as u16;
        if col + ch_width > max_col {
            // Truncation: replace last visible char with '…'
            if col > x + PREFIX_WIDTH
                && let Some(cell) = buf.cell_mut((col.saturating_sub(1), y))
            {
                cell.set_char('…');
            }
            break;
        }

        let is_match = indices.first() == Some(&(char_idx as u32));
        if is_match {
            indices = indices.get(1..).unwrap_or(&[]);
        }

        let style = if is_match { match_style } else { normal_style };

        // Write the character.
        let Some(ch_str) = path.get(byte_idx..byte_idx + ch.len_utf8()) else {
            break;
        };
        if let Some(cell) = buf.cell_mut((col, y)) {
            cell.set_symbol(ch_str);
            cell.set_style(style);
        }
        // For wide chars, fill continuation cell.
        if ch_width > 1 {
            for w in 1..ch_width {
                if let Some(cell) = buf.cell_mut((col + w, y)) {
                    cell.set_char(' ');
                    cell.set_style(style);
                }
            }
        }
        col += ch_width;
    }

    // In dir mode, append '/' after the path.
    if dir_mode
        && col < max_col
        && let Some(cell) = buf.cell_mut((col, y))
    {
        cell.set_char('/');
        cell.set_style(normal_style);
    }

    // Terminal theme (Reset bands): reverse video; no-op on RGB themes.
    if embed.is_none() {
        let row_rect = Rect {
            x,
            y,
            width,
            height: 1,
        };
        if is_selected {
            buf.set_style(row_rect, theme.selection_overlay());
        } else if is_hovered {
            buf.set_style(row_rect, theme.hover_overlay());
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn bounded_preview_reads_text_and_rejects_binary_or_parent_traversal() {
        let dir = tempfile::tempdir().expect("tempdir");
        let file = dir.path().join("sample.rs");
        std::fs::write(&file, "fn main() {\n    println!(\"hi\");\n}\n").unwrap();
        let lines = read_bounded_preview_lines(dir.path(), "sample.rs", 5).expect("preview lines");
        assert_eq!(lines[0], "fn main() {");
        assert_eq!(lines[1], "    println!(\"hi\");");

        let bin = dir.path().join("blob.bin");
        std::fs::write(&bin, [0u8, 1, 2, 3]).unwrap();
        assert!(read_bounded_preview_lines(dir.path(), "blob.bin", 5).is_none());
        assert!(read_bounded_preview_lines(dir.path(), "../etc/passwd", 5).is_none());
    }
}
