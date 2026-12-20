//! Shared markdown content with cached word-wrapping.
//!
//! [`MarkdownContent`] wraps a [`StreamingMarkdownRenderer`] and caches the word-wrapped output.
//! Repeated calls to [`output()`](MarkdownContent::output) at the same width are free after the first wrap.
//! Used by both [`AgentMessageBlock`](super::AgentMessageBlock) and [`ThinkingBlock`](super::ThinkingBlock).

use std::cell::RefCell;
use std::sync::{Arc, Weak};

use ratatui::style::Style;
use ratatui::text::{Line, Span};

use crate::render::wrapping::{
    RtOptions, word_wrap_line_with_joiners, word_wrap_lines_with_joiners,
    wrap_code_line_with_joiners,
};
use crate::scrollback::types::{BlockLine, BlockOutput, shift_selection_metadata_for_prefix};

use super::quote_bar::QuoteBarStrip;

pub(crate) const MARKDOWN_BODY_RANGE: u16 = 0;
use crate::syntax::get_syntect;
use crate::theme::{ThemeKind, cache as theme_cache, md_style};
use aster_markdown::{MermaidPreview, StreamingMarkdownRenderer};

/// Mutable rendering state behind a single `RefCell`.
/// Groups the renderer and wrap-cache together.
/// `ensure_wrapped` (called from `&self` methods via the `BlockContent` trait) can then update the table-width setting and the cache in one borrow.
#[derive(Debug, Clone)]
struct RenderState {
    renderer: StreamingMarkdownRenderer,
    /// Search snapshots own the projected text. When the last one goes away,
    /// the renderer's weak reference does not keep the text buffer alive.
    search_text: Weak<String>,
    /// Cached word-wrap result keyed on `(width, generation, theme)`.
    cache_width: usize,
    cache_generation: u64,
    cache_theme: ThemeKind,
    cache_lines: Vec<Line<'static>>,
    cache_joiners: Vec<Option<String>>,
    /// Number of pre-wrap (renderer output) lines that were frozen at the time we last wrapped.
    /// Lines `0..frozen_pre_wrap_count` are stable and their wrapped output is cached in `cache_lines[0..frozen_wrapped_count]`.
    frozen_pre_wrap_count: usize,
    /// Number of post-wrap lines produced by the frozen prefix.
    frozen_wrapped_count: usize,
}

impl RenderState {
    fn rendered_plain_text(&self) -> String {
        let view = self.renderer.view();
        let mut result = String::new();
        for (i, line) in view.lines.iter().enumerate() {
            if i > 0 {
                result.push('\n');
            }
            for span in &line.spans {
                result.push_str(&span.content);
            }
        }
        result
    }
}

/// Shared markdown content with generation-tracked word-wrap cache. The wrap cache is keyed on `(width,
/// generation)`, so scrolling (which doesn't change content) returns the cached result instantly.
#[derive(Debug)]
pub struct MarkdownContent {
    state: RefCell<RenderState>,
    current_raw: bool,
    generation: u64,
}

impl Clone for MarkdownContent {
    fn clone(&self) -> Self {
        let mut state = self.state.borrow().clone();
        // Cloning the renderer can render source that was still deferred in the original.
        state.search_text = Weak::new();
        Self {
            state: RefCell::new(state),
            current_raw: self.current_raw,
            generation: self.generation,
        }
    }
}

/// Borrowed view of cached wrapped lines and joiners.
///
/// Returned by [`MarkdownContent::wrapped_lines`] for blocks that need to post-process the wrapped output (e.g., blending, truncation).
pub struct WrappedLines<'a> {
    pub lines: &'a [Line<'static>],
    pub joiners: &'a [Option<String>],
}

impl MarkdownContent {
    /// Create with initial text (rendered immediately).
    pub fn new(text: impl Into<String>) -> Self {
        Self::new_with_table_width(text, None)
    }

    /// Create with initial text and an optional table width constraint.
    /// When `max_table_width` is `Some(w)`, tables are constrained to fit within `w` display columns.
    /// Useful for pre-rendering markdown before the final display width is known (e.g., plan preview).
    pub fn new_with_table_width(text: impl Into<String>, max_table_width: Option<usize>) -> Self {
        Self::new_inner(text, max_table_width, true, MermaidPreview::Default)
    }

    /// Create source-faithful content: CommonMark soft breaks are preserved as line breaks instead of collapsing to spaces.
    /// Each source line then maps 1:1 to a rendered line.
    /// Used by the line-numbered plan preview, where rendered lines must map back to file lines (e.g. for commenting on a line range).
    pub fn new_source_faithful(text: impl Into<String>, max_table_width: Option<usize>) -> Self {
        Self::new_inner(text, max_table_width, false, MermaidPreview::Default)
    }

    pub(super) fn new_agent_message(text: String, preview: MermaidPreview) -> Self {
        Self::new_inner(text, None, true, preview)
    }

    fn new_inner(
        text: impl Into<String>,
        max_table_width: Option<usize>,
        collapse_soft_breaks: bool,
        mermaid_preview: MermaidPreview,
    ) -> Self {
        let mut renderer = StreamingMarkdownRenderer::new(md_style::style(), true);
        renderer.set_max_table_width(max_table_width);
        renderer.set_collapse_soft_breaks(collapse_soft_breaks);
        renderer.set_mermaid_preview(mermaid_preview);
        let text = text.into();
        let expanded = aster_pager_render::appearance::expand_tabs(&text);
        renderer.push(&expanded);
        // finish() (not render()) so the streaming LaTeX-delimiter normalizer flushes any trailing held-back delimiter bytes
        // This is a complete, one-shot document
        renderer.finish(Some(get_syntect()));
        Self {
            state: RefCell::new(RenderState {
                renderer,
                search_text: Weak::new(),
                cache_width: 0,
                cache_generation: 0,
                cache_theme: theme_cache::current_kind(),
                cache_lines: Vec::new(),
                cache_joiners: Vec::new(),
                frozen_pre_wrap_count: 0,
                frozen_wrapped_count: 0,
            }),
            current_raw: false,
            generation: 1,
        }
    }

    /// Create empty for streaming.
    pub fn streaming() -> Self {
        Self::streaming_with_mermaid_preview(MermaidPreview::Default)
    }

    pub(super) fn streaming_with_mermaid_preview(preview: MermaidPreview) -> Self {
        let mut renderer = StreamingMarkdownRenderer::new(md_style::style(), true);
        renderer.set_mermaid_preview(preview);
        Self {
            state: RefCell::new(RenderState {
                renderer,
                search_text: Weak::new(),
                cache_width: 0,
                cache_generation: 0,
                cache_theme: theme_cache::current_kind(),
                cache_lines: Vec::new(),
                cache_joiners: Vec::new(),
                frozen_pre_wrap_count: 0,
                frozen_wrapped_count: 0,
            }),
            current_raw: false,
            generation: 0,
        }
    }

    pub(super) fn set_mermaid_preview(&self, preview: MermaidPreview) {
        let mut state = self.state.borrow_mut();
        if state.renderer.set_mermaid_preview(preview) {
            state.search_text = Weak::new();
            state.cache_generation = u64::MAX;
            state.frozen_pre_wrap_count = 0;
            state.frozen_wrapped_count = 0;
        }
    }

    /// Append a streaming chunk and re-render.
    pub fn push_chunk(&mut self, chunk: &str) {
        let expanded = aster_pager_render::appearance::expand_tabs(chunk);
        let state = self.state.get_mut();
        state.search_text = Weak::new();
        state
            .renderer
            .push_and_render(&expanded, Some(get_syntect()));
        self.generation += 1;
    }

    /// Append a chunk without rendering immediately.
    ///
    /// Used for historical replay during `session/load` so the pager can batch markdown work and render once after replay completes.
    pub fn push_chunk_deferred(&mut self, chunk: &str) {
        let expanded = aster_pager_render::appearance::expand_tabs(chunk);
        self.state.get_mut().renderer.push(&expanded);
        self.generation += 1;
    }

    /// Finish streaming: full re-render for correctness.
    pub fn finish(&mut self) {
        let state = self.state.get_mut();
        state.search_text = Weak::new();
        state.renderer.finish(Some(get_syntect()));
        // finish() does a full re-render; reset frozen tracking so the next ensure_wrapped re-wraps everything from the new output
        state.frozen_pre_wrap_count = 0;
        state.frozen_wrapped_count = 0;
        self.generation += 1;
    }

    /// Get the source markdown text.
    pub fn text(&self) -> String {
        self.state.borrow().renderer.source().to_string()
    }

    /// Borrow the source markdown without cloning (cold height estimates).
    pub fn with_source<R>(&self, f: impl FnOnce(&str) -> R) -> R {
        let state = self.state.borrow();
        f(state.renderer.source())
    }

    /// Whether the source markdown is empty (zero-alloc, unlike `text()`).
    pub fn is_empty(&self) -> bool {
        self.state.borrow().renderer.source().is_empty()
    }

    /// Get the rendered text as plain text (all ratatui styles stripped).
    ///
    /// Useful for copy-to-clipboard in pretty mode.
    pub fn rendered_plain_text(&self) -> String {
        self.state.borrow().rendered_plain_text()
    }

    pub(in crate::scrollback) fn shared_search_text(&self) -> Option<Arc<String>> {
        let mut state = self.state.borrow_mut();
        if let Some(text) = state.search_text.upgrade() {
            return Some(text);
        }
        let text = state.rendered_plain_text();
        if text.is_empty() {
            return None;
        }
        let text = Arc::new(text);
        state.search_text = Arc::downgrade(&text);
        Some(text)
    }

    /// Get the line source map (rendered line index to source line number).
    /// Each entry maps a pre-wrap rendered line to the source line it came from.
    /// Used for cursor stability when toggling raw/pretty mode.
    pub fn line_source_map(&self) -> Vec<usize> {
        self.state.borrow().renderer.view().line_source_map.to_vec()
    }

    /// Count rendered rows before wrapping without cloning their spans.
    pub(crate) fn pre_wrap_line_count(&self) -> usize {
        self.state.borrow().renderer.view().lines.len()
    }

    /// Get the pre-wrap rendered lines (before word wrapping).
    /// Returns cloned lines from the markdown renderer's current output.
    /// These are styled `Line<'static>` objects at their natural width, suitable for feeding into a ListPane which handles its own wrapping.
    pub fn pre_wrap_lines(&self) -> Vec<Line<'static>> {
        self.state.borrow().renderer.view().lines.to_vec()
    }

    /// Access the pre-wrap hyperlink targets via a closure, avoiding allocation.
    pub fn with_hyperlinks<R>(&self, f: impl FnOnce(&[aster_markdown::HyperlinkTarget]) -> R) -> R {
        let state = self.state.borrow();
        f(state.renderer.view().hyperlinks)
    }

    pub fn with_table_copy_meta<R>(
        &self,
        f: impl FnOnce(&[aster_markdown::TableCopyMeta]) -> R,
    ) -> R {
        let state = self.state.borrow();
        f(state.renderer.view().tables)
    }

    /// Pre-wrap line ranges of the ` ```mermaid ` blocks in the current rendered output, reflecting the current render width.
    /// Avoids allocation (no source rebuild) so the caption path can call it every frame.
    /// The detection skeleton with the diagram source lives in [`mermaid_content`](Self::mermaid_content).
    pub fn mermaid_block_ranges(&self) -> Vec<std::ops::Range<usize>> {
        let state = self.state.borrow();
        super::mermaid_content::mermaid_block_ranges(&state.renderer.view())
    }

    /// Build the Mermaid detection skeleton from the current rendered output.
    /// Call at construction/finish (never per streaming chunk) to capture the detected diagrams.
    /// Detection only; rendering is lazy, driven by the affordance row on click.
    pub fn mermaid_content(&self) -> super::mermaid_content::MermaidContent {
        let state = self.state.borrow();
        super::mermaid_content::MermaidContent::from_view(&state.renderer.view())
    }

    /// Get the current generation counter.
    /// Bumped on every content mutation (push_chunk, finish, set_raw_mode).
    /// Used by viewers to detect when items need rebuilding.
    pub fn generation(&self) -> u64 {
        self.generation
    }

    /// Whether the content is currently in raw mode.
    pub fn is_raw(&self) -> bool {
        self.current_raw
    }

    /// Drop the word-wrap cache (`cache_lines` / `cache_joiners`). Only entries near the viewport need it hot.
    pub fn evict_wrap_cache(&self) {
        let mut state = self.state.borrow_mut();
        if state.cache_lines.is_empty() && state.cache_joiners.is_empty() {
            return;
        }
        state.cache_lines = Vec::new();
        state.cache_joiners = Vec::new();
        state.cache_generation = u64::MAX; // force rebuild on next use
        state.frozen_pre_wrap_count = 0;
        state.frozen_wrapped_count = 0;
    }

    /// Toggle raw mode, re-rendering if changed.
    pub fn set_raw_mode(&mut self, raw: bool) {
        if self.current_raw != raw {
            self.current_raw = raw;
            let state = self.state.get_mut();
            state.search_text = Weak::new();
            state.renderer.set_pretty(!raw);
            state.renderer.render(Some(get_syntect()));
            // set_pretty resets renderer frozen state
            state.frozen_pre_wrap_count = 0;
            state.frozen_wrapped_count = 0;
            self.generation += 1;
        }
    }

    /// Ensure the wrap cache is populated for the given width. Uses incremental wrapping: only re-wraps lines after the
    /// renderer's frozen boundary.
    fn ensure_wrapped(&self, width: usize) {
        let mut state = self.state.borrow_mut();
        let current_theme = theme_cache::current_kind();

        // If the theme changed, update the renderer's style so the re-render below picks up the new colors
        // Resetting cache_generation forces the cache to rebuild even if width and content haven't changed
        if state.cache_theme != current_theme {
            state.renderer.set_style(md_style::style());
            state.cache_theme = current_theme;
            state.cache_generation = u64::MAX; // force cache miss
            // set_style resets renderer frozen state, so our tracking is stale
            state.frozen_pre_wrap_count = 0;
            state.frozen_wrapped_count = 0;
        }

        if state.cache_width == width && state.cache_generation == self.generation {
            return;
        }

        // Width or theme changed: full re-wrap (frozen cache invalid)
        let width_changed = state.cache_width != width;
        if width_changed {
            state.frozen_pre_wrap_count = 0;
            state.frozen_wrapped_count = 0;
        }

        // Update table width and re-render (only re-renders tail internally).
        state.search_text = Weak::new();
        state.renderer.set_max_table_width(Some(width));
        state.renderer.render(Some(get_syntect()));

        let frozen_count = state.renderer.frozen_lines_count();

        // Only two ranges need wrapping. We clone the line slices we need *before* mutating
        // cache_lines, because view() borrows the renderer immutably.

        let pad_code_blocks = !self.current_raw;

        // Step 1: Wrap any newly frozen lines
        let new_frozen_wrapped = if frozen_count > state.frozen_pre_wrap_count {
            state
                .renderer
                .view()
                .lines
                .get(state.frozen_pre_wrap_count..frozen_count)
                .map(|new_frozen| wrap_markdown_lines(new_frozen.to_vec(), width, pad_code_blocks))
        } else {
            None
        };

        // Step 2: Wrap the tail (unfrozen) lines
        let total_lines = state.renderer.view().lines.len();
        let tail_wrapped = if frozen_count < total_lines {
            state
                .renderer
                .view()
                .lines
                .get(frozen_count..)
                .map(|tail| wrap_markdown_lines(tail.to_vec(), width, pad_code_blocks))
        } else {
            None
        };

        // Now mutate the cache (no more borrows of view/renderer)
        // Truncate the stale tail, keeping only the previously frozen wrapped output
        let frozen_wc = state.frozen_wrapped_count;
        state.cache_lines.truncate(frozen_wc);
        state.cache_joiners.truncate(frozen_wc);

        // Append newly frozen wrapped lines
        if let Some((new_lines, new_joiners)) = new_frozen_wrapped {
            state.cache_lines.extend(new_lines);
            state.cache_joiners.extend(new_joiners);
            state.frozen_pre_wrap_count = frozen_count;
            state.frozen_wrapped_count = state.cache_lines.len();
        }

        // Append tail wrapped lines
        if let Some((tail_lines, tail_joiners)) = tail_wrapped {
            state.cache_lines.extend(tail_lines);
            state.cache_joiners.extend(tail_joiners);
        }

        state.cache_width = width;
        state.cache_generation = self.generation;
    }

    /// Access cached wrapped lines + joiners for post-processing.
    /// The closure receives a [`WrappedLines`] reference valid for the duration of the call.
    /// That avoids cloning when the caller only needs to inspect or slice the lines (e.g., ThinkingBlock truncation).
    pub fn with_wrapped_lines<R>(&self, width: usize, f: impl FnOnce(WrappedLines<'_>) -> R) -> R {
        self.ensure_wrapped(width);
        let state = self.state.borrow();
        f(WrappedLines {
            lines: &state.cache_lines,
            joiners: &state.cache_joiners,
        })
    }

    /// Build a [`BlockOutput`] from the cached wrapped lines.
    /// Each line is converted to a [`BlockLine`] with joiner and optional background color (from the line's style, e.g., for code blocks).
    /// This is the common path used by [`AgentMessageBlock`](super::AgentMessageBlock).
    pub fn output(&self, width: usize) -> BlockOutput {
        // Raw mode shows the source `>` markers verbatim; nothing to exclude
        let strip = QuoteBarStrip::new(!self.current_raw);
        let pad_code_blocks = !self.current_raw;
        self.with_wrapped_lines(width, |wrapped| {
            if wrapped.lines.is_empty() {
                BlockOutput {
                    lines: vec![Line::from("").into()],
                }
            } else {
                let mut out_lines = Vec::with_capacity(wrapped.lines.len() + 4);
                let mut active_code_bg: Option<ratatui::style::Color> = None;
                let mut active_prefix = Line::default();

                for (line, joiner) in wrapped.lines.iter().zip(wrapped.joiners.iter()) {
                    let line_bg = pad_code_blocks.then_some(line.style.bg).flatten();

                    let mut content = line.clone();
                    let (prefix_len, prefix) = if line_bg.is_some() {
                        strip.code_prefix(&mut content)
                    } else {
                        (0, Line::default())
                    };

                    // Close the previous code card with a bottom inner-padding row.
                    if let Some(prev_bg) = active_code_bg
                        && (line_bg != Some(prev_bg) || active_prefix.width() != prefix.width())
                    {
                        out_lines.push(
                            BlockLine::separator(active_prefix.clone())
                                .with_background(prev_bg)
                                .with_joiner(Some(String::new())),
                        );
                        active_code_bg = None;
                    }

                    // Open a new code card with a top inner-padding row while keeping
                    // prewrap_index_per_row unchanged for hyperlinks and Mermaid affordances.
                    let mut attach_to_leading_top_pad = false;
                    if let Some(bg) = line_bg
                        && active_code_bg != Some(bg)
                    {
                        active_prefix = prefix;
                        if out_lines.is_empty() {
                            out_lines.push(
                                BlockLine::separator(active_prefix.clone()).with_background(bg),
                            );
                            attach_to_leading_top_pad = true;
                        } else {
                            out_lines.push(
                                BlockLine::separator(active_prefix.clone())
                                    .with_background(bg)
                                    .with_joiner(Some(String::new())),
                            );
                        }
                        active_code_bg = Some(bg);
                    }

                    let (selectable, indent_width) =
                        wrapped_selection(&mut content, &strip, joiner.is_some());
                    let effective_joiner = if attach_to_leading_top_pad && joiner.is_none() {
                        Some(String::new())
                    } else {
                        joiner.clone()
                    };
                    let mut block_line = BlockLine::styled(content)
                        .with_selection_range(Some(MARKDOWN_BODY_RANGE))
                        .with_joiner(effective_joiner);
                    block_line.selectable = selectable;
                    block_line.indent_width = indent_width;
                    if let Some(bg) = line_bg {
                        if prefix_len > 0 {
                            block_line.selectable = crate::scrollback::types::Selectable::Spans(
                                prefix_len..block_line.content.spans.len(),
                            );
                        }
                        block_line.content.spans.insert(
                            prefix_len,
                            Span::styled(
                                " ".repeat(code_padding(
                                    width.saturating_sub(active_prefix.width()),
                                )),
                                Style::default().bg(bg),
                            ),
                        );
                        shift_selection_metadata_for_prefix(&mut block_line, 1);
                        block_line = block_line.with_background(bg);
                    } else if let Some(bg) = line.style.bg {
                        block_line = block_line.with_background(bg);
                    }
                    out_lines.push(block_line);
                }

                if let Some(prev_bg) = active_code_bg {
                    out_lines.push(
                        BlockLine::separator(active_prefix.clone())
                            .with_background(prev_bg)
                            .with_joiner(Some(String::new())),
                    );
                }

                BlockOutput { lines: out_lines }
            }
        })
    }
}

// Shrink the margins first on narrow cards. Wrapping and painting must
// reserve the same columns, including any repeated quote rail.
fn code_padding(width: usize) -> usize {
    (width.saturating_sub(12) / 2).min(2)
}

/// Wrap markdown lines while reserving horizontal inner padding on code-block lines.
fn wrap_markdown_lines(
    lines: Vec<Line<'static>>,
    width: usize,
    pretty: bool,
) -> (Vec<Line<'static>>, Vec<Option<String>>) {
    if !pretty {
        return word_wrap_lines_with_joiners(lines, width);
    }
    let mut wrapped_lines = Vec::with_capacity(lines.len());
    let mut wrapped_joiners = Vec::with_capacity(lines.len());
    let theme = crate::theme::Theme::current();
    let strip = QuoteBarStrip::new(true);
    for mut line in lines {
        let (rows, joins) = if line.style.bg.is_some() {
            let (count, prefix) = strip.code_prefix(&mut line);
            let pad = code_padding(width.saturating_sub(prefix.width()));
            let mut opts = RtOptions::new(width.saturating_sub(pad * 2).max(1));
            if count > 0 && line.width() > width.saturating_sub(pad * 2) {
                let first = Line::from(line.spans.drain(..count).collect::<Vec<_>>());
                opts = opts.initial_indent(first).subsequent_indent(prefix);
            }
            wrap_code_line_with_joiners(&line, opts)
        } else {
            let mut opts = RtOptions::new(width);
            if line.width() > width
                && let Some((count, prefix)) = list_wrap_prefix(&line, &theme)
                && prefix.width().saturating_add(2) <= width
            {
                // Wrap the body at its actual width so an unbroken first word
                // cannot push all text off the marker row.
                let first = Line::from(line.spans.drain(..count).collect::<Vec<_>>());
                opts = opts.initial_indent(first).subsequent_indent(prefix);
            }
            word_wrap_line_with_joiners(&line, opts)
        };
        wrapped_lines.extend(rows.iter().map(crate::render::line_utils::line_to_static));
        wrapped_joiners.extend(joins);
    }
    (wrapped_lines, wrapped_joiners)
}

/// Only match isolated marker spans emitted by the pretty renderer. Raw
/// punctuation and code must not acquire a hanging indent.
fn list_wrap_prefix(
    line: &Line<'static>,
    theme: &crate::theme::Theme,
) -> Option<(usize, Line<'static>)> {
    let mut prefix = Line::default();
    // A list may itself contain quotes and further lists. Keep every rail
    // in its column but paint markers and task boxes only on the first row.
    for span in &line.spans {
        if span.content.trim_matches(' ').is_empty()
            || span.content == "│"
                && span
                    .style
                    .add_modifier
                    .contains(ratatui::style::Modifier::DIM)
        {
            prefix.spans.push(span.clone());
        } else if super::quote_bar::is_list_marker(span, theme.md_bullet)
            || (matches!(span.content.as_ref(), "[x]" | "[X]" | "[ ]")
                && (span.style.fg == Some(theme.md_task_checked)
                    || span.style.fg == Some(theme.md_task_unchecked)))
        {
            prefix
                .spans
                .push(Span::styled(" ".repeat(span.width()), span.style));
        } else {
            break;
        }
    }
    (!prefix.spans.is_empty() && prefix.spans.len() < line.spans.len())
        .then_some((prefix.spans.len(), prefix))
}

/// The wrapper consumes source spaces into the joiner. Any leading
/// space-only spans on a continuation are visual padding, including
/// the list indent after a repeated quote rail.
pub(super) fn wrapped_selection(
    line: &mut Line<'static>,
    strip: &QuoteBarStrip,
    continuation: bool,
) -> (crate::scrollback::types::Selectable, usize) {
    use crate::scrollback::types::Selectable;
    let selectable = strip.selectable(line);
    if continuation {
        let mut width = 0;
        for (i, span) in line.spans.iter().enumerate() {
            if span.content == "│"
                && span
                    .style
                    .add_modifier
                    .contains(ratatui::style::Modifier::DIM)
            {
                width += 1;
            } else if span.content.trim_matches(' ').is_empty() {
                width += span.width();
            } else {
                if width > 0 {
                    return (Selectable::Spans(i..line.spans.len()), width);
                }
                break;
            }
        }
    }
    (selectable, compute_subsequent_indent_width(line))
}

/// Compute the display width of the `subsequent_indent` prefix on a wrapped continuation line. This width is NOT
/// part of the logical pre-wrap content, so hyperlink column mapping must exclude it. Returns 0 for lines without
/// recognizable indent prefixes.
pub(super) fn compute_subsequent_indent_width(line: &Line<'_>) -> usize {
    use unicode_width::UnicodeWidthStr;

    // Flatten the line's spans into plain text
    let flat: String = line.spans.iter().map(|s| s.content.as_ref()).collect();

    // Blockquote/list lines start with one or more "│ " (U+2502 + space) prefixes
    let mut width = 0;
    let mut chars = flat.chars();
    while let Some('\u{2502}') = chars.next() {
        if chars.next() == Some(' ') {
            width += UnicodeWidthStr::width("\u{2502} ");
        } else {
            break;
        }
    }
    width
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::scrollback::types::Selectable;

    #[test]
    fn cache_hit_on_same_width() {
        let md = MarkdownContent::new("Hello world, this is a test line");
        let out1 = md.output(80);
        let out2 = md.output(80);
        assert_eq!(out1.lines.len(), out2.lines.len());
        // Verify cache was actually used (generation matches).
        let state = md.state.borrow();
        assert_eq!(state.cache_generation, 1);
        assert_eq!(state.cache_width, 80);
    }

    #[test]
    fn cache_invalidated_on_width_change() {
        let md = MarkdownContent::new("short");
        let out_wide = md.output(80);
        let out_narrow = md.output(5);
        // Different widths may produce different line counts.
        // At minimum, verify we didn't panic and cache updated.
        let state = md.state.borrow();
        assert_eq!(state.cache_width, 5);
        assert!(!out_wide.lines.is_empty());
        assert!(!out_narrow.lines.is_empty());
    }

    #[test]
    fn cache_invalidated_on_push_chunk() {
        let mut md = MarkdownContent::streaming();
        md.push_chunk("Hello");
        let out1 = md.output(80);
        md.push_chunk(" world");
        let out2 = md.output(80);
        // Content changed, so the output differs
        let text1: String = out1.lines.iter().map(|l| l.content.to_string()).collect();
        let text2: String = out2.lines.iter().map(|l| l.content.to_string()).collect();
        assert_ne!(text1, text2);
    }

    #[test]
    fn with_wrapped_lines_provides_access() {
        // Use CommonMark hard breaks (two trailing spaces + \n) so the three logical lines render as three visual lines
        // Bare `\n` between text lines is a soft break and collapses to a space
        let md = MarkdownContent::new("Line one  \nLine two  \nLine three");
        md.with_wrapped_lines(80, |wrapped| {
            assert_eq!(wrapped.lines.len(), 3);
            assert_eq!(wrapped.joiners.len(), 3);
        });
    }

    /// End-to-end regression for the table "ghost cell" bug.
    /// A table with emoji-presentation glyphs (`⚠\u{FE0F}`, `✅`, `✗`) and an em-dash must render every row at exactly the content width.
    #[test]
    fn table_rows_fill_content_width_with_emoji() {
        use unicode_width::UnicodeWidthStr;

        let md = "| Status | Note |\n|---|---|\n| \u{26A0}\u{FE0F} warn | em \u{2014} dash |\n| \u{2705} ok | \u{2717} no |\n";
        let width = 48;
        let md_content = MarkdownContent::new(md);
        let out = md_content.output(width);

        assert!(out.lines.len() >= 6, "table should produce border + rows");
        for (i, line) in out.lines.iter().enumerate() {
            let text: String = line
                .content
                .spans
                .iter()
                .map(|s| s.content.as_ref())
                .collect();
            assert_eq!(
                text.width(),
                width,
                "table line {i} must fill the content width, got {:?}",
                text
            );
        }
    }

    /// In-cell reflow regression: a six-column table of unbreakable tokens at width 30 must keep its right border on every line.
    /// A table that overflows the budget gets hard-clipped by the wrap layer, which eats the right `│`.
    #[test]
    fn test_six_col_table_output_30_keeps_right_border() {
        use unicode_width::UnicodeWidthStr;

        let md = "| Alpha | Bravo | Ident | DeptName | RoleName | Amount |\n\
                  |---|---|---|---|---|---|\n\
                  | LongalphaToken | TokenTwo | ID-AA1001 | EngineeringOps | ManagerRole | $145,000 |\n";
        let width = 30;
        let out = MarkdownContent::new(md).output(width);

        assert!(out.lines.len() >= 5, "table should produce borders + rows");
        for (i, line) in out.lines.iter().enumerate() {
            let text: String = line
                .content
                .spans
                .iter()
                .map(|s| s.content.as_ref())
                .collect();
            assert_eq!(
                text.width(),
                width,
                "table line {i} must fill the content width, got {text:?}"
            );
            let right_edge = text.trim_end().chars().last();
            assert!(
                matches!(right_edge, Some('│' | '┐' | '┘' | '┤')),
                "table line {i} lost its right border: {text:?}"
            );
        }
    }

    #[test]
    fn empty_content_returns_placeholder() {
        let md = MarkdownContent::streaming();
        let out = md.output(80);
        assert_eq!(out.lines.len(), 1);
    }

    #[test]
    fn raw_mode_invalidates_cache() {
        let mut md = MarkdownContent::new("**bold** text");
        let _out1 = md.output(80);
        let gen_before = md.generation;
        md.set_raw_mode(true);
        assert_eq!(md.generation, gen_before + 1);
        md.set_raw_mode(true);
        assert_eq!(md.generation, gen_before + 1);
    }

    #[test]
    fn markdown_body_lines_share_one_selection_range() {
        let md = MarkdownContent::new("hello world this should wrap across lines");
        let out = md.output(10);
        assert!(out.lines.len() > 1);
        assert!(
            out.lines
                .iter()
                .all(|line| line.selection_range == Some(MARKDOWN_BODY_RANGE))
        );
    }

    #[test]
    fn markdown_output_keeps_joiners_for_wrapped_lines() {
        let md = MarkdownContent::new("hello world this should wrap across lines");
        let out = md.output(10);
        assert!(out.lines.len() > 1);
        assert_eq!(out.lines.first().map(|l| l.joiner.as_ref()), Some(None));
        assert!(out.lines.iter().skip(1).any(|line| line.joiner.is_some()));
    }

    #[test]
    fn markdown_body_lines_remain_selectable() {
        let md = MarkdownContent::new("hello");
        let out = md.output(80);
        assert!(matches!(
            out.lines.first().map(|l| &l.selectable),
            Some(&Selectable::All)
        ));
    }

    /// Verify that incremental wrapping during streaming produces the same output as creating a fresh MarkdownContent with the full text.
    #[test]
    fn incremental_wrap_matches_full_wrap() {
        let width = 40;

        // Build content incrementally (simulating streaming)
        let mut streaming = MarkdownContent::streaming();
        let chunks = [
            "Hello world, this is a fairly long line that should definitely wrap.\n\n",
            "Second paragraph with more text to wrap around the edges.\n\n",
            "- bullet one\n",
            "- bullet two with extra words to cause wrapping\n",
            "- bullet three\n",
        ];
        for chunk in &chunks {
            streaming.push_chunk(chunk);
            // Call output() between chunks to exercise incremental path
            let _ = streaming.output(width);
        }
        let incremental_output = streaming.output(width);

        // Build the same content in one shot
        let full_text: String = chunks.iter().copied().collect();
        let full = MarkdownContent::new(&full_text);
        let full_output = full.output(width);

        // Compare line-by-line text content
        let incremental_text: Vec<String> = incremental_output
            .lines
            .iter()
            .map(|l| l.content.to_string())
            .collect();
        let full_text_lines: Vec<String> = full_output
            .lines
            .iter()
            .map(|l| l.content.to_string())
            .collect();

        assert_eq!(
            incremental_text.len(),
            full_text_lines.len(),
            "Line count mismatch: incremental={}, full={}",
            incremental_text.len(),
            full_text_lines.len(),
        );
        for (i, (inc, full)) in incremental_text
            .iter()
            .zip(full_text_lines.iter())
            .enumerate()
        {
            assert_eq!(inc, full, "Line {i} mismatch");
        }
    }

    /// Verify that the frozen wrap cache is actually being used (not just re-wrapping everything each time).
    #[test]
    fn frozen_cache_is_reused() {
        let width = 40;
        let mut md = MarkdownContent::streaming();

        // Push enough content to establish frozen lines
        md.push_chunk("First paragraph of text.\n\nSecond paragraph.\n\n");
        let _ = md.output(width);

        let state = md.state.borrow();
        let frozen_count_after_first = state.frozen_wrapped_count;
        drop(state);

        // Push more content
        md.push_chunk("Third paragraph.\n\n");
        let _ = md.output(width);

        let state = md.state.borrow();
        assert!(
            state.frozen_wrapped_count >= frozen_count_after_first,
            "Frozen count should grow monotonically: before={}, after={}",
            frozen_count_after_first,
            state.frozen_wrapped_count,
        );
    }

    #[test]
    fn code_blocks_add_inner_padding_without_polluting_copy_or_prewrap_indices() {
        use crate::scrollback::types::{derive_selection_text, prewrap_index_per_row};

        // Ensure a dark theme with concrete code background is active during the test.
        let prev = crate::theme::cache::current_kind();
        crate::theme::cache::set(crate::theme::ThemeKind::AsterNight);
        let md = MarkdownContent::new(
            "Intro\n\n```rust\nlet x = 1;\n```\n\nAfter [link](https://example.com)",
        );
        let out = md.output(60);
        crate::theme::cache::set(prev);

        let bg_rows: Vec<(usize, &BlockLine)> = out
            .lines
            .iter()
            .enumerate()
            .filter(|(_, l)| l.background.is_some())
            .collect();
        // Top padding + code line + bottom padding
        assert_eq!(
            bg_rows.len(),
            3,
            "code card should have top and bottom padding: {bg_rows:?}"
        );
        assert!(bg_rows[0].1.content.to_string().is_empty());
        assert_eq!(bg_rows[0].1.selectable, Selectable::None);
        assert!(
            bg_rows[1].1.content.to_string().starts_with("  "),
            "code line should have 2-space left inner padding: {:?}",
            bg_rows[1].1.content.to_string()
        );
        assert_eq!(
            derive_selection_text(bg_rows[1].1),
            "let x = 1;",
            "selection copy must exclude left code-card padding"
        );
        assert!(bg_rows[2].1.content.to_string().is_empty());
        assert_eq!(bg_rows[2].1.selectable, Selectable::None);

        // Pre-wrap index of trailing paragraph must match pre_wrap_lines index exactly.
        let prewrap = prewrap_index_per_row(&out.lines);
        let after_row = out
            .lines
            .iter()
            .position(|l| l.content.to_string().contains("After"))
            .expect("trailing line present");
        let expected_prewrap = md
            .pre_wrap_lines()
            .iter()
            .position(|l| l.to_string().contains("After"))
            .expect("pre-wrap trailing line present");
        assert_eq!(prewrap[after_row], expected_prewrap);
    }
}

#[cfg(test)]
#[path = "markdown_indent_tests.rs"]
mod markdown_indent_tests;
