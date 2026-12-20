use ratatui::buffer::Buffer;
use ratatui::layout::Rect;
use ratatui::style::Style;
use ratatui::text::Span;
use ratatui::widgets::Widget;

use crate::theme::Theme;

/// The parent supplies horizontal padding. Reserve one column between labels.
pub struct StatusBar<'a> {
    /// Left-aligned content (e.g., "Context: 5.2k tokens")
    pub left: &'a str,
    /// Center content (e.g., "Turn 2/3")
    pub center: Option<&'a str>,
    /// Right-aligned content (e.g., view mode indicator)
    pub right: Option<&'a str>,
}

impl<'a> StatusBar<'a> {
    pub fn new(left: &'a str) -> Self {
        Self {
            left,
            center: None,
            right: None,
        }
    }

    pub fn center(mut self, text: &'a str) -> Self {
        self.center = Some(text);
        self
    }

    pub fn right(mut self, text: &'a str) -> Self {
        self.right = Some(text);
        self
    }
}

impl Widget for StatusBar<'_> {
    fn render(self, area: Rect, buf: &mut Buffer) {
        if area.height == 0 {
            return;
        }

        let theme = Theme::current();

        if area.width < 10 {
            return;
        }

        let style = Style::default().fg(theme.gray).bg(theme.bg_base);
        buf.set_style(area, Style::default().bg(theme.bg_base));

        let mut available = area.width;
        if let Some(right) = self.right.filter(|text| !text.is_empty()) {
            let span = Span::styled(right, style);
            if span.width() < usize::from(area.width) {
                let width = span.width() as u16;
                buf.set_span(area.right() - width, area.y, &span, width);
                available -= width + 1;
            }
        }

        let text = crate::util::truncate_to_width(self.left, usize::from(available));
        let left = Span::styled(text, style);
        buf.set_span(area.x, area.y, &left, available);
        if let Some(center) = self.center {
            let span = Span::styled(center, style);
            let offset = usize::from(area.width).saturating_sub(span.width()) / 2;
            if offset > left.width() && offset + span.width() <= usize::from(available) {
                buf.set_span(area.x + offset as u16, area.y, &span, span.width() as u16);
            }
        }
    }
}

#[cfg(test)]
#[path = "status_bar_tests.rs"]
mod tests;
