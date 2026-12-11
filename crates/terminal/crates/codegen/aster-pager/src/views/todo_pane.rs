//! Renders `TodoItem`s from `aster-tools` in a `ListPane`.
//!
//! Wraps the canonical `TodoItem` type with a `ListItem` implementation that provides status-icon prefixes and styled content.

use aster_shell::tools::{TodoItem, TodoStatus};
use ratatui::style::{Color, Modifier, Style};
use ratatui::text::{Line, Span};

use super::list_pane::ListItem;

#[derive(Debug, Clone, Copy)]
pub struct TodoStatusStyle {
    pub icon_fg: Color,
    pub text_style: Style,
}

#[derive(Debug, Clone, Copy)]
pub struct TodoPaneStyle {
    pub pending: TodoStatusStyle,
    pub in_progress: TodoStatusStyle,
    pub completed: TodoStatusStyle,
    pub cancelled: TodoStatusStyle,
}

fn task_title(content: &str) -> &str {
    content
        .lines()
        .map(str::trim)
        .find(|line| !line.is_empty())
        .unwrap_or("")
}

impl Default for TodoPaneStyle {
    fn default() -> Self {
        // The theme quantizes colors for terminal compatibility
        let theme = crate::theme::Theme::current();

        Self {
            pending: TodoStatusStyle {
                icon_fg: theme.gray_bright,
                text_style: Style::default().fg(theme.text_primary),
            },
            in_progress: TodoStatusStyle {
                icon_fg: theme.text_primary,
                text_style: Style::default()
                    .fg(theme.text_primary)
                    .add_modifier(Modifier::BOLD),
            },
            completed: TodoStatusStyle {
                icon_fg: theme.accent_success,
                text_style: Style::default().fg(theme.gray_bright),
            },
            cancelled: TodoStatusStyle {
                icon_fg: theme.accent_error,
                text_style: Style::default()
                    .fg(theme.gray_bright)
                    .add_modifier(Modifier::CROSSED_OUT),
            },
        }
    }
}

/// A `TodoItem` wrapped for display in a `ListPane`.
///
/// Caches the styled `Line` for `content()` and generates a status-icon `prefix()` per frame.
#[derive(Debug, Clone)]
pub struct TodoListEntry {
    /// Unique ID (index in the todo list, or a stable ID from the model).
    pub id: u64,
    pub item: TodoItem,
    styled: Line<'static>,
    status_style: TodoStatusStyle,
}

impl TodoListEntry {
    pub fn new(id: u64, item: TodoItem, style: &TodoPaneStyle) -> Self {
        let status_style = match item.status {
            TodoStatus::Pending => style.pending,
            TodoStatus::InProgress => style.in_progress,
            TodoStatus::Completed => style.completed,
            TodoStatus::Cancelled => style.cancelled,
        };
        let display_text = task_title(&item.content).to_owned();
        let styled = Line::from(Span::styled(display_text, status_style.text_style));
        Self {
            id,
            item,
            styled,
            status_style,
        }
    }

    fn icon(&self) -> &'static str {
        match self.item.status {
            TodoStatus::Pending => "□",
            TodoStatus::InProgress => "▶",
            TodoStatus::Completed => crate::glyphs::check_mark(),
            TodoStatus::Cancelled => crate::glyphs::ballot_x(),
        }
    }
}

impl ListItem for TodoListEntry {
    fn content(&self) -> &Line<'_> {
        &self.styled
    }

    fn prefix(&self) -> Option<Line<'_>> {
        let icon = self.icon();
        Some(Line::from(vec![
            Span::styled(icon, Style::default().fg(self.status_style.icon_fg)),
            Span::raw(" "),
        ]))
    }

    fn stable_id(&self) -> u64 {
        self.id
    }

    fn search_text(&self) -> &str {
        &self.item.content
    }
}

use crossterm::event::{KeyCode, KeyEvent, MouseEventKind};
use ratatui::buffer::Buffer;
use ratatui::layout::Rect;
use ratatui::widgets::StatefulWidget;

use crate::appearance::LayoutConfig;
use crate::theme::ThemeKind;

use super::list_pane::{ListPane, ListPaneConfig, ListPaneState, ListPaneStyle, WrapMode};
use super::overlay::OverlayState;

/// Feeds the placeholder message shown when the pane is empty.
/// Counts ALL items regardless of the `show_done` filter.
#[derive(Debug, Clone, Copy, Default)]
pub struct TodoCounts {
    pub in_progress: usize,
    pub pending: usize,
    pub completed: usize,
    pub cancelled: usize,
}

impl TodoCounts {
    pub fn total(&self) -> usize {
        self.in_progress + self.pending + self.completed + self.cancelled
    }
}

fn empty_placeholder_message(todos_empty: bool, counts: TodoCounts) -> String {
    if todos_empty {
        return "No tasks.".into();
    }
    match (counts.completed, counts.cancelled) {
        (_, 0) => "All done.".into(),
        (0, c) => format!("{c} cancelled."),
        (d, c) => format!("{d} done. {c} cancelled."),
    }
}

/// Absolute maximum height (in lines) the todo pane will request.
const MAX_TODO_HEIGHT: u16 = 10;

/// Maximum fraction of total view height the todo pane may occupy.
const MAX_TODO_FRACTION: f32 = 0.20;

/// Owns the raw `TodoItem` data, the filtered `TodoListEntry` cache, `ListPaneState`, and style config.
/// `AgentView` holds a single `TodoPane` and delegates input and render to it.
pub struct TodoPane {
    pub(crate) goal_status: Option<aster_acp_lib::GoalPlanStatus>,
    /// Raw todo items from ACP Plan updates.
    todos: Vec<TodoItem>,
    /// Filtered and styled entries for `ListPane` rendering.
    /// Rebuilt from `todos` at the start of each `render()` call.
    entries: Vec<TodoListEntry>,
    /// List pane state (scroll, selection, search, layout cache).
    pub list_state: ListPaneState,
    /// Per-status visual style for icons and text.
    style: TodoPaneStyle,
    /// Visual style for the `ListPane` widget (selection bg, etc.).
    list_style: ListPaneStyle,
    /// Whether to show completed and cancelled items.
    show_done: bool,
    /// Shared visibility and focus state.
    pub overlay: OverlayState,
    /// User explicitly closed the pane for the current active plan; do not re-open automatically.
    user_dismissed: bool,
    /// User explicitly pinned the pane open via Ctrl+T; keep visible even after all items finish.
    user_pinned: bool,
    /// Whether the active plan came from a durable `/goal` (persists across turns) rather than an
    /// ephemeral single-turn `update_plan` checklist.
    plan_is_goal: bool,
    /// True once a non-goal ephemeral plan's turn has finished (or was replayed from an idle
    /// session), so stale `Pending`/`InProgress` items auto-hide without fabricating completion.
    ephemeral_turn_ended: bool,
    /// Last theme kind seen; used to detect theme switches and restyle.
    last_theme: ThemeKind,
}

impl Default for TodoPane {
    fn default() -> Self {
        Self::new()
    }
}

impl TodoPane {
    pub fn new() -> Self {
        let config = ListPaneConfig {
            follow_enabled: false,
            wrap_toggle_enabled: false,
            search_enabled: true,
            copy_enabled: true,
            show_selection_when_unfocused: false,
            visual_select_enabled: false,
            filter_enabled: true,
            goto_line_enabled: false,
        };
        let mut list_state = ListPaneState::new_with_config(WrapMode::NoWrap, false, config);
        list_state.set_clipboard_provider(Box::new(crate::clipboard::SystemClipboard));
        Self {
            goal_status: None,
            todos: Vec::new(),
            entries: Vec::new(),
            list_state,
            style: TodoPaneStyle::default(),
            list_style: ListPaneStyle::default(),
            show_done: true,
            overlay: OverlayState::hidden(),
            user_dismissed: false,
            user_pinned: false,
            plan_is_goal: false,
            ephemeral_turn_ended: false,
            last_theme: crate::theme::Theme::current_kind(),
        }
    }

    pub fn todos(&self) -> &[TodoItem] {
        &self.todos
    }

    /// Replace all todo items directly without changing overlay visibility.
    pub fn update_todos(&mut self, items: Vec<TodoItem>) {
        self.ephemeral_turn_ended = false;
        self.todos = items;
    }

    /// Apply a live ACP `Plan` update with automatic TodoList visibility.
    ///
    /// - Shows the pane unfocused whenever an active (`Pending`/`InProgress`) task exists, unless
    ///   the user explicitly dismissed the current plan.
    /// - Resets dismissal when a new active plan arrives after an empty or completed state.
    /// - Auto-hides once every task is completed or cancelled, unless the user pinned it with Ctrl+T.
    pub fn apply_plan_update(&mut self, items: Vec<TodoItem>) {
        self.apply_plan_update_with_source(items, false, false);
    }

    /// Apply a live or replayed ACP `Plan` update, distinguishing durable `/goal` checklists from
    /// ephemeral single-turn `update_plan` checklists.
    pub fn apply_plan_update_with_source(
        &mut self,
        items: Vec<TodoItem>,
        is_goal: bool,
        is_replay: bool,
    ) {
        let had_live_active = self.has_live_active_todos();
        let has_active = Self::has_active(&items);
        if (!had_live_active || (!self.plan_is_goal && is_goal)) && has_active {
            self.user_dismissed = false;
        }
        self.plan_is_goal = is_goal;
        // Replayed ephemeral `update_plan` lists belong to completed turns; keep the honest
        // items inspectable via Ctrl+T without auto-popping a stale banner on session reload.
        self.ephemeral_turn_ended = !is_goal && is_replay;
        self.todos = items;
        if has_active && !self.ephemeral_turn_ended {
            if !self.user_dismissed {
                self.overlay.visible = true;
            }
        } else if !self.user_pinned {
            self.overlay.hide();
            self.on_state_change();
        }
    }

    /// Auto-hide an unfinished ephemeral (`update_plan`) checklist when its turn ends.
    /// Durable `/goal` checklists persist across turns; `Ctrl+T` pins stay open; items are never
    /// fabricated as completed.
    pub fn on_turn_finished(&mut self) {
        if self.plan_is_goal {
            return;
        }
        self.ephemeral_turn_ended = true;
        if !self.user_pinned {
            self.overlay.hide();
            self.on_state_change();
        }
    }

    /// Clear a stale ephemeral checklist when the user begins a brand-new turn.
    pub fn clear_stale_ephemeral_on_new_turn(&mut self) {
        if !self.plan_is_goal && self.ephemeral_turn_ended {
            self.todos.clear();
            self.ephemeral_turn_ended = false;
            if !self.user_pinned {
                self.overlay.hide();
                self.on_state_change();
            }
        }
    }

    /// Re-arm an active replayed ephemeral checklist when adopting a still-running turn.
    pub fn resume_adopted_turn(&mut self) {
        if !self.plan_is_goal && self.ephemeral_turn_ended && Self::has_active(&self.todos) {
            self.ephemeral_turn_ended = false;
            if !self.user_dismissed {
                self.overlay.visible = true;
            }
        }
    }

    /// Whether the pane currently holds active (`Pending`/`InProgress`) items that belong to a
    /// live turn or durable `/goal` (used by minimal-mode auto-show).
    pub fn has_live_active_todos(&self) -> bool {
        Self::has_active(&self.todos) && (self.plan_is_goal || !self.ephemeral_turn_ended)
    }

    fn has_active(items: &[TodoItem]) -> bool {
        items
            .iter()
            .any(|t| matches!(t.status, TodoStatus::Pending | TodoStatus::InProgress))
    }

    /// User toggled the pane via Ctrl+T: tracks explicit pin / dismiss preference.
    pub fn toggle_user(&mut self) {
        self.overlay.toggle();
        self.on_state_change();
        if self.overlay.visible {
            self.user_pinned = true;
            self.user_dismissed = false;
        } else {
            self.user_pinned = false;
            self.user_dismissed = true;
        }
    }

    /// Record an explicit user dismissal (Esc / q / close button) when the overlay hides.
    pub fn record_user_dismissal_if_hidden(&mut self) {
        if !self.overlay.visible {
            self.user_pinned = false;
            self.user_dismissed = true;
        }
    }

    fn compute_counts(items: &[TodoItem]) -> TodoCounts {
        let mut c = TodoCounts::default();
        for item in items {
            match item.status {
                TodoStatus::InProgress => c.in_progress += 1,
                TodoStatus::Pending => c.pending += 1,
                TodoStatus::Completed => c.completed += 1,
                TodoStatus::Cancelled => c.cancelled += 1,
            }
        }
        c
    }

    /// Current status counts (across ALL items, ignoring `show_done`).
    pub fn counts(&self) -> TodoCounts {
        Self::compute_counts(&self.todos)
    }

    /// Visible when the overlay is shown.
    /// When empty, the pane shows a placeholder message instead of the list.
    pub fn is_visible(&self) -> bool {
        self.overlay.visible
    }

    /// Called after an overlay state change hides the pane.
    /// Closes the input bar if it's open mid-typing, but keeps any accepted search or filter across hide and show.
    pub fn on_state_change(&mut self) {
        if !self.overlay.visible {
            self.list_state.close_input_bar();
        }
    }

    /// Whether completed and cancelled items are shown.
    pub fn show_done(&self) -> bool {
        self.show_done
    }

    /// Toggle visibility of completed and cancelled items.
    pub fn toggle_show_done(&mut self) {
        self.show_done = !self.show_done;
    }

    /// Desired height in lines for layout computation. Returns 0 when hidden. On short/compact
    /// terminals (`<= AUTO_COMPACT_MAX_ROWS`, unless explicitly pinned or focused), collapses to a
    /// single-row summary (`Tasks done/total  ▶ active task  Ctrl+T`) so progress stays
    /// visible without starving scrollback. Otherwise reserves 1 header row plus visible items,
    /// capped at `min(MAX_TODO_HEIGHT, 20% of view_height)`.
    pub fn desired_height(&self, view_height: u16) -> u16 {
        if !self.overlay.visible {
            return 0;
        }
        let count = self.visible_count();
        if count == 0 {
            return 1;
        }
        if view_height > 0
            && view_height <= crate::views::agent::AUTO_COMPACT_MAX_ROWS
            && !self.user_pinned
            && !self.overlay.focused
        {
            return 1;
        }
        let fraction_cap = (view_height as f32 * MAX_TODO_FRACTION).floor() as u16;
        let max = MAX_TODO_HEIGHT.min(fraction_cap).max(2);
        (count as u16).saturating_add(1).min(max).max(1)
    }

    /// Number of items that pass the `show_done` filter.
    fn visible_count(&self) -> usize {
        if self.show_done {
            self.todos.len()
        } else {
            self.todos
                .iter()
                .filter(|t| !matches!(t.status, TodoStatus::Completed | TodoStatus::Cancelled))
                .count()
        }
    }

    /// Rebuild `entries` from `todos`, filtered by `show_done`. Items preserve their original order
    /// from the agent (no reordering by status). IDs are based on the original index in `todos` so that
    /// `ListPaneState` can maintain selection across rebuilds.
    fn rebuild_entries(&mut self) {
        self.entries.clear();
        for (idx, item) in self.todos.iter().enumerate() {
            if !self.show_done
                && matches!(item.status, TodoStatus::Completed | TodoStatus::Cancelled)
            {
                continue;
            }
            self.entries
                .push(TodoListEntry::new(idx as u64, item.clone(), &self.style));
        }
    }

    /// Handle a key event when the todo pane is focused.
    ///
    /// Returns `true` if the event was consumed.
    pub fn handle_key(&mut self, key: &KeyEvent) -> bool {
        // 'h' toggles show_done (only when not typing in the search or filter bar)
        if key.code == KeyCode::Char('h') && self.list_state.input_mode().is_none() {
            self.toggle_show_done();
            self.rebuild_entries();
            return true;
        }
        // Don't route to ListPaneState when empty.
        if self.entries.is_empty() {
            return false;
        }
        self.list_state.handle_key_event(key, &self.entries)
    }

    pub fn handle_paste(&mut self, text: &str) -> bool {
        self.list_state.handle_paste(text, &self.entries)
    }

    /// Handle a mouse scroll event over the todo pane area. Caps scroll speed for small viewports. The
    /// app-level scroll accumulator can produce deltas of 3-5 lines, which would jump past most items
    /// in a 4-row pane.
    pub fn handle_scroll(&mut self, lines: i32, col: u16, row: u16) {
        let max = match self.list_state.viewport_height() {
            0..=5 => 1,
            6..=10 => 2,
            _ => lines.unsigned_abs() as i32,
        };
        let capped = lines.signum() * lines.abs().min(max);
        self.list_state
            .handle_scroll_event(capped, col, row, &self.entries);
    }

    /// Handle a mouse click or drag event over the todo pane area.
    ///
    /// Returns `true` if the event was consumed.
    pub fn handle_mouse(&mut self, kind: MouseEventKind, col: u16, row: u16, area: Rect) -> bool {
        let list_area = if !self.entries.is_empty() && area.height >= 2 {
            Rect {
                x: area.x,
                y: area.y + 1,
                width: area.width,
                height: area.height - 1,
            }
        } else {
            area
        };
        self.list_state
            .handle_mouse_event(kind, col, row, list_area, &self.entries)
    }

    /// Compute the inner content area with horizontal padding matching the scrollback's `HorizontalLayout`.
    /// The left pad is accent + block_pad_left; the right pad is block_pad_right.
    fn content_area(area: Rect, layout_cfg: &LayoutConfig) -> Rect {
        use crate::scrollback::layout::HorizontalLayout;
        let pad_left = HorizontalLayout::ACCENT + layout_cfg.block_pad_left;
        let pad_right = layout_cfg.block_pad_right;
        Rect {
            x: area.x + pad_left,
            y: area.y,
            width: area.width.saturating_sub(pad_left + pad_right),
            height: area.height,
        }
    }

    /// Render the todo pane into the given area. Rebuilds entries from `todos` each call, which is
    /// cheap at the typical count of under 20 items. Runs layout, then renders a compact progress
    /// header and the `ListPane` widget in a padded inner area matching the scrollback's layout.
    pub fn render(
        &mut self,
        area: Rect,
        buf: &mut Buffer,
        focused: bool,
        layout_cfg: &LayoutConfig,
    ) {
        // Detect a theme switch and refresh styles before rebuilding entries
        let current_theme = crate::theme::Theme::current_kind();
        if current_theme != self.last_theme {
            self.last_theme = current_theme;
            self.style = TodoPaneStyle::default();
            self.list_style = ListPaneStyle::default();
        }

        self.rebuild_entries();
        let theme = crate::theme::Theme::current();
        let inner = Self::content_area(area, layout_cfg);
        if inner.is_empty() {
            return;
        }
        if self.entries.is_empty() {
            let msg = empty_placeholder_message(self.todos.is_empty(), self.counts());
            buf.set_span(
                inner.x,
                inner.y,
                &Span::styled(msg, theme.muted()),
                inner.width,
            );
            return;
        }
        let summary = inner.height == 1;
        self.render_header(inner, buf, focused, summary, &theme);
        if summary {
            return;
        }
        let list_area = Rect {
            y: inner.y + 1,
            height: inner.height - 1,
            ..inner
        };
        self.list_state
            .prepare_layout(&self.entries, list_area.width, list_area.height);
        ListPane::new(&self.entries)
            .focused(focused)
            .style(self.list_style)
            .render(list_area, buf, &mut self.list_state);
    }

    fn render_header(
        &self,
        area: Rect,
        buf: &mut Buffer,
        focused: bool,
        summary: bool,
        theme: &crate::theme::Theme,
    ) {
        let counts = self.counts();
        let title_style = Style::default()
            .fg(theme.text_primary)
            .add_modifier(Modifier::BOLD);
        let mut header = Line::from(vec![
            Span::styled("Tasks", title_style),
            Span::styled(
                format!(" {}/{}", counts.completed, counts.total()),
                theme.muted(),
            ),
        ]);
        let width = usize::from(area.width);
        let hint = (summary && !focused)
            .then_some("Ctrl+T")
            .filter(|hint| header.width() + 2 + hint.len() <= width);
        let content_width = width - hint.map_or(0, |hint| hint.len() + 2);

        if summary {
            let entry = self
                .entries
                .iter()
                .find(|entry| entry.item.status == TodoStatus::InProgress)
                .or_else(|| {
                    self.entries
                        .iter()
                        .find(|entry| entry.item.status == TodoStatus::Pending)
                });
            if let Some(entry) = entry
                && let Some(prefix) = entry.prefix()
            {
                let label = task_title(&entry.item.content);
                let remaining = content_width.saturating_sub(header.width() + 2 + prefix.width());
                if !label.is_empty() && remaining >= 2 {
                    header.push_span("  ");
                    header.spans.extend(prefix.spans);
                    header.push_span(Span::styled(
                        crate::util::truncate_to_width(label, remaining),
                        entry.status_style.text_style,
                    ));
                }
            }
        }

        buf.set_line(area.x, area.y, &header, content_width as u16);
        if let Some(hint) = hint {
            let hint_width = hint.len() as u16;
            buf.set_span(
                area.right() - hint_width,
                area.y,
                &Span::styled(hint, theme.dim()),
                hint_width,
            );
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn counts(completed: usize, cancelled: usize) -> TodoCounts {
        TodoCounts {
            completed,
            cancelled,
            ..TodoCounts::default()
        }
    }

    #[test]
    fn empty_todos_message() {
        assert_eq!(
            empty_placeholder_message(true, TodoCounts::default()),
            "No tasks."
        );
    }

    #[test]
    fn all_completed_is_all_done() {
        assert_eq!(empty_placeholder_message(false, counts(3, 0)), "All done.");
    }

    #[test]
    fn mixed_done_and_cancelled_summarizes_counts() {
        assert_eq!(
            empty_placeholder_message(false, counts(5, 1)),
            "5 done. 1 cancelled."
        );
    }

    #[test]
    fn only_cancelled() {
        assert_eq!(
            empty_placeholder_message(false, counts(0, 2)),
            "2 cancelled."
        );
    }

    fn item(content: &str, status: TodoStatus) -> TodoItem {
        TodoItem {
            content: content.into(),
            priority: aster_shell::tools::TodoPriority::default(),
            status,
            meta: None,
        }
    }

    #[test]
    fn apply_plan_update_auto_shows_active_and_auto_hides_when_done() {
        let mut pane = TodoPane::new();
        assert!(!pane.is_visible());

        pane.apply_plan_update(vec![
            item("step 1", TodoStatus::InProgress),
            item("step 2", TodoStatus::Pending),
        ]);
        assert!(pane.is_visible());
        assert!(!pane.overlay.focused, "auto-show must never steal focus");

        pane.apply_plan_update(vec![
            item("step 1", TodoStatus::Completed),
            item("step 2", TodoStatus::Completed),
        ]);
        assert!(
            !pane.is_visible(),
            "completed plan auto-hides unless user pinned it"
        );
    }

    #[test]
    fn user_dismissal_is_respected_until_new_active_plan() {
        let mut pane = TodoPane::new();
        pane.apply_plan_update(vec![item("step 1", TodoStatus::InProgress)]);
        assert!(pane.is_visible());

        // User hides via Ctrl+T (focus -> hide) or escape/close.
        pane.overlay.escape();
        pane.on_state_change();
        pane.record_user_dismissal_if_hidden();
        assert!(!pane.is_visible());

        // Subsequent updates to the same active plan respect dismissal.
        pane.apply_plan_update(vec![
            item("step 1", TodoStatus::Completed),
            item("step 2", TodoStatus::InProgress),
        ]);
        assert!(!pane.is_visible());

        // Once the plan finishes and a fresh active plan arrives, auto-show resets.
        pane.apply_plan_update(vec![
            item("step 1", TodoStatus::Completed),
            item("step 2", TodoStatus::Completed),
        ]);
        pane.apply_plan_update(vec![item("new goal step 1", TodoStatus::InProgress)]);
        assert!(pane.is_visible());
    }

    #[test]
    fn user_pin_keeps_completed_list_visible_and_renders_header() {
        let mut pane = TodoPane::new();
        pane.apply_plan_update(vec![
            item("done item", TodoStatus::Completed),
            item("active item", TodoStatus::InProgress),
        ]);
        // User focuses/pins with Ctrl+T.
        pane.toggle_user();
        assert!(pane.is_visible());

        pane.apply_plan_update(vec![
            item("done item", TodoStatus::Completed),
            item("active item", TodoStatus::Completed),
        ]);
        assert!(pane.is_visible(), "pinned pane stays open after completion");

        let area = Rect::new(0, 0, 60, 4);
        let mut buf = Buffer::empty(area);
        pane.render(area, &mut buf, false, &LayoutConfig::default());
        let header: String = (0..60).map(|x| buf[(x, 0)].symbol()).collect();
        assert_eq!(header.trim(), "Tasks 2/2");
    }

    #[test]
    fn short_terminal_collapses_todo_pane_to_single_row_pill() {
        let mut pane = TodoPane::new();
        pane.apply_plan_update(vec![
            item("step 1 done", TodoStatus::Completed),
            item("verify responsive pill", TodoStatus::InProgress),
            item("step 3 pending", TodoStatus::Pending),
        ]);
        assert_eq!(pane.desired_height(18), 1);
        assert!(pane.desired_height(30) >= 3);

        let area = Rect::new(0, 0, 72, 1);
        let mut buf = Buffer::empty(area);
        pane.render(area, &mut buf, false, &LayoutConfig::default());
        let row: String = (0..72).map(|x| buf[(x, 0)].symbol()).collect();
        assert!(row.contains("Tasks 1/3"), "{row}");
        assert!(row.contains("verify responsive pill"), "{row}");
        assert!(row.contains("Ctrl+T"), "{row}");
    }

    #[test]
    fn task_header_keeps_controls_contextual_and_fits_cjk_in_short_view() {
        let mut pane = TodoPane::new();
        pane.apply_plan_update(vec![
            item("保留等待任务", TodoStatus::Pending),
            item("核对中文任务的标题", TodoStatus::InProgress),
        ]);
        let layout = LayoutConfig::default();

        let area = Rect::new(0, 0, 45, 3);
        let mut buf = Buffer::empty(area);
        pane.render(area, &mut buf, true, &layout);
        let header: String = (0..area.width).map(|x| buf[(x, 0)].symbol()).collect();
        assert_eq!(header.trim(), "Tasks 0/2");

        let area = Rect::new(0, 0, 33, 1);
        let mut buf = Buffer::empty(area);
        pane.render(area, &mut buf, false, &layout);
        let header: String = (0..area.width).map(|x| buf[(x, 0)].symbol()).collect();
        assert!(header.starts_with("   Tasks 0/2  ▶ 核"), "{header}");
        assert!(header.contains('…'), "{header}");
        assert!(header.trim_end().ends_with("Ctrl+T"), "{header}");
    }

    #[test]
    fn ephemeral_plan_auto_hides_on_turn_finished_without_fabricating_completion() {
        let mut pane = TodoPane::new();
        pane.apply_plan_update_with_source(
            vec![
                item("读取项目入口", TodoStatus::InProgress),
                item("归纳架构取舍", TodoStatus::Pending),
            ],
            false,
            false,
        );
        assert!(pane.is_visible());
        assert!(pane.has_live_active_todos());

        pane.on_turn_finished();
        assert!(
            !pane.is_visible(),
            "stale ephemeral update_plan must auto-hide when the turn completes"
        );
        assert!(!pane.has_live_active_todos());
        assert_eq!(
            pane.counts().completed,
            0,
            "must never fabricate completion"
        );
        assert_eq!(pane.counts().in_progress, 1);
        assert_eq!(pane.counts().pending, 1);

        // User can still inspect the honest state with Ctrl+T until the next turn starts.
        pane.toggle_user();
        assert!(pane.is_visible());
        pane.toggle_user();
        assert!(!pane.is_visible());

        pane.clear_stale_ephemeral_on_new_turn();
        assert!(pane.todos().is_empty());
    }

    #[test]
    fn durable_goal_plan_stays_visible_across_turns_and_replay() {
        let mut pane = TodoPane::new();
        pane.apply_plan_update_with_source(
            vec![
                item("step 1", TodoStatus::Completed),
                item("step 2", TodoStatus::InProgress),
            ],
            true,
            true,
        );
        assert!(pane.is_visible(), "active durable goal must show on replay");
        assert!(pane.has_live_active_todos());

        pane.on_turn_finished();
        assert!(
            pane.is_visible(),
            "durable goal must stay visible across slice/turn boundaries"
        );
        pane.clear_stale_ephemeral_on_new_turn();
        assert_eq!(pane.todos().len(), 2);

        // Replayed ephemeral plan stays hidden until an adopted in-flight turn resumes it.
        let mut replayed = TodoPane::new();
        replayed.apply_plan_update_with_source(
            vec![item("stale step", TodoStatus::InProgress)],
            false,
            true,
        );
        assert!(!replayed.is_visible());
        assert!(!replayed.has_live_active_todos());
        replayed.resume_adopted_turn();
        assert!(replayed.is_visible());
        assert!(replayed.has_live_active_todos());
    }
}
