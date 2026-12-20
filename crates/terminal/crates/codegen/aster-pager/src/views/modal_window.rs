//! Provides a single `ModalWindow` that handles the visual frame: border, title, close button, optional tab bar, footer shortcuts.
//! It also routes common input: Esc to close, tab switching, shortcut clicks.
//! Each popup modal in the pager becomes an instance of `ModalWindow` with different features enabled via [`ModalWindowConfig`].
//!
//! The visual style follows the import-claude modal's design.
//! It draws an accent-colored square border, a bold title on the top border, generous inner padding, and a `Clear` background.
//! Footer shortcuts render inline and centered, with hover highlights.

use crossterm::event::{KeyCode, KeyEvent, MouseEventKind};
use ratatui::buffer::Buffer;
use ratatui::layout::Rect;
use ratatui::style::{Color, Modifier, Style};
use ratatui::text::Span;
use ratatui::widgets::{Block, Borders, Clear, Widget};

use unicode_width::UnicodeWidthStr;

use crate::render::line_utils::byte_offset_at_width;
use crate::theme::Theme;

pub use crate::modal_window_state::{ModalWindowState, ShortcutHitArea};

use std::sync::atomic::{AtomicBool, Ordering};

/// When set, [`render_modal_window`] renders **borderless** ("embedded"): no centered popup box, no border, no close button.
/// The modal's content fills the given `area` directly.
/// Minimal mode sets this once at startup so it never shows a floating modal frame; the full TUI leaves it off and keeps the bordered popup.
static EMBEDDED: AtomicBool = AtomicBool::new(false);

/// Enable/disable borderless ("embedded") modal rendering.
/// Set `true` for minimal mode (called once at terminal init).
pub fn set_embedded(on: bool) {
    EMBEDDED.store(on, Ordering::Relaxed);
}

/// Whether modals should render borderless (minimal mode). See [`set_embedded`].
pub fn embedded() -> bool {
    EMBEDDED.load(Ordering::Relaxed)
}

/// Resolved list-row styling for the embedded ("resume-list") look shared by the dropdown / picker
/// widgets.
#[derive(Clone, Copy)]
pub struct EmbeddedRowStyle {
    /// Row background (`Color::Reset` in the embedded look).
    pub bg: Color,
    /// True when this row is the selected row.
    pub selected: bool,
    selected_fg: Color,
}

impl EmbeddedRowStyle {
    /// Foreground for text/glyphs on this row: the selection accent on the selected row, otherwise the caller's `normal` color.
    pub fn fg(&self, normal: Color) -> Color {
        if self.selected {
            self.selected_fg
        } else {
            normal
        }
    }
}

/// Embedded (minimal) list-row styling, or `None` in the full TUI, where the caller keeps its own selected / hovered / normal styling.
/// See [`embedded`] and [`EmbeddedRowStyle`].
pub fn embedded_row_style(theme: &Theme, is_selected: bool) -> Option<EmbeddedRowStyle> {
    embedded().then_some(EmbeddedRowStyle {
        bg: Color::Reset,
        selected: is_selected,
        selected_fg: theme.fuzzy_accent,
    })
}

/// Per-render configuration for a modal window (rebuilt each frame).
pub struct ModalWindowConfig<'a> {
    /// Title displayed bold on the top border.
    pub title: &'a str,
    /// Tab labels. `None` means no tab bar.
    pub tabs: Option<&'a [&'a str]>,
    /// Footer shortcuts to render inline at the bottom.
    pub shortcuts: &'a [Shortcut<'a>],
    /// Sizing parameters.
    pub sizing: ModalSizing,
    /// Fold state of the currently focused entry.
    /// When provided, Left/Right/h/l return specific fold outcomes instead of [`ModalWindowOutcome::Unhandled`].
    pub fold_info: Option<FoldInfo>,
}

/// Sizing parameters for the modal popup.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct ModalSizing {
    /// Fraction of screen width to use (0.0..=1.0). Default: 0.9.
    pub width_pct: f32,
    /// Maximum width in columns. Default: 140.
    pub max_width: u16,
    /// Minimum width in columns. Default: 60.
    pub min_width: u16,
    /// Vertical margin (top and bottom) in rows. Default: 7.
    pub v_margin: u16,
    /// Horizontal inner padding in columns (applied on both sides). Default: 2.
    pub h_pad: u16,
    /// Vertical inner padding above the content area (below the tab bar, if present).
    /// It is not applied at the bottom: the footer occupies that space. Default: 2.
    pub v_pad: u16,
    /// Lines reserved at the bottom for footer shortcuts. Default: 2.
    pub footer_lines: u16,
}

impl Default for ModalSizing {
    fn default() -> Self {
        Self {
            width_pct: 0.9,
            max_width: 140,
            min_width: 60,
            v_margin: 7,
            h_pad: 2,
            v_pad: 2,
            footer_lines: 2,
        }
    }
}

impl ModalSizing {
    /// Medium popup: ~60% width, standard padding. Good for picker lists.
    /// Used by: cloud_modal and other pickers.
    pub fn medium() -> Self {
        Self {
            width_pct: 0.60,
            max_width: 120,
            min_width: 44,
            v_margin: 4,
            h_pad: 2,
            v_pad: 1,
            footer_lines: 2,
        }
    }

    /// Large popup: ~90% width, generous padding. Good for forms/detail views.
    /// Used by: import_claude_modal. Same as Default.
    pub fn large() -> Self {
        Self::default()
    }

    /// Reserve a gap above wrapped controls and keep space for the search
    /// bar, divider and five rows before spending height on outer margins.
    pub(crate) fn fit_picker(mut self, area: Rect, shortcuts: &[Shortcut<'_>]) -> Self {
        self.footer_lines = footer_lines_with_tip_gap(
            area,
            &Self {
                v_margin: 0,
                ..self
            },
            shortcuts,
        );
        self.v_margin = self.v_margin.min(
            area.height
                .saturating_sub(2 + self.v_pad + self.footer_lines + 7)
                / 2,
        );
        self
    }

    /// Keep the search row, divider and selection ahead of optional gaps
    /// and shortcut descriptions. The action IDs and order stay unchanged.
    pub(crate) fn reserve_body(
        mut self,
        area: Rect,
        controls: &mut [Shortcut<'_>],
        rows: u16,
    ) -> Self {
        let borders = if embedded() { 0 } else { 2 };
        let room = area.height.saturating_sub(borders + rows);
        let mut needed = shortcuts_rows_needed(controls, self.content_width(area));
        if self.v_pad + self.footer_lines.max(needed) <= room {
            return self;
        }
        self.v_margin = 0;
        if needed > room {
            self.h_pad = 1;
            for button in &mut *controls {
                button.label = split_shortcut_label(button.label).0;
            }
            needed = shortcuts_rows_needed(controls, self.content_width(area));
        }
        self.footer_lines = self.footer_lines.min(room).min(needed + 1).max(needed);
        self.v_pad = self.v_pad.min(room.saturating_sub(self.footer_lines));
        self
    }

    pub(crate) fn fit_title<'a>(&self, area: Rect, full: &'a str, short: &'a str) -> &'a str {
        if embedded() || full.width() <= title_budget(compute_modal_dims(area, self).0) {
            full
        } else {
            short
        }
    }

    pub(crate) fn content_width(&self, area: Rect) -> u16 {
        let inner = if embedded() {
            area.width
        } else {
            compute_modal_dims(area, self).0.saturating_sub(2)
        };
        inner.saturating_sub(2 * self.h_pad)
    }

    /// Keep the search bar and footer stationary across provider and filter changes.
    pub(crate) fn fit_model_picker(mut self, area: Rect, tabs: &[&str], models: usize) -> Self {
        let mut rows = 2 + models.max(1);
        if !tabs.is_empty() {
            let width = compute_modal_dims(area, &self).0.saturating_sub(2);
            rows += tab_rows(width, tabs).len() + 1;
            // The tab divider replaces top padding.
            self.v_pad = 0;
        }
        self.v_margin = self.v_margin.min(1);
        self.fit_body_rows(area, rows)
    }

    /// Shrink short popups without overriding compact mode. For tabbed popups
    /// this requires the tab bar and divider to occupy exactly `v_pad` rows.
    pub(crate) fn limit_body(self, area: Rect, rows: usize) -> Self {
        if self.v_pad == 0 {
            self
        } else {
            self.fit_body_rows(area, rows)
        }
    }

    /// Keep the requested body and chrome, including on compact terminals.
    pub(crate) fn fit_body_rows(mut self, area: Rect, rows: usize) -> Self {
        let chrome = 2 + self.v_pad + self.footer_lines;
        let body = u16::try_from(rows).unwrap_or(u16::MAX);
        self.v_margin = self
            .v_margin
            .max(area.height.saturating_sub(chrome.saturating_add(body)) / 2);
        self
    }

    /// Returns adjusted sizing for compact mode with *very little margins*.
    ///
    /// Goal: maximize usable content area inside every popup (command palette, /resume sessions, plugins/hooks/mcps, import-claude, docs, etc.).
    pub fn with_compact(mut self, compact: bool) -> Self {
        if compact {
            // Almost no outer centering margin: the popup can nearly touch the top and bottom of the terminal
            self.v_margin = 0;
            // Keep 1 column so the left accent line and selection border have room
            self.h_pad = 1;
            // No extra vertical breathing room above the first content row (search bar, tab content, or first picker row)
            self.v_pad = 0;
        }
        self
    }
}

/// Without it they return the default [`ModalWindowOutcome::Unhandled`].
#[derive(Debug, Clone, Copy)]
pub struct FoldInfo {
    /// Whether the focused entry is a collapsible group header.
    pub collapsible: bool,
    /// Whether the focused entry is currently expanded (children visible).
    pub expanded: bool,
    /// Whether the focused entry has expandable detail fields (e.g. leaf items with description lines or config fields).
    pub has_details: bool,
    /// Whether detail fields are currently shown.
    pub details_expanded: bool,
    /// Index of the parent group header. `None` for top-level entries.
    pub parent_index: Option<usize>,
}

/// IDs for modal footers that delegate clicks to their keyboard handler.
/// Usage reserves 1 and 2 for its clipboard operations.
pub(crate) mod footer_key {
    use crossterm::event::{KeyCode, KeyEvent, KeyModifiers};
    pub(crate) const ENTER: usize = 3;
    pub(crate) const ESC: usize = 4;
    pub(crate) const TAB: usize = 5;
    pub(crate) const LEFT: usize = 6;
    pub(crate) const RIGHT: usize = 7;
    pub(crate) const BACKSPACE: usize = 8;
    pub(crate) const SPACE: usize = 9;
    pub(crate) const SEARCH: usize = 10;
    pub(crate) const EDIT: usize = 11;
    pub(crate) const EDITOR: usize = 12;
    pub(crate) const NEW: usize = 13;
    pub(crate) const DELETE: usize = 14;
    pub(crate) const YES: usize = 15;
    pub(crate) const TOGGLE: usize = 16;
    pub(crate) const DEFAULT: usize = 17;
    pub(crate) const FILTER: usize = 18;
    pub(crate) const CLOSE_HELP: usize = 19;
    pub(crate) const DEEPER: usize = 20;
    pub(crate) const FULLSCREEN: usize = 21;
    pub(crate) const REMOVE: usize = 22;
    pub(crate) const CONFIRM_REMOVE: usize = 23;
    pub(crate) const UP: usize = 24;
    pub(crate) const DOWN: usize = 25;
    pub(crate) const G: usize = 26;
    pub(crate) const SHIFT_G: usize = 27;

    pub(crate) fn event(id: usize) -> Option<KeyEvent> {
        let code = match id {
            ENTER => KeyCode::Enter,
            ESC => KeyCode::Esc,
            TAB => KeyCode::Tab,
            UP => KeyCode::Up,
            DOWN => KeyCode::Down,
            G => KeyCode::Char('g'),
            SHIFT_G => KeyCode::Char('G'),
            LEFT => KeyCode::Left,
            RIGHT => KeyCode::Right,
            BACKSPACE => KeyCode::Backspace,
            SPACE => KeyCode::Char(' '),
            SEARCH => KeyCode::Char('/'),
            EDIT => KeyCode::Char('e'),
            EDITOR => KeyCode::Char('i'),
            NEW => KeyCode::Char('n'),
            DELETE => KeyCode::Char('d'),
            YES => KeyCode::Char('y'),
            TOGGLE => KeyCode::Char('t'),
            FILTER => KeyCode::Char('f'),
            CLOSE_HELP => return Some(KeyEvent::new(KeyCode::Char('.'), KeyModifiers::CONTROL)),
            DEEPER => KeyCode::Char('d'),
            FULLSCREEN => return Some(KeyEvent::new(KeyCode::Char('f'), KeyModifiers::CONTROL)),
            REMOVE | CONFIRM_REMOVE => KeyCode::Char('x'),
            DEFAULT => KeyCode::Char('s'),
            _ => return None,
        };
        Some(KeyEvent::new(code, KeyModifiers::NONE))
    }
}

/// A single footer shortcut definition.
pub struct Shortcut<'a> {
    /// Display label (e.g. "Enter import 3" or "Esc cancel").
    pub label: &'a str,
    /// Whether clicking this shortcut dispatches `ShortcutActivated`.
    /// Only actionable shortcuts highlight on hover.
    pub clickable: bool,
    /// Caller-defined identifier, returned in `ModalWindowOutcome::ShortcutActivated`.
    pub id: usize,
}

impl Shortcut<'static> {
    pub(crate) const UP: Self = Self {
        label: "↑",
        clickable: true,
        id: footer_key::UP,
    };
    pub(crate) const DOWN: Self = Self {
        label: "↓",
        clickable: true,
        id: footer_key::DOWN,
    };
}

/// Append an `i search` footer hint when a vim-nav picker is in NAV mode (vim-mode on and search not yet active).
/// The hint is how users discover they can start typing.
/// No-op otherwise. Shared by the picker modals' footer builders.
pub fn push_vim_nav_search_hint<'a>(shortcuts: &mut Vec<Shortcut<'a>>, search_active: bool) {
    push_vim_search_button(shortcuts, search_active);
}

/// Vim search on surfaces that route footer actions back to their key handler.
pub(crate) fn push_vim_search_button(shortcuts: &mut Vec<Shortcut<'_>>, searching: bool) {
    if !searching && crate::appearance::cache::load_vim_mode() {
        shortcuts.push(Shortcut {
            label: "i search",
            clickable: true,
            id: footer_key::EDITOR,
        });
    }
}

/// The content area returned by [`render_modal_window`] so the caller knows where to draw their domain-specific content.
pub struct ModalContentArea {
    /// Rect for the main content (between top padding and footer), inset by `h_pad` on each side.
    pub content: Rect,
    /// Rect for the footer shortcut row.
    pub footer: Rect,
    /// Full inner width (border to border, no h_pad).
    /// Use this for rendering full-width dividers.
    pub inner_x: u16,
    pub inner_width: u16,
}

/// Outcome of a modal window processing an input event.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ModalWindowOutcome {
    /// Chrome consumed the event (hover update, etc.).
    Handled,
    /// Close requested (Esc, click `[✗]`, or click outside).
    CloseRequested,
    /// Tab changed to the given index.
    TabChanged(usize),
    /// A clickable footer shortcut was activated (by caller-defined ID).
    ShortcutActivated(usize),
    /// Collapse the focused group header (Left on expanded collapsible header).
    CollapseGroup,
    /// Expand the focused group header (Right on collapsed collapsible header).
    ExpandGroup,
    /// Collapse detail fields on the focused leaf (Left on expanded details).
    CollapseDetails,
    /// Expand detail fields on the focused leaf (Right on collapsed details).
    ExpandDetails,
    /// Jump focus to the parent group header at the given index (Left on collapsed header or leaf without expanded details).
    JumpToParent(usize),
    /// Event not consumed by the chrome; the caller should handle content interaction (row clicks, scroll, key navigation, etc.).
    Unhandled,
}

/// Render the modal window chrome and return the content area for the caller to render into.
pub fn render_modal_window(
    buf: &mut Buffer,
    area: Rect,
    state: &mut ModalWindowState,
    config: &ModalWindowConfig<'_>,
    theme: &Theme,
) -> Option<ModalContentArea> {
    render_modal_with_body_minimum(buf, area, state, config, theme, 3)
}

pub(crate) fn render_modal_with_body_minimum(
    buf: &mut Buffer,
    area: Rect,
    state: &mut ModalWindowState,
    config: &ModalWindowConfig<'_>,
    theme: &Theme,
    min_body: u16,
) -> Option<ModalContentArea> {
    let sizing = &config.sizing;
    let is_embedded = embedded();

    // Popup rect: embedded (minimal) fills the given area; otherwise a centered popup box
    let (modal_width, modal_height) = if is_embedded {
        (area.width, area.height)
    } else {
        compute_modal_dims(area, sizing)
    };

    if modal_width < 20 || modal_height < 6 {
        // Clear stale hit-test rects so mouse handlers don't act on positions from a previous (larger) render
        state.popup_area = None;
        state.close_button_rect = None;
        state.close_hovered = false;
        state.shortcut_hits.clear();
        state.tab_rects.clear();
        if !area.is_empty() {
            Clear.render(area, buf);
            let message = if area.width >= 17 {
                "Resize terminal"
            } else {
                "Resize"
            };
            buf.set_stringn(
                area.x + area.width.saturating_sub(message.len() as u16) / 2,
                area.y + area.height / 2,
                message,
                usize::from(area.width),
                Style::default().fg(theme.text_primary),
            );
        }
        return None;
    }

    let modal_area = if is_embedded {
        area
    } else {
        Rect {
            x: area.x + (area.width.saturating_sub(modal_width)) / 2,
            y: area.y + (area.height.saturating_sub(modal_height)) / 2,
            width: modal_width,
            height: modal_height,
        }
    };
    state.popup_area = Some(modal_area);

    // Clear cells under the modal so content behind doesn't bleed through.
    Clear.render(modal_area, buf);

    // The decorative ─ dashes around the title use the border color (gray_dim) so they blend with the border, while the title text itself stays bold
    let border_style = Style::default().fg(theme.gray_dim).bg(theme.bg_base);
    let title_style = Style::default()
        .fg(theme.text_primary)
        .bg(theme.bg_base)
        .add_modifier(Modifier::BOLD);

    let inner = if is_embedded {
        state.close_button_rect = None;
        state.close_hovered = false;
        // Borderless (minimal): no popup box, border, or close button; the modal must not look like a floating window
        // An optional bold title takes the first row; content fills the full width below it
        if config.title.is_empty() {
            modal_area
        } else {
            // Background-free title (minimal renders every element transparent).
            let embedded_title_style = Style::default()
                .fg(theme.text_primary)
                .add_modifier(Modifier::BOLD);
            let title = ratatui::text::Line::from(Span::styled(config.title, embedded_title_style));
            buf.set_line(
                modal_area.x + sizing.h_pad,
                modal_area.y,
                &title,
                modal_area.width.saturating_sub(sizing.h_pad),
            );
            Rect {
                x: modal_area.x,
                y: modal_area.y + 1,
                width: modal_area.width,
                height: modal_area.height.saturating_sub(1),
            }
        }
    } else {
        // Border block, optionally with a bold title on the top border
        // An empty title suppresses the decoration so the top border is a continuous line
        let mut block = Block::default()
            .borders(Borders::ALL)
            .style(Style::default().bg(theme.bg_base).fg(theme.text_primary))
            .border_style(border_style);
        if !config.title.is_empty() {
            let title = ratatui::text::Line::from(vec![
                Span::styled("\u{2500} ", border_style),
                Span::styled(
                    fit_tip_line(&[config.title], title_budget(modal_width)),
                    title_style,
                ),
                Span::styled(" \u{2500}", border_style),
            ]);
            block = block.title(title);
        }
        let inner = block.inner(modal_area);
        block.render(modal_area, buf);
        // Top-right [✗] close button rendered ON the border.
        render_close_button(buf, modal_area, state, theme);
        inner
    };

    // Footer height: at least footer_lines, but expands if shortcuts need more rows at the current width
    let footer_width = inner.width.saturating_sub(sizing.h_pad * 2);
    let needed_footer = shortcuts_rows_needed(config.shortcuts, footer_width);
    let footer_lines = sizing.footer_lines.max(needed_footer);

    // Optional tab bar below the top border, with a full-width divider separating tabs from content
    // The tab bar wraps onto multiple rows when tabs don't fit on a single line
    let tab_bar_height;
    let tab_divider_height;
    if let Some(tabs) = config.tabs {
        // Prefer three body rows. Short lists can trade two of them for a
        // tab and divider, but forms must keep every required input visible.
        let available = inner.height.saturating_sub(footer_lines);
        let max_rows = if available >= min_body.saturating_add(2) {
            available
                .saturating_sub(min_body.max(3).saturating_add(1))
                .max(1)
        } else {
            0
        };
        tab_bar_height = render_tab_bar(buf, inner, state, tabs, theme, max_rows);
        tab_divider_height = u16::from(tab_bar_height > 0);
        // Full-width divider below tab bar.
        let div_y = inner.y + tab_bar_height;
        if tab_divider_height > 0 && div_y < inner.y + inner.height {
            let div_bg = if is_embedded {
                ratatui::style::Color::Reset
            } else {
                theme.bg_base
            };
            let div_style = Style::default().fg(theme.gray_dim).bg(div_bg);
            let line: String = std::iter::repeat_n('\u{2500}', inner.width as usize).collect();
            buf.set_string(inner.x, div_y, &line, div_style);
        }
    } else {
        state.tab_rects.clear();
        state.tab_count = 0;
        tab_bar_height = 0;
        tab_divider_height = 0;
    }

    // Compute content area (inside padding, above footer).
    // When tabs are present, the divider replaces vertical padding between tabs and content (so content starts right after the divider)
    let effective_v_pad = if config.tabs.is_some() {
        0
    } else {
        sizing.v_pad
    };

    let content_top = inner.y + effective_v_pad + tab_bar_height + tab_divider_height;
    let content_height = inner
        .height
        .saturating_sub(effective_v_pad + tab_bar_height + tab_divider_height + footer_lines);
    let content_area = Rect {
        x: inner.x + sizing.h_pad,
        y: content_top,
        width: inner.width.saturating_sub(sizing.h_pad * 2),
        height: content_height,
    };

    // Footer: spans all footer rows at the bottom
    // Shortcuts render bottom-aligned within this area (a single row stays on the last line, additional rows wrap upward)
    let footer_height = footer_lines.min(inner.height);
    let footer_y = inner.y + inner.height.saturating_sub(footer_height);
    let footer_area = Rect {
        x: inner.x + sizing.h_pad,
        y: footer_y,
        width: footer_width,
        height: footer_height,
    };

    state.shortcut_hits = render_modal_shortcuts(
        buf,
        footer_area,
        config.shortcuts,
        state.hovered_shortcut,
        theme,
    );

    Some(ModalContentArea {
        content: content_area,
        footer: footer_area,
        inner_x: inner.x,
        inner_width: inner.width,
    })
}

pub(crate) fn title_button_style(theme: &Theme, hovered: bool) -> Style {
    if hovered {
        Style::default()
            .fg(theme.text_primary)
            .add_modifier(Modifier::BOLD)
    } else {
        Style::default().fg(theme.text_secondary)
    }
}

/// Render the `[✗]` close button on the top-right border of the modal.
pub(crate) fn render_close_button(
    buf: &mut Buffer,
    modal_area: Rect,
    state: &mut ModalWindowState,
    theme: &Theme,
) {
    // Padding spaces around a bracketed close mark (`✗`, or `x` on legacy ConHost where the Dingbats glyph renders as tofu)
    // Each cell is one column, so the 5-cell width is platform-independent
    let close_cells: [&str; 5] = [" ", "[", crate::glyphs::ballot_x(), "]", " "];
    let close_width = close_cells.len() as u16;
    let close_rect = Rect {
        x: modal_area.x + modal_area.width.saturating_sub(close_width + 2),
        y: modal_area.y,
        width: close_width,
        height: 1,
    };
    for (offset, sym) in close_cells.iter().enumerate() {
        let col = close_rect.x + offset as u16;
        if let Some(cell) = buf.cell_mut((col, close_rect.y)) {
            cell.set_symbol(sym);
            if !sym.trim().is_empty() {
                cell.set_style(title_button_style(theme, state.close_hovered));
            }
        }
    }
    state.close_button_rect = Some(close_rect);
}

const TAB_MARGIN: u16 = 2;
const TAB_SEPARATOR: &str = "  ";

pub(super) fn tab_rows(width: u16, tabs: &[&str]) -> Vec<std::ops::Range<usize>> {
    let available = usize::from(width.saturating_sub(TAB_MARGIN));
    let mut rows = Vec::new();
    let mut start = 0;
    let mut used = 0;
    for (i, label) in tabs.iter().enumerate() {
        let label_width = label.width();
        if i > start && used + TAB_SEPARATOR.width() + label_width > available {
            rows.push(start..i);
            start = i;
            used = 0;
        }
        if i > start {
            used += TAB_SEPARATOR.width();
        }
        used += label_width;
    }
    if start < tabs.len() {
        rows.push(start..tabs.len());
    }
    rows
}

/// Render a tab bar below the top border. Returns the number of rows used.
///
/// Tabs wrap onto additional rows when they don't fit on a single line.
fn render_tab_bar(
    buf: &mut Buffer,
    inner: Rect,
    state: &mut ModalWindowState,
    tabs: &[&str],
    theme: &Theme,
    max_rows: u16,
) -> u16 {
    state.tab_count = tabs.len();
    state.tab_rects = vec![None; tabs.len()];

    if max_rows == 0 || tabs.is_empty() {
        return 0;
    }
    // A single visible row may need both arrows plus a gap before the labels.
    let extra = u16::from(max_rows == 1);
    let rows = tab_rows(inner.width.saturating_sub(extra), tabs);
    let count = rows.len().min(usize::from(max_rows));
    let active = rows
        .iter()
        .position(|row| row.contains(&state.active_tab))
        .unwrap_or(0);
    let start = active.saturating_sub(count / 2).min(rows.len() - count);
    let end = start + count;
    let right_edge = inner.right();
    let separator = TAB_SEPARATOR;

    // The two margin cells link to the adjacent hidden rows, even when
    // only a single row fits and both directions are available.
    for (row_idx, row_indices) in rows.iter().enumerate().take(end).skip(start) {
        let y = inner.y + (row_idx - start) as u16;
        let style = Style::default().fg(theme.accent_user);
        if row_idx == start
            && start > 0
            && let Some(previous) = row_indices.start.checked_sub(1)
            && let Some(hit) = state.tab_rects.get_mut(previous)
        {
            buf.set_string(inner.x, y, "↑", style);
            *hit = Some(Rect::new(inner.x, y, 1, 1));
        }
        if row_idx + 1 == end
            && end < rows.len()
            && let Some(hit) = state.tab_rects.get_mut(row_indices.end)
        {
            let x = inner.x + u16::from(start > 0 && count == 1);
            buf.set_string(x, y, "↓", style);
            *hit = Some(Rect::new(x, y, 1, 1));
        }
        let mut cur_x = inner.x + TAB_MARGIN + extra;
        for (local_idx, tab_idx) in row_indices.clone().enumerate() {
            let Some(&label) = tabs.get(tab_idx) else {
                continue;
            };
            let remaining = right_edge.saturating_sub(cur_x) as usize;
            if remaining == 0 {
                if let Some(slot) = state.tab_rects.get_mut(tab_idx) {
                    *slot = None;
                }
                continue;
            }

            let is_active = tab_idx == state.active_tab;
            // Minimal renders every element background-free, so the focused active tab uses accent text instead of a highlight band
            let is_embedded = embedded();
            let display = label
                .get(..byte_offset_at_width(label, remaining))
                .unwrap_or("");
            let label_w = display.width();
            // Inactive tab labels use `theme.gray` (secondary-text tier), not `theme.gray_dim`
            // At ANSI16 `gray_dim` collapses to the softer slot (silver on White), leaving text at ~1.2:1 contrast
            // That is fine for the modal frame's one-cell border line but unreadable as text glyphs on grokday
            let style = if is_active {
                if state.tabs_focused && !is_embedded {
                    Style::default()
                        .fg(theme.text_primary)
                        .bg(theme.bg_visual)
                        .add_modifier(Modifier::BOLD)
                } else {
                    Style::default()
                        .fg(theme.accent_user)
                        .add_modifier(Modifier::BOLD)
                }
            } else {
                Style::default().fg(theme.gray)
            };
            buf.set_string(cur_x, y, display, style);
            if let Some(slot) = state.tab_rects.get_mut(tab_idx) {
                *slot = Some(Rect {
                    x: cur_x,
                    y,
                    width: label_w as u16,
                    height: 1,
                });
            }
            cur_x += label_w as u16;
            if local_idx + 1 < row_indices.len() {
                let sep_remaining = right_edge.saturating_sub(cur_x) as usize;
                if sep_remaining > 0 {
                    let sep_display = separator
                        .get(..byte_offset_at_width(separator, sep_remaining))
                        .unwrap_or("");
                    buf.set_string(cur_x, y, sep_display, Style::default().fg(theme.gray));
                    cur_x += sep_display.width() as u16;
                }
            }
        }
    }

    count as u16
}

/// Predict footer shortcut row count at the given area and sizing.
/// Returns 0 when the modal is too small to render.
pub(crate) fn predict_shortcut_rows(
    area: Rect,
    sizing: &ModalSizing,
    shortcuts: &[Shortcut<'_>],
) -> u16 {
    let (modal_width, modal_height) = compute_modal_dims(area, sizing);
    if modal_width < 20 || modal_height < 6 {
        return 0;
    }
    // Border on each side eats 1 column, so inner_width = modal_width - 2
    let inner_width = modal_width.saturating_sub(2);
    let footer_width = inner_width.saturating_sub(sizing.h_pad * 2);
    shortcuts_rows_needed(shortcuts, footer_width)
}

/// Compute the modal's `(width, height)`. Shared by `render_modal_window` and `predict_shortcut_rows`.
fn compute_modal_dims(area: Rect, sizing: &ModalSizing) -> (u16, u16) {
    let max_width = area.width.saturating_sub(4).min(sizing.max_width);
    let preferred_width = (area.width as f32 * sizing.width_pct) as u16;
    // Clamp to the buffer last: the min_width floor can exceed a narrow terminal, sending Clear/Block out of bounds.
    let modal_width = preferred_width
        .min(max_width)
        .max(sizing.min_width)
        .min(area.width);
    // Spend height on borders, padding, controls and three body rows before outer margins.
    let reserved = 5u16
        .saturating_add(sizing.v_pad)
        .saturating_add(sizing.footer_lines);
    let margin = sizing
        .v_margin
        .min(area.height.saturating_sub(reserved) / 2);
    let modal_height = area.height - margin * 2;
    (modal_width, modal_height)
}

fn shortcut_separator(shortcuts: &[Shortcut<'_>], width: u16) -> &'static str {
    // Only key-only footers can tighten their separators without changing
    // the labelled controls and scroll viewport of other dialogs.
    if width < 25
        && shortcuts
            .iter()
            .all(|s| split_shortcut_label(s.label).1.is_empty())
    {
        " | "
    } else {
        "  |  "
    }
}

/// Compute how many rows a set of shortcuts needs at a given width.
///
/// Uses the same greedy line-breaking logic as [`render_modal_shortcuts`] so the layout prediction matches the actual render.
pub(crate) fn shortcuts_rows_needed(shortcuts: &[Shortcut<'_>], width: u16) -> u16 {
    if width == 0 || shortcuts.is_empty() {
        return 0;
    }
    let avail = width as usize;
    let sep_w = shortcut_separator(shortcuts, width).width();
    let mut rows = 1u16;
    let mut cur_row_w: usize = 0;
    for shortcut in shortcuts {
        let label_w = shortcut.label.width();
        let needed = if cur_row_w == 0 {
            label_w
        } else {
            cur_row_w + sep_w + label_w
        };
        if needed > avail && cur_row_w > 0 {
            rows += 1;
            cur_row_w = label_w;
        } else {
            cur_row_w = needed;
        }
    }
    rows
}

/// Split a shortcut label into its `(key, label)` parts at the first ASCII space character. We
/// split on ASCII `' '` rather than `char::is_whitespace`.
pub(super) fn split_shortcut_label(label: &str) -> (&str, &str) {
    match label.find(' ') {
        Some(i) => label.split_at(i),
        None => (label, ""),
    }
}

/// Returns hit-test areas for all rendered shortcuts (both clickable and hint-only). When shortcuts
/// don't fit on a single row, they wrap onto additional rows within the `area` height.
pub fn render_modal_shortcuts(
    buf: &mut Buffer,
    area: Rect,
    shortcuts: &[Shortcut<'_>],
    hovered: Option<usize>,
    theme: &Theme,
) -> Vec<ShortcutHitArea> {
    render_shortcuts(buf, area, shortcuts, hovered, theme, None)
}

/// Use the same measured scroll limits for mouse hits and painted arrow styles.
pub(crate) fn render_scroll_footer(
    buf: &mut Buffer,
    footer: Rect,
    window: &mut ModalWindowState,
    shortcuts: &[Shortcut<'_>],
    theme: &Theme,
    offset: usize,
    max: usize,
) {
    window.shortcut_hits = render_shortcuts(
        buf,
        footer,
        shortcuts,
        window.hovered_shortcut,
        theme,
        Some((offset, max)),
    );
}

fn render_shortcuts(
    buf: &mut Buffer,
    area: Rect,
    shortcuts: &[Shortcut<'_>],
    hovered: Option<usize>,
    theme: &Theme,
    scroll: Option<(usize, usize)>,
) -> Vec<ShortcutHitArea> {
    if area.width == 0 || area.height == 0 || shortcuts.is_empty() {
        return Vec::new();
    }

    let avail = area.width as usize;
    let separator = shortcut_separator(shortcuts, area.width);
    let sep_w = separator.width();

    // Break shortcuts into rows greedily: each row holds as many shortcuts as fit within the available width
    let mut rows: Vec<Vec<usize>> = vec![vec![]];
    let mut cur_row_w: usize = 0;
    for (idx, shortcut) in shortcuts.iter().enumerate() {
        let label_w = shortcut.label.width();
        let needed = if rows.last().unwrap().is_empty() {
            label_w
        } else {
            cur_row_w + sep_w + label_w
        };

        if needed > avail && !rows.last().unwrap().is_empty() {
            rows.push(vec![idx]);
            cur_row_w = label_w;
        } else {
            rows.last_mut().unwrap().push(idx);
            cur_row_w = needed;
        }
    }

    // Limit to available height.
    rows.truncate(area.height as usize);

    // Render rows bottom-aligned: last row at the bottom of the area.
    let num_rows = rows.len() as u16;
    let mut hits = Vec::new();
    let row_end = area.x + area.width;

    for (row_idx, row_indices) in rows.iter().enumerate() {
        let y = area.y + area.height - num_rows + row_idx as u16;

        // Compute this row's total width for centering.
        let row_total: usize = row_indices
            .iter()
            .map(|&i| shortcuts.get(i).map(|s| s.label.width()).unwrap_or(0))
            .sum::<usize>()
            + sep_w * row_indices.len().saturating_sub(1);
        let start_x = if row_total > avail {
            area.x
        } else {
            area.x + (area.width.saturating_sub(row_total as u16)) / 2
        };

        let mut cur_x = start_x;

        for (local_idx, &shortcut_idx) in row_indices.iter().enumerate() {
            let Some(shortcut) = shortcuts.get(shortcut_idx) else {
                continue;
            };
            let remaining = row_end.saturating_sub(cur_x) as usize;
            if remaining == 0 {
                break;
            }

            let display = shortcut
                .label
                .get(..byte_offset_at_width(shortcut.label, remaining))
                .unwrap_or("");
            let visible_w = display.width() as u16;
            let clickable = shortcut.clickable
                && match (shortcut.id, scroll) {
                    (footer_key::UP, Some((offset, _))) => offset > 0,
                    (footer_key::DOWN, Some((offset, max))) => offset < max,
                    _ => true,
                };
            let is_hovered = clickable && hovered == Some(shortcut_idx);

            // Underlay: fill cell bg with bg_highlight on hover.
            if is_hovered {
                let hover_bg = Style::default().bg(theme.bg_highlight);
                for x in cur_x..cur_x + visible_w {
                    if let Some(cell) = buf.cell_mut((x, y)) {
                        cell.set_style(hover_bg);
                    }
                }
            }

            // Split the label at the first whitespace
            // The leading token is the "key" (bold text_secondary); the rest is the descriptive label (gray, the tertiary shade)
            // Single-token labels render entirely as the key
            let (key_part, label_part) = split_shortcut_label(display);

            let mut key_style = Style::default()
                .fg(theme.text_secondary)
                .add_modifier(Modifier::BOLD);
            if !clickable
                && matches!(
                    shortcut.id,
                    footer_key::UP | footer_key::DOWN | footer_key::ENTER
                )
            {
                key_style = theme.muted();
            }
            if is_hovered {
                key_style = key_style.bg(theme.bg_highlight);
            }
            buf.set_string(cur_x, y, key_part, key_style);

            if !label_part.is_empty() {
                let key_w = key_part.width() as u16;
                // muted(): DIM where `gray` is Reset (terminal theme).
                let mut label_style = theme.muted();
                if is_hovered {
                    label_style = label_style.bg(theme.bg_highlight);
                }
                buf.set_string(cur_x + key_w, y, label_part, label_style);
            }

            // Terminal theme (Reset band slots): the bg_highlight hover
            // underlay is invisible — reverse video carries the cue.
            if is_hovered && theme.is_bandless() {
                let hover_rect = Rect {
                    x: cur_x,
                    y,
                    width: visible_w,
                    height: 1,
                };
                buf.set_style(
                    hover_rect,
                    Style::default().add_modifier(Modifier::REVERSED),
                );
            }

            hits.push(ShortcutHitArea {
                rect: Rect {
                    x: cur_x,
                    y,
                    width: visible_w,
                    height: 1,
                },
                id: shortcut.id,
                shortcuts_idx: shortcut_idx,
                clickable,
            });

            cur_x += visible_w;
            // Separator after every shortcut except the last in this row.
            if local_idx + 1 < row_indices.len() {
                let sep_remaining = row_end.saturating_sub(cur_x) as usize;
                if sep_remaining == 0 {
                    break;
                }
                let sep_display = separator
                    .get(..byte_offset_at_width(separator, sep_remaining))
                    .unwrap_or("");
                buf.set_string(cur_x, y, sep_display, Style::default().fg(theme.gray_dim));
                cur_x += sep_display.width() as u16;
            }
        }
    }

    hits
}

pub(super) fn title_budget(width: u16) -> usize {
    width.saturating_sub(12) as usize
}

/// First candidate that fits `width`, else truncate the last.
pub(crate) fn fit_tip_line<'a>(candidates: &[&'a str], width: usize) -> std::borrow::Cow<'a, str> {
    if width == 0 {
        return std::borrow::Cow::Borrowed("");
    }
    for &c in candidates {
        if c.width() <= width {
            return std::borrow::Cow::Borrowed(c);
        }
    }
    match candidates.last().copied().filter(|s| !s.is_empty()) {
        Some(last) => std::borrow::Cow::Owned(crate::render::line_utils::truncate_str(last, width)),
        None => std::borrow::Cow::Borrowed(""),
    }
}

pub(crate) fn render_centered_tip_footer(buf: &mut Buffer, area: Rect, theme: &Theme, text: &str) {
    if area.width == 0 || area.height == 0 {
        return;
    }
    let style = Style::default()
        .fg(theme.gray_dim)
        .bg(theme.bg_base)
        .add_modifier(Modifier::ITALIC);
    buf.set_style(area, Style::default().bg(theme.bg_base));
    let area_w = area.width as usize;
    let rendered: std::borrow::Cow<'_, str> = if text.width() <= area_w {
        std::borrow::Cow::Borrowed(text)
    } else {
        std::borrow::Cow::Owned(crate::render::line_utils::truncate_str(text, area_w))
    };
    let width = (rendered.width() as u16).min(area.width);
    let start_x = area.x + (area.width.saturating_sub(width) / 2);
    buf.set_span(
        start_x,
        area.y,
        &Span::styled(rendered.as_ref(), style),
        width,
    );
}

/// No tip if height < 3; blank gap above tip when height >= 6.
pub(crate) fn split_content_for_tip_footer(content: Rect) -> (Rect, Option<Rect>) {
    if content.height < 3 {
        return (content, None);
    }
    let gap = u16::from(content.height >= 6);
    let body = Rect {
        height: content.height - 1 - gap,
        ..content
    };
    let tip = Rect {
        y: content.y + content.height - 1,
        height: 1,
        ..content
    };
    (body, Some(tip))
}

/// Reserve a blank chrome row between tip and shortcut hints.
pub(crate) fn footer_lines_with_tip_gap(
    area: Rect,
    sizing: &ModalSizing,
    shortcuts: &[Shortcut<'_>],
) -> u16 {
    predict_shortcut_rows(area, sizing, shortcuts)
        .saturating_add(1)
        .max(2)
}

/// Render a fold indicator glyph at position `(x, y)`.
pub fn fold_indicator_span(
    collapsed: bool,
    hovered: bool,
    bg: Option<ratatui::style::Color>,
    theme: &Theme,
) -> Span<'static> {
    let glyph = if collapsed {
        format!("{} ", crate::glyphs::chevron())
    } else {
        format!("{} ", crate::glyphs::diamond_filled())
    };
    let fg = if hovered {
        theme.text_primary
    } else {
        theme.gray_dim
    };
    let mods = if hovered {
        Modifier::BOLD
    } else {
        Modifier::empty()
    };
    let mut style = Style::default().fg(fg).add_modifier(mods);
    if let Some(c) = bg {
        style = style.bg(c);
    }
    Span::styled(glyph, style)
}

/// Render a fold indicator directly into a buffer at `(x, y)`.
///
/// Convenience wrapper around [`fold_indicator_span`] that writes the glyph into `buf` and returns the number of columns consumed (always 2).
pub fn render_fold_indicator(
    buf: &mut Buffer,
    x: u16,
    y: u16,
    collapsed: bool,
    hovered: bool,
    bg: Option<ratatui::style::Color>,
    theme: &Theme,
) -> u16 {
    let span = fold_indicator_span(collapsed, hovered, bg, theme);
    let width = 2u16;
    buf.set_span(x, y, &span, width);
    width
}

/// Process a key event against the modal chrome. Otherwise `Unhandled` for Left/Right etc so the
/// caller can handle.
pub fn handle_modal_key(
    state: &mut ModalWindowState,
    key: &KeyEvent,
    config: &ModalWindowConfig<'_>,
) -> ModalWindowOutcome {
    match key.code {
        KeyCode::Esc => ModalWindowOutcome::CloseRequested,
        KeyCode::Left | KeyCode::Char('h') => {
            if state.tabs_focused {
                ModalWindowOutcome::Unhandled
            } else if let Some(ref fold) = config.fold_info {
                if fold.collapsible && fold.expanded {
                    ModalWindowOutcome::CollapseGroup
                } else if fold.has_details && fold.details_expanded {
                    ModalWindowOutcome::CollapseDetails
                } else if let Some(parent) = fold.parent_index {
                    ModalWindowOutcome::JumpToParent(parent)
                } else {
                    ModalWindowOutcome::Unhandled
                }
            } else {
                ModalWindowOutcome::Unhandled
            }
        }
        KeyCode::Right | KeyCode::Char('l') => {
            if state.tabs_focused {
                ModalWindowOutcome::Unhandled
            } else if let Some(ref fold) = config.fold_info {
                if fold.collapsible && !fold.expanded {
                    ModalWindowOutcome::ExpandGroup
                } else if fold.has_details && !fold.details_expanded {
                    ModalWindowOutcome::ExpandDetails
                } else {
                    ModalWindowOutcome::Unhandled
                }
            } else {
                ModalWindowOutcome::Unhandled
            }
        }
        _ => ModalWindowOutcome::Unhandled,
    }
}

/// Process a mouse event against the modal chrome.
/// Returns `Unhandled` if the event should be passed to the caller's content handler.
pub fn handle_modal_mouse(
    state: &mut ModalWindowState,
    kind: MouseEventKind,
    column: u16,
    row: u16,
) -> ModalWindowOutcome {
    let in_rect = |r: Rect| -> bool {
        column >= r.x && column < r.x + r.width && row >= r.y && row < r.y + r.height
    };

    let on_close = state.close_button_rect.is_some_and(&in_rect);

    // Check if on a tab.
    let on_tab: Option<usize> = state
        .tab_rects
        .iter()
        .enumerate()
        .find_map(|(i, r)| r.filter(|r| in_rect(*r)).map(|_| i));

    let shortcut = state.shortcut_hits.iter().find(|hit| in_rect(hit.rect));
    let action = shortcut.filter(|hit| hit.clickable);
    let on_shortcut = action.map(|hit| hit.id);
    let shortcut_hover_idx = action.map(|hit| hit.shortcuts_idx);

    match kind {
        MouseEventKind::Down(crossterm::event::MouseButton::Left) => {
            if on_close {
                return ModalWindowOutcome::CloseRequested;
            }
            if let Some(tab_idx) = on_tab {
                if tab_idx != state.active_tab {
                    state.active_tab = tab_idx;
                    return ModalWindowOutcome::TabChanged(tab_idx);
                }
                return ModalWindowOutcome::Handled;
            }
            if let Some(id) = on_shortcut {
                return ModalWindowOutcome::ShortcutActivated(id);
            }
            // A click outside the popup area closes the modal
            if let Some(popup) = state.popup_area
                && !in_rect(popup)
            {
                return ModalWindowOutcome::CloseRequested;
            }
            ModalWindowOutcome::Unhandled
        }
        MouseEventKind::Moved => {
            let mut changed = false;
            if state.close_hovered != on_close {
                state.close_hovered = on_close;
                changed = true;
            }
            if state.hovered_shortcut != shortcut_hover_idx {
                state.hovered_shortcut = shortcut_hover_idx;
                changed = true;
            }
            if on_close || shortcut.is_some() || on_tab.is_some() {
                // Cursor is on chrome: consume the event so the caller doesn't interpret it as content interaction
                return ModalWindowOutcome::Handled;
            }
            if changed {
                // Chrome hover state changed (e.g. cursor left a shortcut) but is now in the content area.
                // Return Handled so a redraw clears the stale highlight
                // The content hover will update on the next mouse move
                return ModalWindowOutcome::Handled;
            }
            ModalWindowOutcome::Unhandled
        }
        _ => ModalWindowOutcome::Unhandled,
    }
}

/// Word-wrap text into lines that fit within `max_w` display columns. Measures display width (wide
/// CJK/emoji are 2 columns), not chars, so a fitting line never overflows the modal border; all
/// slicing uses `char_indices`.
pub(crate) fn word_wrap(text: &str, max_w: usize) -> Vec<&str> {
    if max_w == 0 {
        return vec![text];
    }
    let mut result = Vec::new();
    for line in text.lines() {
        if line.is_empty() {
            result.push(line);
            continue;
        }
        let mut remaining = line;
        while !remaining.is_empty() {
            // Byte index of the first char that no longer fits, if any.
            let mut width = 0usize;
            let mut overflow_at = None;
            for (i, ch) in remaining.char_indices() {
                width += unicode_width::UnicodeWidthChar::width(ch).unwrap_or(0);
                if width > max_w {
                    overflow_at = Some(i);
                    break;
                }
            }
            let Some(byte_limit) = overflow_at else {
                result.push(remaining);
                break;
            };
            let cut = remaining
                .get(..byte_limit)
                .and_then(|s| s.rfind(' '))
                .filter(|&i| i > 0)
                .map(|i| i + 1)
                .unwrap_or(byte_limit)
                // A first char wider than max_w must still make progress.
                .max(remaining.chars().next().map_or(0, char::len_utf8));
            let Some((head, tail)) = remaining.split_at_checked(cut) else {
                break;
            };
            result.push(head.trim_end());
            remaining = tail.trim_start();
        }
    }
    result
}

/// Content rect for a full-window overlay inside a modal popup: one column in from each side,
/// from the measured content origin below all tab rows down to `bottom` (exclusive).
pub(crate) fn overlay_content_rect(popup: Rect, y: u16, bottom: u16) -> Option<Rect> {
    let height = bottom.saturating_sub(y);
    let x = popup.x.saturating_add(1);
    let width = popup.width.saturating_sub(2);
    (height > 0 && width > 0).then_some(Rect::new(x, y, width, height))
}

/// Paint `area` with the base background. `Buffer::set_string` merges styles, so `Style::reset`
/// is needed to drop UNDERLINED/BOLD left by whatever the overlay covers.
pub(crate) fn fill_overlay_content(buf: &mut Buffer, area: Rect, theme: &Theme) {
    let clear_style = Style::reset().bg(theme.bg_base);
    for y in area.y..area.y + area.height {
        buf.set_string(area.x, y, " ".repeat(area.width as usize), clear_style);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crossterm::event::{KeyCode, KeyEvent, KeyModifiers, MouseButton, MouseEventKind};

    /// Wrapping by display width (not char count) keeps wide CJK/emoji lines inside the border.
    #[test]
    fn word_wrap_bounds_lines_by_display_width() {
        let text = format!("拒否-Sërver-🚫-{}", "a".repeat(60));
        for line in word_wrap(&text, 20) {
            let w = UnicodeWidthStr::width(line);
            assert!(w <= 20, "line {line:?} is {w} columns wide (max 20)");
        }
    }

    #[test]
    fn overlay_content_rect_is_none_when_popup_too_short() {
        assert_eq!(overlay_content_rect(Rect::new(0, 0, 40, 2), 2, 2), None);
        assert_eq!(overlay_content_rect(Rect::new(0, 0, 2, 20), 2, 10), None);
        assert_eq!(
            overlay_content_rect(Rect::new(5, 3, 40, 20), 5, 15),
            Some(Rect::new(6, 5, 38, 10))
        );
    }

    fn dummy_config<'a>() -> ModalWindowConfig<'a> {
        ModalWindowConfig {
            title: "Test",
            tabs: None,
            shortcuts: &[],
            sizing: ModalSizing::default(),
            fold_info: None,
        }
    }

    /// The `i search` footer hint appears only in vim NAV mode (vim-mode on, search inactive), not when typing and not when vim-mode is off.
    #[test]
    fn vim_nav_search_hint_only_in_vim_nav_mode() {
        crate::appearance::cache::set_vim_mode(true);
        let mut nav: Vec<Shortcut<'static>> = vec![];
        push_vim_nav_search_hint(&mut nav, false);
        assert!(
            nav.iter().any(|s| s.label == "i search"),
            "vim + nav must surface the i hint"
        );

        let mut searching: Vec<Shortcut<'static>> = vec![];
        push_vim_nav_search_hint(&mut searching, true);
        assert!(searching.is_empty(), "no i hint while already searching");

        crate::appearance::cache::set_vim_mode(false);
        let mut off: Vec<Shortcut<'static>> = vec![];
        push_vim_nav_search_hint(&mut off, false);
        assert!(off.is_empty(), "no i hint when vim-mode is off");
    }

    /// Embedded mode (minimal) fills the given area with no centered popup box; the default (full TUI) renders a smaller, centered popup.
    #[test]
    #[serial_test::serial]
    fn embedded_fills_area_without_centering() {
        use ratatui::buffer::Buffer;
        use ratatui::layout::Rect;

        let theme = Theme::current();
        let area = Rect::new(0, 0, 80, 24);
        let config = dummy_config();

        // Default (full TUI): a centered popup strictly smaller than the area.
        set_embedded(false);
        let mut buf = Buffer::empty(area);
        let mut state = ModalWindowState::new();
        let centered =
            render_modal_window(&mut buf, area, &mut state, &config, &theme).expect("renders");
        assert_ne!(
            state.popup_area,
            Some(area),
            "full TUI centers a smaller popup"
        );

        // Embedded (minimal): fills the full area, borderless, so content is wider than the centered popup's content
        set_embedded(true);
        let mut buf = Buffer::empty(area);
        let mut state = ModalWindowState::new();
        let embedded =
            render_modal_window(&mut buf, area, &mut state, &config, &theme).expect("renders");
        assert_eq!(
            state.popup_area,
            Some(area),
            "embedded fills the whole area (no centered box)"
        );
        assert!(
            embedded.content.width > centered.content.width,
            "embedded content ({}) spans wider than the centered popup ({})",
            embedded.content.width,
            centered.content.width
        );

        // Reset the process-global flag for other tests.
        set_embedded(false);
    }

    #[test]
    fn centered_tip_footer_centers_and_clips() {
        use ratatui::buffer::Buffer;
        use ratatui::layout::Rect;

        let theme = Theme::current();
        const TEXT: &str = "Tip · Ask Aster Code about the docs";
        let row_text = |width: u16| {
            let area = Rect {
                x: 0,
                y: 0,
                width,
                height: 1,
            };
            let mut buf = Buffer::empty(area);
            render_centered_tip_footer(&mut buf, area, &theme, TEXT);
            (0..width)
                .filter_map(|x| buf.cell((x, 0)).map(|c| c.symbol().to_string()))
                .collect::<String>()
        };

        let wide = row_text(80);
        let start = wide.find("Tip").expect("Tip");
        let trailing = wide.chars().rev().take_while(|c| *c == ' ').count();
        assert!(start.abs_diff(trailing) <= 1, "not centered: {wide:?}");
        assert!(wide.contains("Ask Aster Code about the docs"));

        let tiny = row_text(10);
        assert!(tiny.contains("Tip"));
        assert!(tiny.trim_end().chars().count() <= 10);
    }

    #[test]
    fn split_content_for_tip_footer_thresholds() {
        let (body, tip) = split_content_for_tip_footer(Rect {
            x: 2,
            y: 3,
            width: 40,
            height: 8,
        });
        assert_eq!(body.height, 6);
        assert_eq!(tip.expect("tip").y, 3 + 8 - 1);

        let (body, tip) = split_content_for_tip_footer(Rect {
            x: 0,
            y: 0,
            width: 20,
            height: 4,
        });
        assert_eq!(body.height, 3);
        assert!(tip.is_some());

        let tiny = Rect {
            x: 0,
            y: 0,
            width: 20,
            height: 2,
        };
        let (body, tip) = split_content_for_tip_footer(tiny);
        assert!(tip.is_none());
        assert_eq!(body, tiny);
    }

    #[test]
    fn fit_tip_line_picks_first_fit_then_truncates() {
        assert_eq!(fit_tip_line(&["abcdef", "xy"], 10).as_ref(), "abcdef");
        assert_eq!(fit_tip_line(&["abcdef", "xy"], 4).as_ref(), "xy");
        assert!(fit_tip_line(&["abcdef", "xy"], 1).as_ref().width() <= 1);
    }

    #[test]
    fn modal_sizing_with_compact_reduces_margins_aggressively() {
        let base = ModalSizing {
            width_pct: 0.8,
            max_width: 120,
            min_width: 50,
            v_margin: 5,
            h_pad: 3,
            v_pad: 2,
            footer_lines: 2,
        };

        // Default (compact=false) keeps original values
        assert_eq!(base.v_margin, 5);
        assert_eq!(base.h_pad, 3);
        assert_eq!(base.v_pad, 2);

        let compact = base.with_compact(true);
        assert_eq!(
            compact.v_margin, 0,
            "v_margin must be 0 in compact mode for max height"
        );
        assert_eq!(
            compact.h_pad, 1,
            "h_pad clamped to MIN 1 for accent/selection border"
        );
        assert_eq!(
            compact.v_pad, 0,
            "v_pad must be 0 so search bar / first row sits tight"
        );
        // Other fields unchanged
        assert_eq!(compact.width_pct, 0.8);
        assert_eq!(compact.max_width, 120);

        // Calling with false is a no-op
        let unchanged = base.with_compact(false);
        assert_eq!(unchanged.v_margin, 5);
        assert_eq!(unchanged.h_pad, 3);
    }

    #[test]
    fn modal_width_never_exceeds_narrow_terminal() {
        // Regression: the min_width floor used to re-inflate the modal past a narrow buffer.
        for sizing in [ModalSizing::medium(), ModalSizing::large()] {
            for width in 0..=70 {
                let (w, _) = compute_modal_dims(Rect::new(0, 0, width, 85), &sizing);
                assert!(w <= width, "modal width {w} overflows {width}-col terminal");
            }
        }
    }

    #[test]
    fn new_defaults() {
        let s = ModalWindowState::new();
        assert!(!s.close_hovered);
        assert_eq!(s.close_button_rect, None);
        assert_eq!(s.popup_area, None);
        assert_eq!(s.active_tab, 0);
        assert_eq!(s.tab_count, 0);
        assert!(s.tab_rects.is_empty());
        assert!(s.shortcut_hits.is_empty());
        assert_eq!(s.hovered_shortcut, None);
    }

    #[test]
    fn with_tabs_initialises_rects() {
        let s = ModalWindowState::with_tabs(3);
        assert_eq!(s.tab_count, 3);
        assert_eq!(s.tab_rects.len(), 3);
        assert!(s.tab_rects.iter().all(|r| r.is_none()));
    }

    #[test]
    fn default_matches_new() {
        let a = ModalWindowState::new();
        let b = ModalWindowState::default();
        assert_eq!(a.tab_count, b.tab_count);
        assert_eq!(a.close_hovered, b.close_hovered);
    }

    #[test]
    fn key_esc_returns_close_requested() {
        let mut state = ModalWindowState::new();
        let config = dummy_config();
        let esc = KeyEvent::new(KeyCode::Esc, KeyModifiers::NONE);
        assert_eq!(
            handle_modal_key(&mut state, &esc, &config),
            ModalWindowOutcome::CloseRequested
        );
    }

    #[test]
    fn key_other_returns_unhandled() {
        let mut state = ModalWindowState::new();
        let config = dummy_config();
        let j = KeyEvent::new(KeyCode::Char('j'), KeyModifiers::NONE);
        assert_eq!(
            handle_modal_key(&mut state, &j, &config),
            ModalWindowOutcome::Unhandled
        );
    }

    #[test]
    fn key_left_without_fold_info_returns_unhandled() {
        let mut state = ModalWindowState::new();
        let config = dummy_config();
        let left = KeyEvent::new(KeyCode::Left, KeyModifiers::NONE);
        assert_eq!(
            handle_modal_key(&mut state, &left, &config),
            ModalWindowOutcome::Unhandled
        );
    }

    #[test]
    fn key_h_without_fold_info_returns_unhandled() {
        let mut state = ModalWindowState::new();
        let config = dummy_config();
        let h = KeyEvent::new(KeyCode::Char('h'), KeyModifiers::NONE);
        assert_eq!(
            handle_modal_key(&mut state, &h, &config),
            ModalWindowOutcome::Unhandled
        );
    }

    #[test]
    fn key_right_without_fold_info_returns_unhandled() {
        let mut state = ModalWindowState::new();
        let config = dummy_config();
        let right = KeyEvent::new(KeyCode::Right, KeyModifiers::NONE);
        assert_eq!(
            handle_modal_key(&mut state, &right, &config),
            ModalWindowOutcome::Unhandled
        );
    }

    #[test]
    fn key_l_without_fold_info_returns_unhandled() {
        let mut state = ModalWindowState::new();
        let config = dummy_config();
        let l = KeyEvent::new(KeyCode::Char('l'), KeyModifiers::NONE);
        assert_eq!(
            handle_modal_key(&mut state, &l, &config),
            ModalWindowOutcome::Unhandled
        );
    }

    fn config_with_fold<'a>(fold_info: FoldInfo) -> ModalWindowConfig<'a> {
        ModalWindowConfig {
            title: "Test",
            tabs: None,
            shortcuts: &[],
            sizing: ModalSizing::default(),
            fold_info: Some(fold_info),
        }
    }

    #[test]
    fn left_on_expanded_collapsible_returns_collapse_group() {
        let mut state = ModalWindowState::new();
        let config = config_with_fold(FoldInfo {
            collapsible: true,
            expanded: true,
            has_details: false,
            details_expanded: false,
            parent_index: None,
        });
        let left = KeyEvent::new(KeyCode::Left, KeyModifiers::NONE);
        assert_eq!(
            handle_modal_key(&mut state, &left, &config),
            ModalWindowOutcome::CollapseGroup
        );
    }

    #[test]
    fn right_on_collapsed_collapsible_returns_expand_group() {
        let mut state = ModalWindowState::new();
        let config = config_with_fold(FoldInfo {
            collapsible: true,
            expanded: false,
            has_details: false,
            details_expanded: false,
            parent_index: None,
        });
        let right = KeyEvent::new(KeyCode::Right, KeyModifiers::NONE);
        assert_eq!(
            handle_modal_key(&mut state, &right, &config),
            ModalWindowOutcome::ExpandGroup
        );
    }

    #[test]
    fn left_on_collapsed_collapsible_with_parent_returns_jump() {
        let mut state = ModalWindowState::new();
        let config = config_with_fold(FoldInfo {
            collapsible: true,
            expanded: false,
            has_details: false,
            details_expanded: false,
            parent_index: Some(3),
        });
        let left = KeyEvent::new(KeyCode::Left, KeyModifiers::NONE);
        assert_eq!(
            handle_modal_key(&mut state, &left, &config),
            ModalWindowOutcome::JumpToParent(3)
        );
    }

    #[test]
    fn left_on_collapsed_collapsible_without_parent_returns_unhandled() {
        let mut state = ModalWindowState::new();
        let config = config_with_fold(FoldInfo {
            collapsible: true,
            expanded: false,
            has_details: false,
            details_expanded: false,
            parent_index: None,
        });
        let left = KeyEvent::new(KeyCode::Left, KeyModifiers::NONE);
        assert_eq!(
            handle_modal_key(&mut state, &left, &config),
            ModalWindowOutcome::Unhandled
        );
    }

    #[test]
    fn left_on_expanded_details_returns_collapse_details() {
        let mut state = ModalWindowState::new();
        let config = config_with_fold(FoldInfo {
            collapsible: false,
            expanded: false,
            has_details: true,
            details_expanded: true,
            parent_index: Some(0),
        });
        let left = KeyEvent::new(KeyCode::Left, KeyModifiers::NONE);
        assert_eq!(
            handle_modal_key(&mut state, &left, &config),
            ModalWindowOutcome::CollapseDetails
        );
    }

    #[test]
    fn right_on_collapsed_details_returns_expand_details() {
        let mut state = ModalWindowState::new();
        let config = config_with_fold(FoldInfo {
            collapsible: false,
            expanded: false,
            has_details: true,
            details_expanded: false,
            parent_index: Some(0),
        });
        let right = KeyEvent::new(KeyCode::Right, KeyModifiers::NONE);
        assert_eq!(
            handle_modal_key(&mut state, &right, &config),
            ModalWindowOutcome::ExpandDetails
        );
    }

    #[test]
    fn left_on_leaf_without_details_returns_jump_to_parent() {
        let mut state = ModalWindowState::new();
        let config = config_with_fold(FoldInfo {
            collapsible: false,
            expanded: false,
            has_details: false,
            details_expanded: false,
            parent_index: Some(5),
        });
        let left = KeyEvent::new(KeyCode::Left, KeyModifiers::NONE);
        assert_eq!(
            handle_modal_key(&mut state, &left, &config),
            ModalWindowOutcome::JumpToParent(5)
        );
    }

    #[test]
    fn right_on_expanded_collapsible_returns_unhandled() {
        let mut state = ModalWindowState::new();
        let config = config_with_fold(FoldInfo {
            collapsible: true,
            expanded: true,
            has_details: false,
            details_expanded: false,
            parent_index: None,
        });
        let right = KeyEvent::new(KeyCode::Right, KeyModifiers::NONE);
        assert_eq!(
            handle_modal_key(&mut state, &right, &config),
            ModalWindowOutcome::Unhandled
        );
    }

    #[test]
    fn h_key_uses_fold_info_same_as_left() {
        let mut state = ModalWindowState::new();
        let config = config_with_fold(FoldInfo {
            collapsible: true,
            expanded: true,
            has_details: false,
            details_expanded: false,
            parent_index: None,
        });
        let h = KeyEvent::new(KeyCode::Char('h'), KeyModifiers::NONE);
        assert_eq!(
            handle_modal_key(&mut state, &h, &config),
            ModalWindowOutcome::CollapseGroup
        );
    }

    #[test]
    fn l_key_uses_fold_info_same_as_right() {
        let mut state = ModalWindowState::new();
        let config = config_with_fold(FoldInfo {
            collapsible: true,
            expanded: false,
            has_details: false,
            details_expanded: false,
            parent_index: None,
        });
        let l = KeyEvent::new(KeyCode::Char('l'), KeyModifiers::NONE);
        assert_eq!(
            handle_modal_key(&mut state, &l, &config),
            ModalWindowOutcome::ExpandGroup
        );
    }

    #[test]
    fn left_collapse_group_wins_over_collapse_details() {
        // When the entry is collapsible and expanded, and also has expanded details, CollapseGroup takes priority (group collapse first)
        let mut state = ModalWindowState::new();
        let config = config_with_fold(FoldInfo {
            collapsible: true,
            expanded: true,
            has_details: true,
            details_expanded: true,
            parent_index: Some(0),
        });
        let left = KeyEvent::new(KeyCode::Left, KeyModifiers::NONE);
        assert_eq!(
            handle_modal_key(&mut state, &left, &config),
            ModalWindowOutcome::CollapseGroup
        );
    }

    #[test]
    fn right_expand_group_wins_over_expand_details() {
        // When the entry is collapsible and collapsed, and also has unexpanded details, ExpandGroup takes priority
        let mut state = ModalWindowState::new();
        let config = config_with_fold(FoldInfo {
            collapsible: true,
            expanded: false,
            has_details: true,
            details_expanded: false,
            parent_index: Some(0),
        });
        let right = KeyEvent::new(KeyCode::Right, KeyModifiers::NONE);
        assert_eq!(
            handle_modal_key(&mut state, &right, &config),
            ModalWindowOutcome::ExpandGroup
        );
    }

    #[test]
    fn right_on_expanded_collapsible_with_unexpanded_details_returns_expand_details() {
        // Expanded group header still has unexpanded detail fields: Right falls through to ExpandDetails
        let mut state = ModalWindowState::new();
        let config = config_with_fold(FoldInfo {
            collapsible: true,
            expanded: true,
            has_details: true,
            details_expanded: false,
            parent_index: None,
        });
        let right = KeyEvent::new(KeyCode::Right, KeyModifiers::NONE);
        assert_eq!(
            handle_modal_key(&mut state, &right, &config),
            ModalWindowOutcome::ExpandDetails
        );
    }

    #[test]
    fn left_on_bare_leaf_no_parent_returns_unhandled() {
        // Leaf with no details and no parent: nothing to do.
        let mut state = ModalWindowState::new();
        let config = config_with_fold(FoldInfo {
            collapsible: false,
            expanded: false,
            has_details: false,
            details_expanded: false,
            parent_index: None,
        });
        let left = KeyEvent::new(KeyCode::Left, KeyModifiers::NONE);
        assert_eq!(
            handle_modal_key(&mut state, &left, &config),
            ModalWindowOutcome::Unhandled
        );
    }

    #[test]
    fn right_on_fully_expanded_details_returns_unhandled() {
        // Details already expanded, not collapsible: nothing to expand.
        let mut state = ModalWindowState::new();
        let config = config_with_fold(FoldInfo {
            collapsible: false,
            expanded: false,
            has_details: true,
            details_expanded: true,
            parent_index: Some(0),
        });
        let right = KeyEvent::new(KeyCode::Right, KeyModifiers::NONE);
        assert_eq!(
            handle_modal_key(&mut state, &right, &config),
            ModalWindowOutcome::Unhandled
        );
    }

    #[test]
    fn esc_with_fold_info_returns_close_requested() {
        let mut state = ModalWindowState::new();
        let config = config_with_fold(FoldInfo {
            collapsible: true,
            expanded: true,
            has_details: false,
            details_expanded: false,
            parent_index: None,
        });
        let esc = KeyEvent::new(KeyCode::Esc, KeyModifiers::NONE);
        assert_eq!(
            handle_modal_key(&mut state, &esc, &config),
            ModalWindowOutcome::CloseRequested
        );
    }

    #[test]
    fn click_on_close_button_returns_close_requested() {
        let mut state = ModalWindowState::new();
        state.close_button_rect = Some(Rect {
            x: 90,
            y: 5,
            width: 5,
            height: 1,
        });
        state.popup_area = Some(Rect {
            x: 10,
            y: 5,
            width: 100,
            height: 30,
        });
        let outcome =
            handle_modal_mouse(&mut state, MouseEventKind::Down(MouseButton::Left), 92, 5);
        assert_eq!(outcome, ModalWindowOutcome::CloseRequested);
    }

    #[test]
    fn click_outside_popup_returns_close_requested() {
        let mut state = ModalWindowState::new();
        state.popup_area = Some(Rect {
            x: 10,
            y: 5,
            width: 80,
            height: 30,
        });
        let outcome = handle_modal_mouse(&mut state, MouseEventKind::Down(MouseButton::Left), 5, 5);
        assert_eq!(outcome, ModalWindowOutcome::CloseRequested);
    }

    #[test]
    fn click_inside_popup_no_chrome_returns_unhandled() {
        let mut state = ModalWindowState::new();
        state.popup_area = Some(Rect {
            x: 10,
            y: 5,
            width: 80,
            height: 30,
        });
        let outcome =
            handle_modal_mouse(&mut state, MouseEventKind::Down(MouseButton::Left), 50, 20);
        assert_eq!(outcome, ModalWindowOutcome::Unhandled);
    }

    #[test]
    fn click_on_shortcut_returns_shortcut_activated() {
        let mut state = ModalWindowState::new();
        state.popup_area = Some(Rect {
            x: 10,
            y: 5,
            width: 80,
            height: 30,
        });
        state.shortcut_hits = vec![ShortcutHitArea {
            rect: Rect {
                x: 30,
                y: 32,
                width: 10,
                height: 1,
            },
            id: 42,
            shortcuts_idx: 3,
            clickable: true,
        }];
        let outcome =
            handle_modal_mouse(&mut state, MouseEventKind::Down(MouseButton::Left), 35, 32);
        assert_eq!(outcome, ModalWindowOutcome::ShortcutActivated(42));
    }

    #[test]
    fn hover_over_close_sets_hovered_and_returns_handled() {
        let mut state = ModalWindowState::new();
        state.close_button_rect = Some(Rect {
            x: 90,
            y: 5,
            width: 5,
            height: 1,
        });
        state.popup_area = Some(Rect {
            x: 10,
            y: 5,
            width: 100,
            height: 30,
        });
        assert!(!state.close_hovered);
        let outcome = handle_modal_mouse(&mut state, MouseEventKind::Moved, 92, 5);
        assert_eq!(outcome, ModalWindowOutcome::Handled);
        assert!(state.close_hovered);
    }

    #[test]
    fn hover_leaving_shortcut_returns_handled_for_redraw() {
        let mut state = ModalWindowState::new();
        state.popup_area = Some(Rect {
            x: 10,
            y: 5,
            width: 80,
            height: 30,
        });
        state.shortcut_hits = vec![ShortcutHitArea {
            rect: Rect {
                x: 30,
                y: 32,
                width: 10,
                height: 1,
            },
            id: 1,
            shortcuts_idx: 4,
            clickable: true,
        }];
        state.hovered_shortcut = Some(4);
        let outcome = handle_modal_mouse(&mut state, MouseEventKind::Moved, 50, 20);
        assert_eq!(outcome, ModalWindowOutcome::Handled);
        assert_eq!(state.hovered_shortcut, None);
    }

    #[test]
    fn hover_no_change_returns_unhandled() {
        let mut state = ModalWindowState::new();
        state.popup_area = Some(Rect {
            x: 10,
            y: 5,
            width: 80,
            height: 30,
        });
        let outcome = handle_modal_mouse(&mut state, MouseEventKind::Moved, 50, 20);
        assert_eq!(outcome, ModalWindowOutcome::Unhandled);
    }

    #[test]
    fn hover_shortcut_uses_shortcuts_idx_not_position_in_hits() {
        // Regression: when non-clickable hint shortcuts precede clickable ones, the hover index must be the full shortcuts-array index (shortcuts_idx)
        // The position within shortcut_hits would never match the renderer's `hovered == Some(idx)` comparison
        // Hover highlights would then never appear
        let mut state = ModalWindowState::new();
        state.popup_area = Some(Rect {
            x: 10,
            y: 5,
            width: 80,
            height: 30,
        });
        // Simulate 3 non-clickable hints before this clickable shortcut.
        // The clickable shortcut is at shortcuts_idx=3 in the full array but at position 0 in shortcut_hits
        state.shortcut_hits = vec![ShortcutHitArea {
            rect: Rect {
                x: 40,
                y: 32,
                width: 8,
                height: 1,
            },
            id: 99,
            shortcuts_idx: 3,
            clickable: true,
        }];
        let outcome = handle_modal_mouse(&mut state, MouseEventKind::Moved, 44, 32);
        assert_eq!(outcome, ModalWindowOutcome::Handled);
        // hovered_shortcut must be 3 (shortcuts_idx), not 0 (position in hits)
        assert_eq!(state.hovered_shortcut, Some(3));
    }

    #[test]
    fn modal_sizing_medium_has_expected_values() {
        let m = ModalSizing::medium();
        assert_eq!(m.width_pct, 0.60);
        assert_eq!(m.max_width, 120);
        assert_eq!(m.min_width, 44);
        assert_eq!(m.v_margin, 4);
        assert_eq!(m.h_pad, 2);
        assert_eq!(m.v_pad, 1);
        assert_eq!(m.footer_lines, 2);
    }

    #[test]
    fn modal_sizing_large_matches_default() {
        assert_eq!(ModalSizing::large(), ModalSizing::default());
    }

    #[test]
    fn split_shortcut_label_basic_ascii() {
        assert_eq!(split_shortcut_label("Esc cancel"), ("Esc", " cancel"));
        assert_eq!(split_shortcut_label("Enter select"), ("Enter", " select"));
    }

    #[test]
    fn split_shortcut_label_multi_word_label() {
        // Only the first whitespace splits; remaining spaces stay in label
        assert_eq!(
            split_shortcut_label("Enter import 3"),
            ("Enter", " import 3")
        );
        assert_eq!(
            split_shortcut_label("x confirm delete"),
            ("x", " confirm delete")
        );
    }

    #[test]
    fn split_shortcut_label_unicode_arrows() {
        // Arrow characters are multi-byte but split_at uses the byte offset returned by char_indices, so the slice is valid UTF-8
        let (k, l) = split_shortcut_label("\u{2191}/\u{2193} nav");
        assert_eq!(k, "\u{2191}/\u{2193}");
        assert_eq!(l, " nav");

        let (k, l) = split_shortcut_label("\u{2191}\u{2193} nav");
        assert_eq!(k, "\u{2191}\u{2193}");
        assert_eq!(l, " nav");
    }

    #[test]
    fn split_shortcut_label_no_whitespace_is_key_only() {
        assert_eq!(split_shortcut_label("Esc"), ("Esc", ""));
        assert_eq!(split_shortcut_label(""), ("", ""));
    }

    #[test]
    fn split_shortcut_label_only_splits_on_ascii_space() {
        // Tabs, NBSP, and other non-space whitespace must NOT split; only ASCII ' ' is a separator
        // This keeps interpolated labels safe from accidental key/label boundary surprises
        assert_eq!(split_shortcut_label("Esc\tcancel"), ("Esc\tcancel", ""));
        assert_eq!(
            split_shortcut_label("Esc\u{00A0}cancel"),
            ("Esc\u{00A0}cancel", "")
        );
        // ASCII space takes precedence even when other whitespace appears later.
        assert_eq!(
            split_shortcut_label("Esc cancel\twith\ttabs"),
            ("Esc", " cancel\twith\ttabs")
        );
    }
}

#[cfg(test)]
#[path = "modal_footer_tests.rs"]
pub(crate) mod footer_tests;
