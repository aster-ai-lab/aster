//! Goal status card. The harness sends one newline-joined status string. Markdown would collapse those newlines, so this block lays the product's own lines out as a title, a progress sentence, notes, and a next-step body.

use ratatui::style::{Modifier, Style};
use ratatui::text::{Line, Span};
use unicode_width::UnicodeWidthChar;
use unicode_width::UnicodeWidthStr;

use crate::scrollback::block::BlockContent;
use crate::scrollback::types::{AccentStyle, BlockContext, BlockLine, BlockOutput, DisplayMode};
use crate::theme::Theme;

/// Execution status of one step in a Goal TodoList card.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum GoalStepStatus {
    Pending,
    InProgress,
    Completed,
    Failed,
    Cancelled,
}

impl GoalStepStatus {
    pub fn parse(value: &str) -> Option<Self> {
        match value {
            "pending" => Some(Self::Pending),
            "in_progress" => Some(Self::InProgress),
            "completed" => Some(Self::Completed),
            "failed" => Some(Self::Failed),
            "cancelled" | "canceled" | "skipped" => Some(Self::Cancelled),
            _ => None,
        }
    }
}

/// One structured step row projected from `asterGoalSteps`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct GoalTodoStep {
    pub label: String,
    pub status: GoalStepStatus,
}

#[derive(Debug, Clone)]
pub struct GoalStatusBlock {
    text: String,
    steps: Vec<GoalTodoStep>,
    summary_only: bool,
}

struct StatusParts {
    notes_before: Vec<String>,
    title: String,
    progress: Option<String>,
    notes: Vec<String>,
    next_label: Option<&'static str>,
    next_body: String,
    criteria_header: Option<&'static str>,
    criteria_items: Vec<String>,
}

impl GoalStatusBlock {
    pub fn new(text: impl Into<String>) -> Self {
        Self::with_steps(text, Vec::new())
    }

    pub fn with_steps(text: impl Into<String>, steps: Vec<GoalTodoStep>) -> Self {
        Self {
            text: text.into(),
            steps,
            summary_only: false,
        }
    }

    pub(crate) fn summary(text: impl Into<String>, steps: Vec<GoalTodoStep>) -> Self {
        Self {
            text: text.into(),
            steps,
            summary_only: true,
        }
    }

    pub fn text(&self) -> &str {
        &self.text
    }

    pub fn steps(&self) -> &[GoalTodoStep] {
        &self.steps
    }

    pub fn searchable_text(&self) -> String {
        if self.steps.is_empty() {
            return self.text.clone();
        }
        let mut out = self.text.clone();
        for step in &self.steps {
            if !step.label.is_empty() {
                out.push('\n');
                out.push_str(&step.label);
            }
        }
        out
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
        let mut parts = self.parts();
        if self.summary_only {
            parts.next_label = None;
        }

        let mut lines = Vec::new();
        if summary {
            push_plain(&mut lines, &parts.title, width, title_style);
            // A folded card may be the only visible explanation of why the loop stopped.
            for note in parts.notes.iter().chain(&parts.notes_before) {
                push_plain(&mut lines, note, width, body_style);
            }
            if let Some(progress) = &parts.progress {
                push_plain(&mut lines, progress, width, muted);
            }
            if !self.summary_only
                && let Some(active) = self
                    .steps
                    .iter()
                    .find(|step| step.status == GoalStepStatus::InProgress)
            {
                push_todo_step(&mut lines, active, width, &theme);
            }
        } else if ctx.raw {
            push_raw(&mut lines, &self.text, width, body_style);
        } else if !self.summary_only && !self.steps.is_empty() {
            push_checklist_card(
                &mut lines,
                &parts,
                &self.steps,
                width,
                title_style,
                muted,
                body_style,
                &theme,
            );
        } else {
            push_card(&mut lines, &parts, width, title_style, muted, body_style);
        }
        if lines.is_empty() {
            lines.push(styled_line(String::new(), body_style));
        }
        BlockOutput {
            lines: fit_max_lines(lines, ctx.max_lines, width),
        }
    }

    fn accent(&self, _ctx: &BlockContext) -> Option<AccentStyle> {
        Some(AccentStyle::static_color(Theme::current().accent_plan))
    }

    fn has_raw_mode(&self) -> bool {
        true
    }

    fn is_foldable(&self) -> bool {
        if !self.summary_only && !self.steps.is_empty() {
            return true;
        }
        let parts = self.parts();
        !parts.notes_before.is_empty()
            || !parts.notes.is_empty()
            || (!self.summary_only && parts.next_label.is_some())
            || parts.criteria_header.is_some()
    }
}

#[allow(clippy::too_many_arguments)]
fn push_checklist_card(
    lines: &mut Vec<BlockLine>,
    parts: &StatusParts,
    steps: &[GoalTodoStep],
    width: usize,
    title_style: Style,
    muted: Style,
    body_style: Style,
    theme: &Theme,
) {
    for note in &parts.notes_before {
        push_plain(lines, note, width, muted);
    }
    if !parts.notes_before.is_empty() {
        lines.push(blank_line());
    }
    push_plain(lines, &parts.title, width, title_style);
    if let Some(progress) = &parts.progress {
        push_progress_with_bar(lines, progress, steps, width, muted, theme);
    }
    for note in &parts.notes {
        push_plain(lines, note, width, muted);
    }
    lines.push(blank_line());
    for step in steps {
        push_todo_step(lines, step, width, theme);
    }
    if let Some(header) = parts.criteria_header {
        lines.push(blank_line());
        push_plain(lines, header, width, muted);
        for item in &parts.criteria_items {
            push_body(lines, item, width, body_style);
        }
    }
}

fn push_progress_with_bar(
    lines: &mut Vec<BlockLine>,
    progress: &str,
    steps: &[GoalTodoStep],
    width: usize,
    muted: Style,
    theme: &Theme,
) {
    let total = steps.len();
    if total == 0 {
        push_plain(lines, progress, width, muted);
        return;
    }
    let done = steps
        .iter()
        .filter(|step| step.status == GoalStepStatus::Completed)
        .count();
    let bar_width: usize = 10;
    let pct = (done * 100) / total;
    let pct_text = format!(" {pct}%");
    let needed = UnicodeWidthStr::width(progress) + 2 + bar_width + pct_text.len();
    if width < needed {
        push_plain(lines, progress, width, muted);
        return;
    }
    let filled = (done * bar_width) / total;
    let empty = bar_width.saturating_sub(filled);
    let fill_color = if done == total {
        theme.accent_success
    } else {
        theme.accent_plan
    };
    let spans = vec![
        Span::styled(progress.to_string(), muted),
        Span::raw("  "),
        Span::styled("━".repeat(filled), Style::default().fg(fill_color)),
        Span::styled("─".repeat(empty), theme.dim()),
        Span::styled(pct_text, muted),
    ];
    lines.push(BlockLine::styled(Line::from(spans)).with_selection_range(Some(0)));
}

fn push_todo_step(lines: &mut Vec<BlockLine>, step: &GoalTodoStep, width: usize, theme: &Theme) {
    let (glyph, icon_style, text_style) = match step.status {
        GoalStepStatus::Completed => (
            crate::glyphs::check_mark(),
            Style::default().fg(theme.accent_success),
            theme.muted(),
        ),
        GoalStepStatus::InProgress => (
            "▶",
            Style::default()
                .fg(theme.warning)
                .add_modifier(Modifier::BOLD),
            theme.fg(theme.md_text).add_modifier(Modifier::BOLD),
        ),
        GoalStepStatus::Pending => ("□", theme.muted(), theme.fg(theme.md_text)),
        GoalStepStatus::Failed => (
            crate::glyphs::ballot_x(),
            Style::default().fg(theme.accent_error),
            Style::default().fg(theme.accent_error),
        ),
        GoalStepStatus::Cancelled => (
            crate::glyphs::ballot_x(),
            Style::default().fg(theme.accent_error),
            theme.muted().add_modifier(Modifier::CROSSED_OUT),
        ),
    };
    let prefix = format!("  {glyph} ");
    let prefix_width = UnicodeWidthStr::width(prefix.as_str());
    let content_width = if width == 0 {
        0
    } else {
        width.saturating_sub(prefix_width).max(1)
    };
    let wrapped = wrap_words(&step.label, content_width);
    let rows = if wrapped.is_empty() {
        vec![step.label.clone()]
    } else {
        wrapped
    };
    let continuation_indent = " ".repeat(prefix_width);
    for (idx, piece) in rows.into_iter().enumerate() {
        let line = if idx == 0 {
            Line::from(vec![
                Span::raw("  "),
                Span::styled(format!("{glyph} "), icon_style),
                Span::styled(piece, text_style),
            ])
        } else {
            Line::from(vec![
                Span::raw(continuation_indent.clone()),
                Span::styled(piece, text_style),
            ])
        };
        lines.push(BlockLine::styled(line).with_selection_range(Some(0)));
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
    if let Some(header) = parts.criteria_header {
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
    let heading_seen = text
        .lines()
        .any(|line| status_heading(line.trim()).is_some());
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
            let heading = status_heading(line);
            if heading_seen && heading.is_none() {
                notes_before.push(stock_note(line).to_string());
            } else {
                title = heading.unwrap_or(line).to_string();
                title_taken = true;
            }
            continue;
        }
        if taking_criteria {
            criteria_items.push(line.to_string());
            continue;
        }
        if taking_next {
            if let Some(header) = formatted_criteria_header(line) {
                criteria_header = Some(header);
                taking_next = false;
                taking_criteria = true;
            } else {
                next_body.push(line.to_string());
            }
            continue;
        }
        if progress.is_none()
            && let Some(formatted) = status_progress(line)
        {
            progress = Some(formatted);
            continue;
        }
        if let Some(header) = formatted_criteria_header(line) {
            criteria_header = Some(header);
            taking_criteria = true;
            continue;
        }
        if next_label.is_none()
            && let Some(body) = next_section(line)
        {
            next_label = Some("Next");
            if !body.is_empty() {
                next_body.push(body.to_string());
            }
            taking_next = true;
            continue;
        }
        notes.push(if heading_seen { stock_note(line) } else { line }.to_string());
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

/// Exact stock fields emitted by ACP's historical `bound_status` path. Raw mode uses the stored text.
fn status_heading(line: &str) -> Option<&'static str> {
    Some(match line {
        "目标进行中" | "Goal in progress." => "Goal in progress.",
        "目标尚未完成" | "Goal not complete yet." => "Goal not complete yet.",
        "目标等待中" | "Goal waiting for a result." => "Goal waiting for a result.",
        "目标已暂停" | "Goal paused." => "Goal paused.",
        "目标已完成" | "Goal complete." => "Goal complete.",
        "目标已取消" | "Goal cancelled." => "Goal cancelled.",
        _ => return None,
    })
}

fn stock_note(line: &str) -> &str {
    match line {
        "本次执行未完成。" => "The latest execution failed.",
        "本次执行已取消。" => "The latest execution was cancelled.",
        "正在验证本次结果。" => "Verifying the latest results.",
        "正在执行当前步骤。" => "The current step is running.",
        "请确认计划后继续。" => "Review and accept the plan to continue.",
        "需要先制定计划后才能继续。" => "A plan is needed before work can continue.",
        "可继续执行下一步。" => "Ready for the next step.",
        "等待所需结果后继续。" => "Waiting for a required result.",
        "需要你的输入后才能继续。" => "Your input is needed to continue.",
        "发送 /goal resume 可继续执行。" => "Use /goal resume to continue.",
        "已达到执行上限，自动执行已停止。" => {
            "The execution limit has been reached. Automatic work has stopped."
        }
        "需要核对执行记录后继续。" => {
            "Execution records need review before work can continue."
        }
        "目标已满足完成条件。" => "All completion criteria are satisfied.",
        _ => line,
    }
}

fn status_progress(line: &str) -> Option<String> {
    if is_en_progress(line) {
        return Some(line.to_string());
    }
    let (done, total) = line
        .strip_prefix("已完成 ")?
        .strip_suffix(" 项。")?
        .split_once('/')?;
    (ascii_digits(done) && ascii_digits(total))
        .then(|| format!("Completed {done} of {total} steps."))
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

fn formatted_criteria_header(line: &str) -> Option<&'static str> {
    matches!(line, "仍需验证：" | "Still to verify:").then_some("Still to verify:")
}

fn next_section(line: &str) -> Option<&str> {
    line.strip_prefix("下一步：")
        .or_else(|| line.strip_prefix("Next: "))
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

fn fit_max_lines(
    mut lines: Vec<BlockLine>,
    max_lines: Option<u16>,
    width: usize,
) -> Vec<BlockLine> {
    let Some(max) = max_lines else {
        return lines;
    };
    let max = max as usize;
    if lines.len() <= max {
        return lines;
    }
    lines.truncate(max);
    if let Some(last) = lines.last_mut() {
        last.content.spans.push(Span::raw(" …"));
        last.content =
            crate::render::line_utils::truncate_line(std::mem::take(&mut last.content), width);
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
    fn legacy_status_uses_english_chrome_and_preserves_its_next_step_groups() {
        let block = GoalStatusBlock::new(screenshot_status());
        let lines = rendered(&block, DisplayMode::Expanded, 72);
        assert_eq!(lines.first().map(String::as_str), Some("Goal in progress."));
        assert!(lines.iter().any(|line| line == "Completed 0 of 5 steps."));
        assert!(lines.iter().any(|line| line == "Next"));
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
            vec![
                "Goal in progress.".to_string(),
                "Completed 0 of 5 steps.".to_string()
            ]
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
        assert_eq!(
            lines.first().map(String::as_str),
            Some("The latest execution failed.")
        );
        assert_eq!(lines.get(1).map(String::as_str), Some(""));
        assert_eq!(lines.get(2).map(String::as_str), Some("Goal in progress."));
    }

    #[test]
    fn criteria_follow_the_next_step() {
        let text = "目标尚未完成\n已完成 0/1 项。\n下一步：Do the work。\n仍需验证：\n- 检查 notes/报告.docx";
        let lines = rendered(&GoalStatusBlock::new(text), DisplayMode::Expanded, 72);
        let next = lines.iter().position(|line| line == "Next").unwrap();
        let header = lines
            .iter()
            .position(|line| line == "Still to verify:")
            .unwrap();
        assert!(header > next);
        assert_eq!(
            lines.get(header.saturating_sub(1)).map(String::as_str),
            Some("")
        );
        assert!(lines.iter().any(|line| line == "  Do the work。"));
        assert!(lines.iter().any(|line| line == "  - 检查 notes/报告.docx"));
    }

    #[test]
    fn paused_status_keeps_the_resume_note() {
        let text = "目标已暂停\n已完成 0/1 项。\n发送 /goal resume 可继续执行。";
        let lines = rendered(&GoalStatusBlock::new(text), DisplayMode::Expanded, 72);
        assert_eq!(lines.first().map(String::as_str), Some("Goal paused."));
        assert!(lines.iter().any(|line| line == "Completed 0 of 1 steps."));
        assert!(
            lines
                .iter()
                .any(|line| line == "Use /goal resume to continue.")
        );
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
        assert!(exported.contains("目标进行中\n已完成 0/5 项。"));
        assert!(exported.contains("#340 #339"));
    }

    #[test]
    fn checklist_card_renders_all_steps_with_status_glyphs_and_progress_bar() {
        let steps = vec![
            GoalTodoStep {
                label: "保护未提交改动并刷新现状".into(),
                status: GoalStepStatus::Completed,
            },
            GoalTodoStep {
                label: "诊断根因并编写回归测试".into(),
                status: GoalStepStatus::InProgress,
            },
            GoalTodoStep {
                label: "实施修复并跑通测试".into(),
                status: GoalStepStatus::Pending,
            },
            GoalTodoStep {
                label: "同步发布说明".into(),
                status: GoalStepStatus::Cancelled,
            },
        ];
        let text = "目标进行中\n已完成 1/4 项。\n下一步：一大段冗长说明不应该再平铺显示。";
        let block = GoalStatusBlock::with_steps(text, steps);
        let lines = rendered(&block, DisplayMode::Expanded, 72);
        assert_eq!(lines.first().map(String::as_str), Some("Goal in progress."));
        assert!(
            lines
                .iter()
                .any(|line| line.contains("Completed 1 of 4 steps.") && line.contains("25%")),
            "{lines:?}"
        );
        assert!(
            !lines.iter().any(|line| line == "Next"),
            "checklist replaces flat next-step paragraph wall: {lines:?}"
        );
        let joined = lines.join("\n");
        assert!(joined.contains("保护未提交改动并刷新现状"), "{joined}");
        assert!(joined.contains("▶ 诊断根因并编写回归测试"), "{joined}");
        assert!(joined.contains("□ 实施修复并跑通测试"), "{joined}");
        assert!(joined.contains("同步发布说明"), "{joined}");

        // Collapsed view keeps title, progress, and active step only.
        let collapsed = rendered(&block, DisplayMode::Collapsed, 72);
        assert_eq!(
            collapsed.first().map(String::as_str),
            Some("Goal in progress.")
        );
        assert!(collapsed.iter().any(|l| l == "Completed 1 of 4 steps."));
        assert!(
            collapsed
                .iter()
                .any(|l| l.contains("▶ 诊断根因并编写回归测试"))
        );
        assert!(!collapsed.iter().any(|l| l.contains("实施修复并跑通测试")));

        // Raw view preserves exact source text.
        let mut raw_ctx = context(DisplayMode::Expanded, 72);
        raw_ctx.raw = true;
        let raw_lines: Vec<String> = block
            .output(&raw_ctx)
            .lines
            .iter()
            .map(|line| line_plain_text(&line.content))
            .collect();
        assert!(raw_lines.iter().any(|l| l.starts_with("下一步：")));
        assert!(block.searchable_text().contains("实施修复并跑通测试"));
    }
}
