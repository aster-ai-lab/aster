use ratatui::buffer::Buffer;
use ratatui::layout::Rect;

use crate::app::app_view::SessionPickerEntry;
use crate::theme::Theme;

/// Which surface a picker fetch was issued for.
/// Results route back to the requesting host's storage only; a live picker on another host never absorbs them.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SessionPickerHost {
    /// Welcome-screen picker (`session_picker_*` fields on `AppView`).
    Welcome,
    /// `/resume` modal on the active agent (`ActiveModal::SessionPicker`).
    AgentModal,
    /// Dashboard picker (`AppView::dashboard_session_picker`).
    Dashboard,
}

/// Shared by dashboard picker paint and input so a copy change cannot update only one site.
pub(crate) const DASHBOARD_PICKER_TITLE: &str = "Open session";

/// State for one session-picker incarnation.
/// Host-agnostic: everything a picker accumulates between open and dismiss, nothing about how a host renders it or maps its keys.
#[derive(Debug)]
pub struct SessionPickerSurface {
    /// Incarnation identity; results apply only when it matches.
    pub generation: u64,
    pub state: crate::views::picker::PickerState,
    pub window: crate::views::modal_window::ModalWindowState,
    pub entries: Option<Vec<crate::app::app_view::SessionPickerEntry>>,
    pub loading: bool,
    pub lanes: crate::views::session_picker::SessionPickerLanes,
    pub content_results: Option<Vec<aster_shell::extensions::session_search::SearchSessionHit>>,
    pub content_loading: bool,
    /// Per-surface counters; the dashboard host does not share the welcome picker's `session_picker_list_seq` / `session_picker_deep_search_seq`.
    pub list_seq: u64,
    pub deep_search_seq: u64,
    /// Invalidates in-flight card-detail reads when this surface's rows or filters change.
    pub detail_seq: u64,
    pub entries_query: Option<String>,
    pub source_filter: crate::views::session_picker::SourceFilter,
    pub pending_delete: Option<crate::views::session_picker::PendingDelete>,
}

impl SessionPickerSurface {
    #[must_use]
    pub fn new(generation: u64) -> Self {
        Self {
            generation,
            state: crate::views::picker::PickerState::default(),
            window: crate::views::modal_window::ModalWindowState::new(),
            entries: None,
            loading: false,
            lanes: Default::default(),
            content_results: None,
            content_loading: false,
            list_seq: 0,
            deep_search_seq: 0,
            detail_seq: 0,
            entries_query: None,
            source_filter: Default::default(),
            pending_delete: None,
        }
    }
}

pub(crate) enum SessionPickerRenderMode<'a> {
    Fullscreen,
    Modal {
        window: &'a mut crate::views::modal_window::ModalWindowState,
        title: &'a str,
    },
}

pub(crate) struct SessionPickerRenderCtx<'a> {
    pub(crate) state: &'a mut crate::views::picker::PickerState,
    pub(crate) sessions: Option<&'a [SessionPickerEntry]>,
    pub(crate) cwd: &'a std::path::Path,
    pub(crate) loading: bool,
    pub(crate) pending_hint: Option<crate::views::shortcuts_bar::PendingHint>,
    pub(crate) shortcuts_area: Option<Rect>,
    pub(crate) content_results:
        Option<&'a [aster_shell::extensions::session_search::SearchSessionHit]>,
    pub(crate) content_loading: bool,
    pub(crate) entries_query: Option<&'a str>,
    pub(crate) tick: u64,
    pub(crate) grouped: bool,
    pub(crate) source_filter: crate::views::session_picker::SourceFilter,
    pub(crate) pending_delete: bool,
    pub(crate) chat_mode: bool,
}

pub(crate) fn render_session_picker(
    area: Rect,
    buf: &mut Buffer,
    theme: &Theme,
    mode: SessionPickerRenderMode<'_>,
    ctx: &mut SessionPickerRenderCtx<'_>,
) -> crate::views::picker::PickerHitAreas {
    match mode {
        SessionPickerRenderMode::Fullscreen => {
            crate::views::welcome::render_session_picker_body(area, buf, theme, ctx)
        }
        SessionPickerRenderMode::Modal { window, title } => {
            render_simple_session_picker_modal(area, buf, theme, window, title, ctx)
        }
    }
}

pub(crate) fn render_session_picker_search_bar(
    buf: &mut Buffer,
    area: Rect,
    theme: &Theme,
    state: &crate::views::picker::PickerState,
) {
    let label = state.search_label(area.width);
    crate::views::picker::render_picker_search_bar_with_label(
        buf,
        area.x,
        area.y,
        area.width,
        theme,
        label,
        state,
        state.search_active,
        true,
        Some(theme.bg_base),
    );
    let label_w = u16::try_from(label.len()).unwrap_or(0);
    if state.search_active {
        let width = label_w.min(area.width);
        if width > 0 {
            buf.set_style(
                Rect::new(area.x, area.y, width, 1),
                ratatui::style::Style::default()
                    .fg(theme.text_primary)
                    .add_modifier(ratatui::style::Modifier::BOLD),
            );
        }
    } else if !state.query().is_empty() {
        let start = area.x.saturating_add(label_w);
        let width = area.x.saturating_add(area.width).saturating_sub(start);
        if width > 0 {
            buf.set_style(Rect::new(start, area.y, width, 1), theme.dim());
        }
    }
}

fn empty_hit_areas() -> crate::views::picker::PickerHitAreas {
    crate::views::picker::PickerHitAreas {
        close_button: Rect::default(),
        search_bar: Rect::default(),
        item_rects: vec![],
        entry_indices: vec![],
        tab_rects: vec![],
        filter_rect: None,
    }
}

fn render_simple_session_picker_modal(
    area: Rect,
    buf: &mut Buffer,
    theme: &Theme,
    window: &mut crate::views::modal_window::ModalWindowState,
    title: &str,
    ctx: &mut SessionPickerRenderCtx<'_>,
) -> crate::views::picker::PickerHitAreas {
    use crate::views::modal_window::{ModalSizing, ModalWindowConfig, Shortcut};
    use crate::views::picker::{self, PickerField};

    let mut shortcuts = vec![
        Shortcut::UP,
        Shortcut::DOWN,
        Shortcut {
            label: "Enter select",
            clickable: true,
            id: crate::views::modal_window::footer_key::ENTER,
        },
        Shortcut {
            label: "/ search",
            clickable: true,
            id: crate::views::modal_window::footer_key::SEARCH,
        },
        Shortcut {
            label: "Esc close",
            clickable: true,
            id: crate::views::modal_window::footer_key::ESC,
        },
    ];
    let mut sizing = ModalSizing {
        width_pct: 0.65,
        max_width: 120,
        min_width: 48,
        v_margin: 4,
        h_pad: 2,
        v_pad: 1,
        footer_lines: 2,
    }
    .fit_picker(area, &shortcuts);

    if ctx.sessions.is_none() {
        sizing = sizing.fit_body_rows(area, 5);
    } else if !ctx.loading
        && let Some(sessions) = ctx.sessions
        && ctx.state.expanded.is_empty()
    {
        sizing = fit_session_list(sizing, area, sessions);
    }
    ctx.state.filter_area = None;
    let query =
        crate::views::session_picker::effective_filter_query(ctx.state.query(), ctx.entries_query);
    let sessions = ctx.sessions.unwrap_or(&[]);
    let filtered =
        crate::app::app_view::filter_session_entries(ctx.sessions, query, ctx.source_filter);
    shortcuts.retain_mut(|shortcut| match shortcut.id {
        crate::views::modal_window::footer_key::UP
        | crate::views::modal_window::footer_key::DOWN
        | crate::views::modal_window::footer_key::ENTER => !filtered.is_empty(),
        crate::views::modal_window::footer_key::SEARCH => !ctx.state.search_active,
        crate::views::modal_window::footer_key::ESC => {
            if ctx.state.search_active {
                shortcut.label = "Esc list";
            } else if !ctx.state.query().is_empty() {
                shortcut.label = "Esc clear";
            }
            true
        }
        _ => true,
    });
    sizing = sizing.reserve_body(area, &mut shortcuts, 4);
    let modal_config = ModalWindowConfig {
        title,
        tabs: None,
        shortcuts: &shortcuts,
        sizing,
        fold_info: None,
    };
    let Some(modal) =
        crate::views::modal_window::render_modal_window(buf, area, window, &modal_config, theme)
    else {
        ctx.state.hit_areas = None;
        return empty_hit_areas();
    };

    let content = modal.content;
    render_session_picker_search_bar(
        buf,
        Rect::new(content.x, content.y, content.width, 1),
        theme,
        ctx.state,
    );
    let separator_y = content.y + 1;
    if separator_y < content.y + content.height {
        picker::render_divider(
            buf,
            modal.inner_x,
            separator_y,
            modal.inner_width,
            theme,
            Some(theme.bg_base),
        );
    }

    let entries_area = Rect {
        x: content.x,
        y: separator_y + 1,
        width: content.width,
        height: content
            .height
            .saturating_sub(separator_y.saturating_add(1).saturating_sub(content.y)),
    };
    let (list_area, detail_area) =
        session_picker_columns(entries_area, !ctx.loading && !filtered.is_empty());
    let built = crate::views::session_picker::build_session_entry_data(
        sessions,
        &filtered,
        ctx.state,
        list_area.width,
    );
    let fields: Vec<Vec<PickerField<'_>>> = built
        .iter()
        .map(|entry| {
            entry
                .field_data
                .iter()
                .map(|(label, value)| PickerField { label, value })
                .collect()
        })
        .collect();
    let current_repo = crate::views::session_picker::repo_name_from_cwd(&ctx.cwd.to_string_lossy());
    let detail = detail_area.map(|area| {
        let map = crate::views::session_picker::build_entry_map(
            ctx.sessions,
            None,
            query,
            true,
            false,
            ctx.source_filter,
            Some(current_repo.as_str()),
        );
        (area, map)
    });
    let (mut entries, non_selectable) = crate::views::session_picker::build_grouped_picker_entries(
        sessions,
        &filtered,
        &built,
        &fields,
        ctx.state,
        Some(current_repo.as_str()),
    );
    crate::views::session_picker::fit_session_ages(&mut entries, list_area.width);
    let content_hit = picker::render_picker_content_with_scrollbar_x(
        buf,
        list_area,
        theme,
        ctx.state,
        &entries,
        &non_selectable,
        &[],
        Some(theme.bg_base),
        ctx.loading,
        ctx.tick,
        if detail.is_some() {
            list_area.right() - 1
        } else {
            modal.inner_x + modal.inner_width - 1
        },
    );
    if let Some((detail_rect, map)) = detail {
        let selected = selected_session(&map, ctx.state.selected, sessions, None);
        render_session_detail_area(buf, detail_rect, selected, theme);
    }
    crate::views::picker::PickerHitAreas {
        close_button: Rect::default(),
        search_bar: Rect::new(content.x, content.y, content.width, 1),
        item_rects: content_hit.item_rects,
        entry_indices: content_hit.entry_indices,
        tab_rects: vec![],
        filter_rect: None,
    }
}

fn session_detail_snippet(entry: &SessionPickerEntry) -> Option<(&'static str, &str)> {
    entry
        .last_recap
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(|s| ("Recap", s))
        .or_else(|| {
            entry
                .last_turn_summary
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(|s| ("Last turn", s))
        })
        .or_else(|| {
            entry
                .card_detail
                .as_ref()
                .map(|d| d.first_prompt_preview.trim())
                .filter(|s| !s.is_empty())
                .map(|s| ("Prompt", s))
        })
}

/// Measure only the visible results. A top anchor independent of the query
/// prevents recentring the input when a match expands or the last match goes away.
pub(crate) fn session_modal_area(
    area: Rect,
    sizing: &crate::views::modal_window::ModalSizing,
    entries: &[crate::views::picker::PickerEntry<'_>],
    selected: Option<&SessionPickerEntry>,
    hint: bool,
    loading: bool,
) -> Rect {
    if crate::views::modal_window::embedded() {
        return area;
    }
    // Leave a full short viewport for the list, metadata and wrapped controls.
    let top = (area.height / 5).min(area.height.saturating_sub(18));
    let available = area.height - top;
    let chrome = 2 + sizing.v_pad + sizing.footer_lines;
    let header = 2 + u16::from(hint);
    let body = Rect::new(
        0,
        0,
        sizing.content_width(area),
        available.saturating_sub(chrome + header),
    );
    let (list, preview) = session_picker_columns(body, !loading && !entries.is_empty());
    let mut rows = 0;
    if !loading {
        for (i, entry) in entries.iter().enumerate() {
            rows += entry.height(i, list.width);
            if rows >= usize::from(body.height) {
                break;
            }
        }
    }
    if let Some(preview) = preview {
        // Two heading lines, a gap, four metadata rows and an optional excerpt.
        let extra = selected
            .and_then(session_detail_snippet)
            .map_or(0, |(_, text)| {
                let line = ratatui::text::Line::from(text.replace('\n', " "));
                2 + crate::render::wrapping::word_wrap_line(&line, usize::from(preview.width)).len()
            });
        rows = rows.max(7 + extra);
    }
    let visible = rows.max(2).min(usize::from(body.height)) as u16;
    Rect {
        y: area.y + top,
        height: available.min(chrome + header + visible),
        ..area
    }
}

/// Fit the unfiltered list so editing search text never moves the search field.
pub(crate) fn fit_session_list(
    sizing: crate::views::modal_window::ModalSizing,
    area: Rect,
    sessions: &[SessionPickerEntry],
) -> crate::views::modal_window::ModalSizing {
    let available = Rect::new(0, 0, sizing.content_width(area), area.height);
    if sessions.len() >= usize::from(area.height) {
        return sizing;
    }
    let preview = session_picker_columns(available, !sessions.is_empty())
        .1
        .is_some();
    if preview
        && sessions
            .iter()
            .any(|entry| session_detail_snippet(entry).is_some())
    {
        return sizing;
    }
    let groups = sessions
        .iter()
        .map(|entry| entry.repo_name.as_str())
        .collect::<std::collections::HashSet<_>>()
        .len();
    // Search and divider, one heading per repository, one gap between groups.
    let rows = 2 + sessions.len().max(1) + groups + groups.saturating_sub(1);
    // Preview may use two title lines, a gap, and four metadata lines below search and divider.
    sizing.fit_body_rows(area, if preview { rows.max(9) } else { rows })
}

/// Split only when the result list and preview both have room to be useful.
pub(crate) fn session_picker_columns(area: Rect, has_entries: bool) -> (Rect, Option<Rect>) {
    if area.width < 84 || area.height < 6 || !has_entries {
        return (area, None);
    }
    let left_width = (u32::from(area.width) * 54 / 100) as u16;
    let detail_x = area.x + left_width + 2;
    (
        Rect {
            width: left_width,
            ..area
        },
        Some(Rect {
            x: detail_x,
            width: area.right() - detail_x,
            ..area
        }),
    )
}

pub(crate) fn selected_session<'a>(
    map: &[Option<crate::views::session_picker::PickerItem>],
    selected: usize,
    sessions: &'a [SessionPickerEntry],
    hits: Option<&[aster_shell::extensions::session_search::SearchSessionHit]>,
) -> Option<&'a SessionPickerEntry> {
    use crate::views::session_picker::PickerItem;

    match map.get(selected)?.as_ref()? {
        PickerItem::Fuzzy { original_index } => sessions.get(*original_index),
        PickerItem::Content { hit_index } => {
            let session_id = &hits?.get(*hit_index)?.session_id;
            sessions.iter().find(|entry| {
                &entry.id == session_id && !crate::app::is_foreign_picker_source(&entry.source)
            })
        }
    }
    .filter(|entry| !crate::app::is_foreign_picker_source(&entry.source))
}

pub(crate) fn render_session_detail_area(
    buf: &mut Buffer,
    area: Rect,
    entry: Option<&SessionPickerEntry>,
    theme: &Theme,
) {
    let div_style = ratatui::style::Style::default()
        .fg(theme.gray_dim)
        .bg(theme.bg_base);
    for row in area.y..area.bottom() {
        if let Some(cell) = buf.cell_mut((area.x.saturating_sub(2), row)) {
            cell.set_symbol("\u{2502}");
            cell.set_style(div_style);
        }
    }
    if let Some(entry) = entry {
        render_session_detail_pane(buf, area, entry, theme);
    }
}

/// Right-hand master-detail preview pane for the selected session in wide session-picker modals.
fn render_session_detail_pane(
    buf: &mut Buffer,
    area: Rect,
    entry: &crate::app::app_view::SessionPickerEntry,
    theme: &Theme,
) {
    use ratatui::style::{Modifier, Style};
    use ratatui::text::{Line, Span};

    if area.width < 12 || area.height < 3 {
        return;
    }
    let bg = Style::default().bg(theme.bg_base);
    let title_style = bg.fg(theme.text_primary).add_modifier(Modifier::BOLD);
    let label_style = bg.fg(theme.gray);
    let value_style = bg.fg(theme.text_secondary);
    let accent_style = bg.fg(theme.accent_user).add_modifier(Modifier::BOLD);

    let mut y = area.y;
    let bottom = area.y + area.height;
    let max_w = area.width as usize;

    let heading = if entry.summary.trim().is_empty() {
        "(no prompt)"
    } else {
        entry.summary.trim()
    };
    let title_line = Line::from(Span::styled(heading.to_string(), title_style));
    let wrapped_title = crate::render::wrapping::word_wrap_line(&title_line, max_w);
    for line in wrapped_title.into_iter().take(2) {
        if y >= bottom {
            return;
        }
        buf.set_line(area.x, y, &line, area.width);
        y += 1;
    }
    y += 1; // breathing room

    let mut push_kv = |buf: &mut Buffer, y: &mut u16, key: &str, val: &str| {
        if *y >= bottom || val.is_empty() {
            return;
        }
        let prefix = format!("{key:<8} ");
        let val_budget = max_w.saturating_sub(prefix.len());
        let shown = crate::util::truncate_to_width(val, val_budget).into_owned();
        let line = Line::from(vec![
            Span::styled(prefix, label_style),
            Span::styled(shown, value_style),
        ]);
        buf.set_line(area.x, *y, &line, area.width);
        *y += 1;
    };

    push_kv(buf, &mut y, "ID", &entry.id);
    let short_dir = crate::util::abbreviate_path(&entry.cwd);
    push_kv(buf, &mut y, "Dir", &short_dir);
    if let Some(ref model) = entry.model_id {
        push_kv(buf, &mut y, "Model", model);
    }
    let updated = crate::views::session_picker::format_time_ago(
        entry.last_active_at.unwrap_or(entry.updated_at),
    );
    let stats = if let Some(ref detail) = entry.card_detail {
        format!(
            "{} turns · {} tools · {updated}",
            detail.turn_count, detail.tool_call_count
        )
    } else if entry.num_messages > 0 {
        format!("{} msgs · {updated}", entry.num_messages)
    } else {
        updated
    };
    push_kv(buf, &mut y, "Activity", &stats);

    if let Some((section, body)) = session_detail_snippet(entry)
        && y + 2 < bottom
    {
        y += 1;
        buf.set_line(
            area.x,
            y,
            &Line::from(Span::styled(section, accent_style)),
            area.width,
        );
        y += 1;
        let body_line = Line::from(Span::styled(body.replace('\n', " "), value_style));
        let wrapped = crate::render::wrapping::word_wrap_line(&body_line, max_w);
        for line in wrapped {
            if y >= bottom {
                break;
            }
            buf.set_line(area.x, y, &line, area.width);
            y += 1;
        }
    }
}

#[cfg(test)]
mod tests {
    use ratatui::buffer::Buffer;
    use ratatui::layout::Rect;
    use ratatui::style::Modifier;

    use super::render_session_picker_search_bar;
    use crate::theme::Theme;

    fn paint_inactive_query(theme: &Theme) -> Buffer {
        let area = Rect::new(0, 0, 40, 1);
        let mut buf = Buffer::empty(area);
        let mut state = crate::views::picker::PickerState::default();
        state.search_active = false;
        state.set_query("alpha");
        render_session_picker_search_bar(&mut buf, area, theme, &state);
        buf
    }

    fn row_text(buf: &Buffer) -> String {
        (0..buf.area.width).fold(String::new(), |mut text, x| {
            if let Some(cell) = buf.cell((x, 0)) {
                text.push_str(cell.symbol());
            }
            text
        })
    }

    fn assert_inactive_query_is_dim(theme: &Theme) {
        let buf = paint_inactive_query(theme);
        let text = row_text(&buf);
        assert!(
            text.contains(" search:"),
            "idle query must keep the search label, got {text:?}"
        );
        assert!(
            !text.contains(">search:"),
            "idle query must not use the editing marker, got {text:?}"
        );
        assert!(
            text.contains("alpha"),
            "idle query must keep the typed text, got {text:?}"
        );

        let label_w = u16::try_from(" search: ".len()).unwrap_or(0);
        let mut saw_query = false;
        for x in label_w..buf.area.width {
            let Some(cell) = buf.cell((x, 0)) else {
                continue;
            };
            if cell.symbol().trim().is_empty() {
                continue;
            }
            saw_query = true;
            let dim = theme.dim();
            if theme.is_bandless() {
                assert!(
                    cell.modifier.contains(Modifier::DIM),
                    "terminal-native idle query must use DIM, got {cell:?}"
                );
            } else if let Some(fg) = dim.fg {
                assert_eq!(cell.fg, fg, "idle query must use theme.dim(), got {cell:?}");
            }
        }
        assert!(saw_query, "query glyphs missing from {text:?}");

        let caret = (0..buf.area.width).any(|x| {
            buf.cell((x, 0)).is_some_and(|cell| {
                if theme.is_bandless() {
                    cell.modifier.contains(Modifier::REVERSED)
                } else {
                    cell.bg == theme.text_primary
                }
            })
        });
        assert!(!caret, "idle query must not paint a caret, got {text:?}");
    }

    #[test]
    fn inactive_nonempty_query_is_dim_without_a_caret() {
        assert_inactive_query_is_dim(&Theme::groknight());
        assert_inactive_query_is_dim(&Theme::terminal());
    }

    #[test]
    fn focused_search_label_uses_the_title_color() {
        let theme = Theme::groknight();
        let area = Rect::new(0, 0, 40, 1);
        let mut buf = Buffer::empty(area);
        let mut state = crate::views::picker::PickerState::default();
        state.search_active = true;
        render_session_picker_search_bar(&mut buf, area, &theme, &state);
        let text = row_text(&buf);
        assert!(text.contains(" search:"), "{text:?}");
        assert!(!text.contains('>'), "{text:?}");
        let labeled = (0..buf.area.width).any(|x| {
            buf.cell((x, 0)).is_some_and(|cell| {
                cell.symbol() == "s"
                    && cell.fg == theme.text_primary
                    && cell.modifier.contains(Modifier::BOLD)
            })
        });
        assert!(labeled, "focused label must match the modal title color");
    }
}
