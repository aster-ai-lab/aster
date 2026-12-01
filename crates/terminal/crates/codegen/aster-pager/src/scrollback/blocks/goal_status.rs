//! Goal status card. The harness sends one newline-joined status string. Markdown would collapse those newlines, so this block lays the product's own lines out as a title, a progress sentence, notes, and a next-step body.

use ratatui::style::{Modifier, Style};
use ratatui::text::{Line, Span};
use unicode_width::UnicodeWidthChar;
use unicode_width::UnicodeWidthStr;

use crate::scrollback::block::BlockContent;
use crate::scrollback::types::{AccentStyle, BlockContext, BlockLine, BlockOutput, DisplayMode};
use crate::theme::Theme;

/// Closed headings `bound_status` emits. Matching is exact so a longer sentence is not treated as a title.
const HEADINGS: &[&str] = &[
    "目标进行中",
    "目标尚未完成",
    "目标等待中",
    "目标已暂停",
    "目标已完成",
    "目标已取消",
    "Goal in progress.",
    "Goal not complete yet.",
    "Goal waiting for a result.",
    "Goal paused.",
    "Goal complete.",
    "Goal cancelled.",
];

#[derive(Debug, Clone)]
pub struct GoalStatusBlock {
    text: String,
}

struct StatusParts {
    notes_before: Vec<String>,
    title: String,
    progress: Option<String>,
    notes: Vec<String>,
    next_label: Option<&'static str>,
    next_body: String,
    criteria_header: Option<String>,
    criteria_items: Vec<String>,
}

impl GoalStatusBlock {
    pub fn new(text: impl Into<String>) -> Self {
        Self { text: text.into() }
    }

    pub fn text(&self) -> &str {
        &self.text
    }

    fn parts(&self) -> StatusParts {
        parse_status(&self.text)
    }
}

impl BlockContent for GoalStatusBlock {
    fn output(&self, ctx: &BlockContext) -> BlockOutput {
        let theme = Theme::current();
        let title_style = theme.fg(theme.accent_plan).add_modifier(Modifier::BOLD);
        let muted = theme.muted();
        let body_style = theme.fg(theme.md_text);
        // No bullet is drawn, so the card uses the full row. `content_width` would reserve a tool bullet that is not there.
        let width = ctx.width as usize;
        let summary = matches!(ctx.mode, DisplayMode::Collapsed | DisplayMode::Truncated);
        let parts = self.parts();

        let mut lines = Vec::new();
        if summary {
            push_plain(&mut lines, &parts.title, width, title_style);
            if let Some(progress) = &parts.progress {
                push_plain(&mut lines, progress, width, muted);
            }
        } else if ctx.raw {
            push_raw(&mut lines, &self.text, width, body_style);
        } else {
            push_card(&mut lines, &parts, width, title_style, muted, body_style);
        }
        if lines.is_empty() {
            lines.push(styled_line(String::new(), body_style));
        }
        BlockOutput {
            lines: fit_max_lines(lines, ctx.max_lines),
        }
    }

    fn accent(&self, _ctx: &BlockContext) -> Option<AccentStyle> {
        Some(AccentStyle::static_color(Theme::current().accent_plan))
    }

    fn has_raw_mode(&self) -> bool {
        true
    }

    fn is_foldable(&self) -> bool {
        let parts = self.parts();
        !parts.notes_before.is_empty()
            || !parts.notes.is_empty()
            || parts.next_label.is_some()
            || parts.criteria_header.is_some()
    }
}

fn push_card(
    lines: &mut Vec<BlockLine>,
    parts: &StatusParts,
    width: usize,
    title_style: Style,
    muted: Style,
    body_style: Style,
) {
    for note in &parts.notes_before {
        push_plain(lines, note, width, muted);
    }
    if !parts.notes_before.is_empty() {
        lines.push(blank_line());
    }
    push_plain(lines, &parts.title, width, title_style);
    if let Some(progress) = &parts.progress {
        push_plain(lines, progress, width, muted);
    }
    for note in &parts.notes {
        push_plain(lines, note, width, muted);
    }
    if let Some(label) = parts.next_label {
        lines.push(blank_line());
        push_plain(lines, label, width, muted);
        push_body(lines, &parts.next_body, width, body_style);
    }
    if let Some(header) = &parts.criteria_header {
        if parts.next_label.is_some() {
            lines.push(blank_line());
        }
        push_plain(lines, header, width, muted);
        for item in &parts.criteria_items {
            push_body(lines, item, width, body_style);
        }
    }
}

fn parse_status(text: &str) -> StatusParts {
    let heading_seen = text.lines().any(|line| is_heading(line.trim()));
    let mut notes_before = Vec::new();
    let mut title = String::new();
    let mut title_taken = false;
    let mut progress = None;
    let mut notes = Vec::new();
    let mut next_label = None;
    let mut next_body = Vec::new();
    let mut taking_next = false;
    let mut criteria_header = None;
    let mut criteria_items = Vec::new();
    let mut taking_criteria = false;

    for raw in text.lines() {
        let line = raw.trim();
        if line.is_empty() {
            continue;
        }
        if !title_taken {
            if heading_seen && !is_heading(line) {
                notes_before.push(line.to_string());
            } else {
                title = line.to_string();
                title_taken = true;
            }
            continue;
        }
        if taking_criteria {
            criteria_items.push(line.to_string());
            continue;
        }
        if taking_next {
            if is_criteria_header(line) {
                criteria_header = Some(line.to_string());
                taking_next = false;
                taking_criteria = true;
            } else {
                next_body.push(line.to_string());
            }
            continue;
        }
        if progress.is_none() && is_progress(line) {
            progress = Some(line.to_string());
            continue;
        }
        if is_criteria_header(line) {
            criteria_header = Some(line.to_string());
            taking_criteria = true;
            continue;
        }
        if next_label.is_none()
            && let Some((label, body)) = next_section(line)
        {
            next_label = Some(label);
            if !body.is_empty() {
                next_body.push(body.to_string());
            }
            taking_next = true;
            continue;
        }
        notes.push(line.to_string());
    }

    StatusParts {
        notes_before,
        title,
        progress,
        notes,
        next_label,
        next_body: next_body.join("\n"),
        criteria_header,
        criteria_items,
    }
}

fn is_heading(line: &str) -> bool {
    HEADINGS.contains(&line)
}

fn is_progress(line: &str) -> bool {
    is_zh_progress(line) || is_en_progress(line)
}

fn is_zh_progress(line: &str) -> bool {
    let Some(rest) = line.strip_prefix("已完成 ") else {
        return false;
    };
    let Some((nums, tail)) = rest.split_once(' ') else {
        return false;
    };
    if tail != "项。" {
        return false;
    }
    let Some((done, total)) = nums.split_once('/') else {
        return false;
    };
    ascii_digits(done) && ascii_digits(total)
}

fn is_en_progress(line: &str) -> bool {
    let Some(rest) = line.strip_prefix("Completed ") else {
        return false;
    };
    let Some((done, rest)) = rest.split_once(" of ") else {
        return false;
    };
    let Some((total, tail)) = rest.split_once(' ') else {
        return false;
    };
    tail == "steps." && ascii_digits(done) && ascii_digits(total)
}

fn ascii_digits(text: &str) -> bool {
    !text.is_empty() && text.bytes().all(|byte| byte.is_ascii_digit())
}

fn is_criteria_header(line: &str) -> bool {
    line == "仍需验证：" || line == "Still to verify:"
}

fn next_section(line: &str) -> Option<(&'static str, &str)> {
    if let Some(body) = line.strip_prefix("下一步：") {
        Some(("下一步", body))
    } else if let Some(body) = line.strip_prefix("Next: ") {
        Some(("Next", body))
    } else {
        None
    }
}

fn push_plain(lines: &mut Vec<BlockLine>, text: &str, width: usize, style: Style) {
    if width == 0 {
        lines.push(styled_line(text.to_string(), style));
        return;
    }
    let wrapped = wrap_words(text, width);
    if wrapped.is_empty() {
        lines.push(styled_line(text.to_string(), style));
        return;
    }
    for piece in wrapped {
        lines.push(styled_line(piece, style));
    }
}

fn push_body(lines: &mut Vec<BlockLine>, text: &str, width: usize, style: Style) {
    if text.is_empty() {
        return;
    }
    if width == 0 {
        lines.push(styled_line(text.to_string(), style));
        return;
    }
    let indent = if width <= 2 { 0 } else { 2 };
    let wrap_at = width - indent;
    let prefix = " ".repeat(indent);
    for source_line in text.split('\n') {
        for clause in split_clauses(source_line) {
            for piece in wrap_words(&clause, wrap_at) {
                let mut row = String::with_capacity(prefix.len() + piece.len());
                row.push_str(&prefix);
                row.push_str(&piece);
                lines.push(styled_line(row, style));
            }
        }
    }
}

fn push_raw(lines: &mut Vec<BlockLine>, text: &str, width: usize, style: Style) {
    if text.is_empty() {
        lines.push(styled_line(String::new(), style));
        return;
    }
    for source_line in text.split('\n') {
        push_plain(lines, source_line, width, style);
    }
}

/// Keep `；` and `。` on the clause they close. Edge whitespace is the separator between clauses.
fn split_clauses(text: &str) -> Vec<String> {
    let mut clauses = Vec::new();
    let mut buf = String::new();
    for ch in text.chars() {
        buf.push(ch);
        if ch == '；' || ch == '。' {
            let trimmed = buf.trim();
            if !trimmed.is_empty() {
                clauses.push(trimmed.to_string());
            }
            buf.clear();
        }
    }
    let trimmed = buf.trim();
    if !trimmed.is_empty() {
        clauses.push(trimmed.to_string());
    }
    clauses
}

fn wrap_words(text: &str, width: usize) -> Vec<String> {
    if text.is_empty() {
        return Vec::new();
    }
    if width == 0 {
        return vec![text.to_string()];
    }
    let mut lines = Vec::new();
    let mut current = String::new();
    let mut current_width = 0usize;
    for piece in text.split_inclusive(' ') {
        let piece_width = UnicodeWidthStr::width(piece);
        if piece_width > width {
            if !current.is_empty() {
                lines.push(std::mem::take(&mut current));
                current_width = 0;
            }
            push_hard(&mut lines, piece, width);
            continue;
        }
        if current_width + piece_width > width && !current.is_empty() {
            lines.push(std::mem::take(&mut current));
            current_width = 0;
        }
        current.push_str(piece);
        current_width += piece_width;
    }
    if !current.is_empty() {
        lines.push(current);
    }
    lines
}

fn push_hard(lines: &mut Vec<String>, piece: &str, width: usize) {
    if width == 0 {
        lines.push(piece.to_string());
        return;
    }
    let mut buf = String::new();
    let mut used = 0usize;
    for ch in piece.chars() {
        let ch_width = UnicodeWidthChar::width(ch).unwrap_or(0);
        if ch_width > width {
            if !buf.is_empty() {
                lines.push(std::mem::take(&mut buf));
                used = 0;
            }
            lines.push(ch.to_string());
            continue;
        }
        if used + ch_width > width && !buf.is_empty() {
            lines.push(std::mem::take(&mut buf));
            used = 0;
        }
        buf.push(ch);
        used += ch_width;
    }
    if !buf.is_empty() {
        lines.push(buf);
    }
}

fn styled_line(text: String, style: Style) -> BlockLine {
    BlockLine::styled(Line::from(Span::styled(text, style))).with_selection_range(Some(0))
}

fn blank_line() -> BlockLine {
    styled_line(String::new(), Style::default())
}

fn fit_max_lines(mut lines: Vec<BlockLine>, max_lines: Option<u16>) -> Vec<BlockLine> {
    let Some(max) = max_lines else {
        return lines;
    };
    let max = max as usize;
    if max == 0 || lines.len() <= max {
        return lines;
    }
    lines.truncate(max);
    if let Some(last) = lines.last_mut() {
        last.content
            .spans
            .push(Span::styled(" …".to_string(), Style::default()));
    }
    lines
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::scrollback::types::line_plain_text;

    fn context(mode: DisplayMode, width: u16) -> BlockContext {
        BlockContext {
            width,
            mode,
            is_running: false,
            raw: false,
            max_lines: None,
            appearance: Default::default(),
            is_selected: false,
            cwd: None,
        }
    }

    fn rendered(block: &GoalStatusBlock, mode: DisplayMode, width: u16) -> Vec<String> {
        block
            .output(&context(mode, width))
            .lines
            .iter()
            .map(|line| line_plain_text(&line.content))
            .collect()
    }

    fn screenshot_status() -> String {
        [
            "目标进行中",
            "已完成 0/5 项。",
            "下一步：在仓库根目录重新拉取开放 Issue。对照分组（CLI：#359 #344 #343；待 Desktop 开放：#311 #357；待 0.2.3 复验：#358 #356；非待关闭：#340 #339），形成当前全集清单。",
        ]
        .join("\n")
    }

    #[test]
    fn chinese_status_keeps_the_progress_sentence_and_splits_groups() {
        let block = GoalStatusBlock::new(screenshot_status());
        let lines = rendered(&block, DisplayMode::Expanded, 72);
        assert_eq!(lines.first().map(String::as_str), Some("目标进行中"));
        assert!(lines.first().is_some_and(|line| !line.contains("下一步")));
        assert!(lines.iter().any(|line| line == "已完成 0/5 项。"));
        assert!(lines.iter().any(|line| line == "下一步"));
        let issue_line = lines
            .iter()
            .find(|line| line.contains("#359"))
            .expect("issue line");
        assert!(!issue_line.contains("待 Desktop"));
        assert!(issue_line.contains('；'));
        let joined = lines.join("\n");
        for group in ["#359 #344 #343", "#311 #357", "#358 #356", "#340 #339"] {
            assert!(joined.contains(group), "{joined}");
        }
    }

    #[test]
    fn collapsed_status_shows_only_title_and_progress() {
        let lines = rendered(
            &GoalStatusBlock::new(screenshot_status()),
            DisplayMode::Collapsed,
            72,
        );
        assert_eq!(
            lines,
            vec!["目标进行中".to_string(), "已完成 0/5 项。".to_string()]
        );
    }

    #[test]
    fn english_status_puts_the_next_step_on_its_own_row() {
        let text = "Goal in progress.\nCompleted 0 of 1 steps.\nNext: Complete the explicit task";
        let lines = rendered(&GoalStatusBlock::new(text), DisplayMode::Expanded, 72);
        assert_eq!(lines.first().map(String::as_str), Some("Goal in progress."));
        assert!(lines.iter().any(|line| line == "Completed 0 of 1 steps."));
        assert!(lines.iter().any(|line| line == "Next"));
        assert!(
            lines
                .iter()
                .any(|line| line == "  Complete the explicit task")
        );
    }

    #[test]
    fn a_run_note_precedes_the_heading() {
        let text = "本次执行未完成。\n\n目标进行中\n已完成 0/1 项。";
        let lines = rendered(&GoalStatusBlock::new(text), DisplayMode::Expanded, 72);
        assert_eq!(lines.first().map(String::as_str), Some("本次执行未完成。"));
        assert_eq!(lines.get(1).map(String::as_str), Some(""));
        assert_eq!(lines.get(2).map(String::as_str), Some("目标进行中"));
    }

    #[test]
    fn criteria_follow_the_next_step() {
        let text =
            "目标尚未完成\n已完成 0/1 项。\n下一步：Do the work。\n仍需验证：\n- check the result";
        let lines = rendered(&GoalStatusBlock::new(text), DisplayMode::Expanded, 72);
        let next = lines.iter().position(|line| line == "下一步").unwrap();
        let header = lines.iter().position(|line| line == "仍需验证：").unwrap();
        assert!(header > next);
        assert_eq!(
            lines.get(header.saturating_sub(1)).map(String::as_str),
            Some("")
        );
        assert!(lines.iter().any(|line| line == "  Do the work。"));
        assert!(lines.iter().any(|line| line == "  - check the result"));
    }

    #[test]
    fn paused_status_keeps_the_resume_note() {
        let text = "目标已暂停\n已完成 0/1 项。\n发送 /goal resume 可继续执行。";
        let lines = rendered(&GoalStatusBlock::new(text), DisplayMode::Expanded, 72);
        assert_eq!(lines.first().map(String::as_str), Some("目标已暂停"));
        assert!(lines.iter().any(|line| line == "已完成 0/1 项。"));
        assert!(lines.iter().any(|line| line.contains("/goal resume")));
    }

    #[test]
    fn raw_mode_keeps_the_source_line_intact() {
        let mut ctx = context(DisplayMode::Expanded, 72);
        ctx.raw = true;
        let lines: Vec<String> = GoalStatusBlock::new(screenshot_status())
            .output(&ctx)
            .lines
            .iter()
            .map(|line| line_plain_text(&line.content))
            .collect();
        assert!(lines.iter().any(|line| line.starts_with("下一步：")));
        assert!(!lines.iter().any(|line| line == "下一步"));
    }

    #[test]
    fn zero_width_returns() {
        let _ = rendered(
            &GoalStatusBlock::new(screenshot_status()),
            DisplayMode::Expanded,
            0,
        );
    }

    #[test]
    fn a_token_wider_than_the_row_is_split() {
        let text = "目标进行中\n下一步：#1234567890";
        let lines = rendered(&GoalStatusBlock::new(text), DisplayMode::Expanded, 8);
        let flat: String = lines
            .iter()
            .flat_map(|line| line.chars())
            .filter(|ch| !ch.is_whitespace())
            .collect();
        assert!(flat.contains("#1234567890"), "{flat}");
        let pieces = lines
            .iter()
            .filter(|line| line.contains('#') || line.contains("67890"))
            .count();
        assert!(pieces >= 2, "{lines:?}");
    }

    #[test]
    fn copy_and_export_keep_the_source() {
        let source = screenshot_status();
        let block = crate::scrollback::block::RenderBlock::goal_status(source.clone());
        assert!(block.supports_copy());
        assert_eq!(block.copy_text(false).as_deref(), Some(source.as_str()));
        assert!(block.searchable_text().unwrap().contains("#359"));
        let exported = crate::scrollback::export::render_blocks_to_markdown([&block]);
        assert!(exported.contains("## Goal\n\n"));
        assert!(exported.contains("#340 #339"));
    }
}
