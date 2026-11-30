use super::{ContentBlock, Message, ToolDefinition, ToolResultContent, ToolResultContentField};

/// Weight UTF-8 text bytes for cheap token estimation: ASCII stays exact at
/// 1 unit/byte (4 bytes/token), while non-ASCII bytes (e.g. 3-byte CJK chars
/// averaging ~1.5 tokens/char) count 2 units/byte so Chinese/multilingual
/// sessions do not underestimate prompt size by 2x.
fn weighted_text_units(text: &str) -> usize {
    if text.is_ascii() {
        return text.len();
    }
    text.bytes().fold(0usize, |total, byte| {
        total.saturating_add(if byte.is_ascii() { 1 } else { 2 })
    })
}

pub(crate) fn estimate_text_tokens(text: &str) -> usize {
    weighted_text_units(text).saturating_add(3) / 4
}

/// Cheap internal prompt-token estimator shared by governed LLM and compaction paths.
pub(crate) fn estimate_prompt_tokens(
    messages: &[Message],
    system: Option<&str>,
    tools: &[ToolDefinition],
) -> usize {
    let mut chars = system.map(weighted_text_units).unwrap_or(0);
    for message in messages {
        chars = chars.saturating_add(message.role.len() + 4);
        if let Some(state) = message.content.iter().find_map(|block| match block {
            ContentBlock::GeminiState { state } => Some(state),
            _ => None,
        }) {
            chars = chars.saturating_add(state.wire_chars());
            continue;
        }
        chars = chars.saturating_add(
            message
                .reasoning_content
                .as_deref()
                .map_or(0, weighted_text_units),
        );
        for block in &message.content {
            chars = chars.saturating_add(match block {
                ContentBlock::Text { text } => weighted_text_units(text),
                ContentBlock::Image { source } => source.data.len(),
                ContentBlock::ToolUse { id, name, input } => id
                    .len()
                    .saturating_add(name.len())
                    .saturating_add(weighted_text_units(&input.to_string())),
                ContentBlock::ToolResult {
                    tool_use_id,
                    content,
                    ..
                } => tool_use_id
                    .len()
                    .saturating_add(tool_result_content_chars(content)),
                ContentBlock::GeminiState { .. } => 0,
            });
        }
    }
    for tool in tools {
        let parameters = super::wire_tool_parameters(&tool.parameters);
        chars = chars
            .saturating_add(tool.name.len())
            .saturating_add(weighted_text_units(&tool.description))
            .saturating_add(weighted_text_units(&parameters.to_string()))
            .saturating_add(16);
    }
    chars.saturating_add(3) / 4
}

pub(crate) fn estimate_message_tokens(messages: &[Message]) -> usize {
    estimate_prompt_tokens(messages, None, &[])
}

pub(crate) fn estimate_tool_result_contents_tokens<'a>(
    contents: impl IntoIterator<Item = &'a ToolResultContentField>,
) -> usize {
    let chars = contents.into_iter().fold(0usize, |total, content| {
        total.saturating_add(tool_result_content_chars(content))
    });
    chars.saturating_add(3) / 4
}

fn tool_result_content_chars(content: &ToolResultContentField) -> usize {
    match content {
        ToolResultContentField::Text(text) => weighted_text_units(text),
        ToolResultContentField::Blocks(blocks) => blocks.iter().fold(0usize, |total, block| {
            total.saturating_add(match block {
                ToolResultContent::Text { text } => weighted_text_units(text),
                ToolResultContent::Image { source } => source.data.len(),
            })
        }),
    }
}
