//! The full TUI renders plan approval as a fullscreen line-viewer plus a live feedback prompt.
//! Minimal instead commits the whole plan into native scrollback as a normal conversation block (see [`maybe_commit_plan`]).
//! The plan then reads and scrolls exactly like the rest of the transcript.
//! The prompt-anchored live region holds only the decision controls (approve / revise / quit) plus the feedback input when revising or commenting.
//! Nothing of the plan body is drawn under the prompt.
//!
//! Input routing is unchanged: while `line_viewer.is_some()` the agent's input handler already routes keys to the two plan handlers.
//! `handle_line_viewer_key` owns Preview focus (`a` approve / `s`/`Tab` revise / `q` quit).
//! `handle_plan_feedback_key` owns Prompt focus (type feedback, `Enter` send, `Esc` back).
//! Minimal keeps the line viewer open (so those keys fire) but renders this compact controls strip in place of the never-drawn fullscreen viewer.

use aster_pager::render::line_utils::truncate_str;
use ratatui::buffer::Buffer;
use ratatui::layout::Rect;
use ratatui::style::{Color, Modifier, Style};
use ratatui::text::Span;
use ratatui::widgets::{Clear, Widget};

use aster_pager::app::agent_view::AgentView;
use aster_pager::app::app_view::{ActiveView, AppView};
use aster_pager::minimal_api;
use aster_pager::scrollback::block::RenderBlock;
use aster_pager::theme::Theme;
use aster_pager::views::plan_approval_view::PlanApprovalFocus;
use aster_pager::views::prompt_widget::{PromptBg, PromptStyle};

/// The active plan-approval focus, defaulting to `Preview`.
fn focus(agent: &AgentView) -> PlanApprovalFocus {
    minimal_api::plan_approval_view(agent)
        .map(|p| p.focus)
        .unwrap_or(PlanApprovalFocus::Preview)
}

/// Scrollback notice when exit_plan_mode parks with no plan body.
/// Kept short and plain (no markdown chrome) so native scrollback reads cleanly under minimal mode's chromeless commit path.
const EMPTY_PLAN_SCROLLBACK: &str = "\
No plan written yet.

Approve to leave plan mode and start implementing, request changes to send the \
agent back to planning, or quit to abandon.";

/// Controls-strip header for a parked plan approval.
fn plan_header(has_plan: bool) -> &'static str {
    if has_plan {
        "Plan ready for review"
    } else {
        "No plan written yet"
    }
}

/// Body committed into native scrollback for a parked plan approval.
fn plan_scrollback_body(plan_content: Option<&str>) -> String {
    plan_content
        .filter(|s| !s.trim().is_empty())
        .map(str::to_owned)
        .unwrap_or_else(|| EMPTY_PLAN_SCROLLBACK.to_owned())
}

/// Commit each plan (and revision) once, anchored above the still-running `exit_plan_mode` row so the clipped live tail cannot hide its head.
/// Empty plans still commit a notice; otherwise only the controls strip shows and the session looks stuck.
/// Deliberate render-path push into `ScrollbackState`: client state, not a server event, so a resumed session will not replay it.
pub fn maybe_commit_plan(app: &mut AppView) {
    let ActiveView::Agent(id) = &app.active_view else {
        return;
    };
    let id = *id;

    // Extract the plan (owned) under a short immutable borrow
    // The mutable scrollback push and the `minimal_state` read/write below must not overlap it
    let plan = app.agents.get(&id).and_then(|agent| {
        minimal_api::plan_approval_view(agent).map(|pav| {
            let content = plan_scrollback_body(pav.plan_content.as_deref());
            (pav.tool_call_id.clone(), content)
        })
    });
    let Some((tool_call_id, content)) = plan else {
        return;
    };

    if minimal_api::minimal_committed_plan_id(app) == Some(tool_call_id.as_str()) {
        return; // already emitted this plan
    }

    // Mark the plan as emitted only when the block was actually pushed
    // The agent borrow can't fail here (the plan was just extracted from it)
    // If it ever did, stamping the id anyway would treat the plan as committed while nothing ever reaches native scrollback
    if let Some(agent) = app.agents.get_mut(&id) {
        let block = RenderBlock::agent_message(content);
        // No anchor (the tool was reaped): append, and the plan commits at turn end
        match minimal_api::pending_tool_entry_id(agent, &tool_call_id) {
            Some(anchor) => {
                agent.scrollback.insert_block_before(anchor, block);
            }
            None => {
                agent.scrollback.push_block(block);
            }
        }
        minimal_api::set_minimal_committed_plan_id(app, Some(tool_call_id));
    }
}

/// Desired controls-strip height: header + controls + optional feedback input.
pub fn height(agent: &AgentView) -> u16 {
    2 + u16::from(focus(agent) != PlanApprovalFocus::Preview)
}

/// Render the compact plan-approval controls strip into `area`. This only draws the header, the decision hint, and
/// (when revising) the feedback input.
pub fn render(
    buf: &mut Buffer,
    area: Rect,
    agent: &mut AgentView,
    theme: &Theme,
) -> Option<(u16, u16)> {
    let approval = minimal_api::plan_approval_view(agent);
    let has_plan = approval.is_some_and(|p| p.has_plan);
    let has_comments = approval.is_some_and(|p| !p.comments.is_empty());
    render_strip(
        buf,
        area,
        agent,
        theme,
        focus(agent),
        has_plan,
        has_comments,
    )
}

fn render_strip(
    buf: &mut Buffer,
    area: Rect,
    agent: &mut AgentView,
    theme: &Theme,
    foc: PlanApprovalFocus,
    has_plan: bool,
    has_comments: bool,
) -> Option<(u16, u16)> {
    let area = area.intersection(buf.area);
    if area.height == 0 || area.width < 4 {
        return None;
    }
    Clear.render(area, buf);
    let input_h = u16::from(foc != PlanApprovalFocus::Preview);
    let width = usize::from(area.width);
    if area.height > input_h + 1 {
        let header = if has_plan && width < plan_header(true).len() {
            "Plan ready"
        } else {
            plan_header(has_plan)
        };
        let style = Style::default()
            .fg(theme.accent_user)
            .bg(Color::Reset)
            .add_modifier(Modifier::BOLD);
        buf.set_span(
            area.x,
            area.y,
            &Span::styled(truncate_str(header, width), style),
            area.width,
        );
    }
    if area.height > input_h {
        let has_content = has_comments || !agent.prompt.text().trim().is_empty();
        let (full, short) = match foc {
            PlanApprovalFocus::Preview => ("a approve · s revise · q quit", "a OK s revise q quit"),
            PlanApprovalFocus::Prompt if has_content => (
                "enter request changes · tab plan · esc back",
                "enter send  esc back",
            ),
            PlanApprovalFocus::Prompt => {
                ("a approve · tab plan · esc back", "a approve · esc back")
            }
            PlanApprovalFocus::Commenting => {
                ("enter save comment · esc cancel", "↵ save · esc cancel")
            }
        };
        let hint = if unicode_width::UnicodeWidthStr::width(full) <= width {
            full
        } else {
            short
        };
        let style = theme.dim().bg(Color::Reset);
        buf.set_span(
            area.x,
            area.bottom() - input_h - 1,
            &Span::styled(truncate_str(hint, width), style),
            area.width,
        );
    }
    if input_h > 0 {
        let row = Rect {
            y: area.bottom() - 1,
            height: 1,
            ..area
        };
        let style = input_style(theme);
        buf.set_style(row, Style::default().bg(theme.bg_visual));
        return agent
            .prompt
            .draw(buf, row, None, &style, None, None)
            .cursor_pos;
    }
    None
}

/// Chromeless prompt style for the feedback editor (the modal supplies framing).
fn input_style(theme: &Theme) -> PromptStyle {
    PromptStyle {
        focused: true,
        show_prefix: false,
        vpad_top: 0,
        vpad_bottom: 0,
        compact: false,
        chrome: false,
        chrome_pad_left: 0,
        chrome_pad_right: 0,
        bg: PromptBg::Panel(theme.bg_visual),
        accent_color_override: None,
        border_color_override: None,
        prefix_override: None,
        placeholder_when_focused: false,
        placeholder_override: None,
        show_accent_line: false,
        show_borders: false,
        title: None,
        image_preview: true,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn empty_plan_scrollback_uses_notice_not_silence() {
        let body = plan_scrollback_body(None);
        assert!(body.contains("No plan written yet"));
        assert!(body.contains("Approve"));

        let whitespace = plan_scrollback_body(Some("  \n\t  "));
        assert_eq!(whitespace, body, "whitespace-only counts as empty");

        let real = plan_scrollback_body(Some("# Plan\n- do it"));
        assert_eq!(real, "# Plan\n- do it");
    }
}

#[cfg(test)]
#[path = "plan_layout_tests.rs"]
mod layout_tests;
