//! Minimal-mode todo panel: the persistent list shown directly above the prompt while a turn has todos.
//!
//! It auto-hides once every todo is done (so a finished list doesn't linger), unless pinned open with `Ctrl+T` ([`todo_panel_visible`]).
//! The overlay host sizes the idle viewport with [`todo_panel_height`] so the prompt sits right after the panel.
//! [`draw_live`](super::live::draw_live) paints it with [`todo_panel_lines`] and [`render_todo_panel`].
//! It mirrors the full-TUI `TodoPane` glyphs and colors without its interactive controls.

use ratatui::buffer::Buffer;
use ratatui::layout::Rect;
use ratatui::style::{Color, Modifier, Style};
use ratatui::text::{Line, Span};

use aster_pager::theme::Theme;
use aster_shell::tools::TodoStatus;

/// Default cap on visible todo rows (the last becomes a `+N more` overflow row); `Ctrl+T` expands past it.
pub(super) const MAX_TODO_ROWS: u16 = 8;

/// It hides when there are no todos, or when every todo is finished, so a completed list doesn't linger.
pub(super) fn todo_panel_visible(
    agent: &aster_pager::app::agent_view::AgentView,
    force: bool,
) -> bool {
    let todos = agent.todo.todos();
    if todos.is_empty() {
        return false;
    }
    if force {
        return true;
    }
    agent.todo.has_live_active_todos()
}

/// Rows the todo panel will occupy, capped at [`MAX_TODO_ROWS`]; 0 when hidden or there are no todos (see [`todo_panel_visible`]).
/// The overlay host uses this to size the idle viewport so the prompt sits right after the committed conversation (no bottom-pin, no gap).
pub(super) fn todo_panel_height(
    agent: &aster_pager::app::agent_view::AgentView,
    force: bool,
) -> u16 {
    if !todo_panel_visible(agent, force) {
        return 0;
    }
    let len = agent.todo.todos().len() as u16;
    // Ctrl+T (force) expands the full list (clamped to the screen by the caller); otherwise cap at `MAX_TODO_ROWS` with a `+N more` overflow row
    if force { len } else { len.min(MAX_TODO_ROWS) }
}

/// Render the persistent todo panel into `area` (one line per item).
/// Background is reset so the panel inherits the terminal's own background (transparency), matching the rest of the minimal live region.
pub(super) fn render_todo_panel(
    buf: &mut Buffer,
    area: Rect,
    theme: &Theme,
    lines: &[Line<'static>],
) {
    let area = area.intersection(buf.area);
    buf.set_style(area, theme.muted().bg(Color::Reset));
    for (i, line) in lines.iter().enumerate() {
        let y = area.y + i as u16;
        if y >= area.y + area.height {
            break;
        }
        buf.set_line(area.x, y, line, area.width);
    }
}

/// Build the persistent todo-panel lines (a status glyph and the content per item), shown directly above the prompt while there are todos.
/// Capped to `max_rows` (the last row becomes `… +N more` on overflow); empty when there are no todos.
/// Mirrors the full-TUI `TodoPane`'s glyphs and colors.
pub(super) fn todo_panel_lines(
    agent: &aster_pager::app::agent_view::AgentView,
    max_rows: u16,
    force: bool,
) -> Vec<Line<'static>> {
    let todos = agent.todo.todos();
    if todos.is_empty() || max_rows == 0 {
        return Vec::new();
    }
    let theme = Theme::current();
    let cap = max_rows as usize;
    let overflow = todos.len() > cap;
    // Leave the last row for the overflow marker when truncating.
    let shown = if overflow {
        cap.saturating_sub(1)
    } else {
        todos.len()
    };

    let mut lines: Vec<Line<'static>> = todos
        .iter()
        .take(shown)
        .map(|t| {
            let (glyph, style) = match t.status {
                TodoStatus::Pending => ("\u{25a1}", Style::default().fg(theme.text_primary)),
                TodoStatus::InProgress => (
                    "\u{25b6}",
                    Style::default()
                        .fg(theme.warning)
                        .add_modifier(Modifier::BOLD),
                ),
                TodoStatus::Completed => (aster_pager::glyphs::check_mark(), theme.muted()),
                TodoStatus::Cancelled => (
                    aster_pager::glyphs::ballot_x(),
                    theme.muted().add_modifier(Modifier::CROSSED_OUT),
                ),
            };
            let content = truncate_chars(t.content.lines().next().unwrap_or("").trim(), 64);
            // No leading pad: the caller places the panel at the shared live-region left edge (`live::live_left_inset` = 0, flush-left)
            // That lines the glyph column up with committed `◆` bullets and the prompt `❯`
            Line::from(vec![
                Span::styled(format!("{glyph} "), style),
                Span::styled(content, style),
            ])
        })
        .collect();

    if overflow {
        let remaining = todos.len() - shown;
        // When collapsed, advertise the chord that expands the full list; when already forced open (still overflowing a tiny screen) drop the hint
        let label = if force {
            format!("\u{2026} +{remaining} more")
        } else {
            format!("\u{2026} +{remaining} more \u{00b7} ctrl+t to expand")
        };
        lines.push(Line::from(Span::styled(label, theme.dim())));
    }
    lines
}

/// Truncate `s` to at most `max_cols` terminal display columns, appending `…` when shortened.
/// Uses display width so CJK characters do not overflow narrow terminals.
fn truncate_chars(s: &str, max_cols: usize) -> String {
    use unicode_width::{UnicodeWidthChar, UnicodeWidthStr};
    if UnicodeWidthStr::width(s) <= max_cols {
        return s.to_string();
    }
    let budget = max_cols.saturating_sub(1);
    let mut out = String::new();
    let mut used = 0usize;
    for ch in s.chars() {
        let cw = UnicodeWidthChar::width(ch).unwrap_or(0);
        if used + cw > budget {
            break;
        }
        out.push(ch);
        used += cw;
    }
    out.push('…');
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use aster_pager::minimal_api;
    use aster_shell::tools::{TodoItem, TodoPriority};

    fn agent() -> aster_pager::app::agent_view::AgentView {
        minimal_api::test_agent_view(Some("s1"), std::path::PathBuf::from("/tmp"))
    }

    fn todo(content: &str, status: TodoStatus) -> TodoItem {
        TodoItem {
            content: content.into(),
            priority: TodoPriority::default(),
            status,
            meta: None,
        }
    }

    /// Plain text of a rendered line (span contents concatenated).
    fn line_text(line: &Line<'_>) -> String {
        line.spans.iter().map(|s| s.content.as_ref()).collect()
    }

    #[test]
    fn todo_panel_visibility_auto_hides_when_work_is_done() {
        use aster_pager::app::agent::AgentState;
        let mut a = agent();
        assert!(!todo_panel_visible(&a, false));

        // At least one unfinished todo shows the panel
        a.todo.update_todos(vec![
            todo("done", TodoStatus::Completed),
            todo("doing", TodoStatus::InProgress),
        ]);
        assert!(todo_panel_visible(&a, false));

        a.todo.update_todos(vec![
            todo("a", TodoStatus::Completed),
            todo("b", TodoStatus::Completed),
        ]);
        assert!(
            !todo_panel_visible(&a, false),
            "auto-hide once every todo is done and the turn is idle"
        );

        // The panel stays hidden even mid-turn, so a previous turn's finished list never lingers at the start of the next turn
        a.session.state = AgentState::TurnRunning;
        assert!(
            !todo_panel_visible(&a, false),
            "all-complete list hides even mid-turn"
        );

        // The Ctrl+T force-show pin overrides the auto-hide.
        a.session.state = AgentState::Idle;
        assert!(
            todo_panel_visible(&a, true),
            "Ctrl+T pin keeps a finished list visible"
        );
    }

    #[test]
    fn todo_panel_empty_when_no_todos() {
        assert!(todo_panel_lines(&agent(), 8, false).is_empty());
        // A zero cap also yields no lines, regardless of todos
        let mut a = agent();
        a.todo.update_todos(vec![todo("x", TodoStatus::Pending)]);
        assert!(todo_panel_lines(&a, 0, false).is_empty());
    }

    #[test]
    fn todo_panel_lists_items_with_status_glyphs() {
        let mut agent = agent();
        agent.todo.update_todos(vec![
            todo("done one", TodoStatus::Completed),
            todo("active item", TodoStatus::InProgress),
            todo("later", TodoStatus::Pending),
        ]);
        let lines = todo_panel_lines(&agent, 8, false);
        assert_eq!(lines.len(), 3);
        let [done, active, pending] = lines.as_slice() else {
            panic!("expected 3 todo lines: {lines:?}");
        };
        assert!(line_text(done).contains("done one"));
        assert!(
            line_text(active).contains("\u{25b6}"),
            "in-progress row uses the ▶ glyph"
        );
        assert!(line_text(active).contains("active item"));
        assert!(
            line_text(pending).contains("\u{25a1}"),
            "pending row uses the □ glyph"
        );
    }

    #[test]
    fn todo_panel_caps_with_overflow_row() {
        let mut agent = agent();
        agent.todo.update_todos(
            (0..10)
                .map(|i| todo(&format!("item {i}"), TodoStatus::Pending))
                .collect(),
        );
        let lines = todo_panel_lines(&agent, 4, false);
        assert_eq!(lines.len(), 4, "capped to max_rows");
        let Some(overflow) = lines.get(3) else {
            panic!("expected overflow row: {lines:?}");
        };
        assert!(
            line_text(overflow).contains("+7 more"),
            "got: {:?}",
            line_text(overflow)
        );
        assert!(
            line_text(overflow).contains("ctrl+t"),
            "overflow row advertises the expand chord: {:?}",
            line_text(overflow)
        );
    }

    #[test]
    fn cjk_titles_truncate_by_display_width() {
        use unicode_width::UnicodeWidthStr;
        let long_zh =
            "保护现有未提交改动并逐项复现和修复全部问题然后跑通定向与全量验证并核验发布产物清单";
        let truncated = truncate_chars(long_zh, 64);
        assert!(truncated.ends_with('…'), "{truncated}");
        assert!(
            UnicodeWidthStr::width(truncated.as_str()) <= 64,
            "width {} exceeded 64: {truncated}",
            UnicodeWidthStr::width(truncated.as_str())
        );
    }

    #[test]
    fn ephemeral_unfinished_plan_hides_when_turn_finishes_unless_pinned() {
        let mut a = agent();
        a.todo.apply_plan_update_with_source(
            vec![
                todo("step 1", TodoStatus::InProgress),
                todo("step 2", TodoStatus::Pending),
            ],
            false,
            false,
        );
        assert!(todo_panel_visible(&a, false));

        a.todo.on_turn_finished();
        assert!(
            !todo_panel_visible(&a, false),
            "stale ephemeral checklist must auto-hide in minimal mode once turn ends"
        );
        assert!(
            todo_panel_visible(&a, true),
            "Ctrl+T force-show still reveals the honest unfinished items"
        );
    }
}
