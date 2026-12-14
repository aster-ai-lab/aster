//! Pure functions for exporting a conversation transcript as human-readable Markdown.
//!
//! Used by the `/export` slash command (and its dispatch handler).
//! The converter walks `RenderBlock`s and produces `## User` / `## Assistant` / `## Tools` sections with compact one-line tool summaries.
//! Non-conversation blocks (system chrome, thinking, subagent lifecycle, etc.) are skipped.
//! The output stays useful for "continue elsewhere" or archival.

use super::{RenderBlock, ToolCallBlock};

/// The output is a document meant for saving to a file or the clipboard. `User` for user prompts (raw text).
/// `Tools` section with one-line summaries for every tool call kind. Consecutive assistant messages are coalesced
/// under a single header. Thinking / system / subagent / credit / etc. blocks are skipped.
pub fn render_blocks_to_markdown<'a>(blocks: impl IntoIterator<Item = &'a RenderBlock>) -> String {
    let mut out = String::new();
    let mut encoder = MarkdownTranscriptEncoder::default();
    for block in blocks {
        encoder.append(block, &mut out);
    }
    let trimmed_len = out.trim_end().len();
    out.truncate(trimmed_len);
    out
}

#[derive(Default)]
pub(crate) struct MarkdownTranscriptEncoder {
    last_was_agent: bool,
    in_tools_section: bool,
}

impl MarkdownTranscriptEncoder {
    pub(crate) fn append(&mut self, block: &RenderBlock, out: &mut String) {
        match block {
            RenderBlock::UserPrompt(u) => {
                if self.in_tools_section {
                    out.push('\n');
                    self.in_tools_section = false;
                }
                out.push_str("## User\n\n");
                out.push_str(&u.text);
                out.push_str("\n\n");
                self.last_was_agent = false;
            }
            RenderBlock::AgentMessage(a) => {
                if !self.last_was_agent {
                    if self.in_tools_section {
                        out.push('\n');
                        self.in_tools_section = false;
                    }
                    out.push_str("## Assistant\n\n");
                }
                // Prefer raw source Markdown for fidelity in the exported .md
                a.content().with_source(|source| out.push_str(source));
                out.push_str("\n\n");
                self.last_was_agent = true;
            }
            RenderBlock::ToolCall(tc) => {
                if !self.in_tools_section {
                    out.push_str("## Tools\n\n");
                    self.in_tools_section = true;
                }
                out.push_str("- ");
                out.push_str(&tool_summary(tc));
                out.push('\n');
                self.last_was_agent = false;
            }
            RenderBlock::GoalStatus(goal) => {
                if self.in_tools_section {
                    out.push('\n');
                    self.in_tools_section = false;
                }
                out.push_str("## Goal\n\n");
                out.push_str(goal.text());
                out.push_str("\n\n");
                self.last_was_agent = false;
            }
            // Skip all non-conversation chrome: Thinking, System, SessionEvent, BgTask, Subagent, Btw, Stub, etc
            // A skipped Thinking block leaves `self.last_was_agent` set, so agent messages around it share one header
            _ => {}
        }
    }
}

fn tool_summary(tc: &ToolCallBlock) -> String {
    match tc {
        ToolCallBlock::Read(r) => {
            let range = r
                .line_range
                .as_ref()
                .map_or(String::new(), |lr| format!(" ({})", lr));
            format!("Read: {}{}", r.path, range)
        }
        ToolCallBlock::Edit(e) => format!("Edit: {}", e.path),
        ToolCallBlock::Execute(ex) => {
            let desc = ex
                .description
                .as_deref()
                .map_or(String::new(), |d| format!(" ({})", d));
            format!("Execute: {}{}", ex.command, desc)
        }
        ToolCallBlock::ListDir(l) => format!("ListDir: {}", l.path),
        ToolCallBlock::Search(s) => format!("Search: {}", s.pattern),
        ToolCallBlock::WebFetch(w) => format!("WebFetch: {}", w.url),
        ToolCallBlock::WebSearch(w) => format!("WebSearch: {}", w.query),
        ToolCallBlock::UseTool(u) => format!("UseTool: {}", u.tool_name),
        ToolCallBlock::IntegrationSearch(_) => "IntegrationSearch (MCP tool discovery)".into(),
        ToolCallBlock::MemorySearch(_) => "MemorySearch".into(),
        ToolCallBlock::SentMessage(message) => message.header_text(),
        ToolCallBlock::Skill(o) | ToolCallBlock::Other(o) => format!("Tool: {}", o.name),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn empty_blocks_yield_empty_string() {
        let out = render_blocks_to_markdown(std::iter::empty::<&RenderBlock>());
        assert!(out.is_empty());
    }
}
