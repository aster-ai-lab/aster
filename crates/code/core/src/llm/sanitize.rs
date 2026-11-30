//! Wire-level message hygiene and bounded tokenization-failure sanitization.
//!
//! Normal requests only strip raw NUL bytes (`\0`) so KV-cache prefixes and
//! source-code literals stay exact. When a provider explicitly rejects
//! tokenization (HTTP 400/422/500 `tokenization failed`), the caller invokes
//! [`sanitize_messages_for_tokenization`] once before escalating to compaction.

use std::borrow::Cow;

use super::{ContentBlock, Message, ToolResultContent, ToolResultContentField};

/// Maximum raw argument excerpt retained in `__parse_error` payloads so a
/// truncated 40 KB write call does not poison subsequent model prompts.
const MAX_PARSE_ERROR_RAW_BYTES: usize = 512;

/// Remove raw NUL bytes without allocating in the common case.
pub(crate) fn strip_nul(text: &str) -> Cow<'_, str> {
    if !text.as_bytes().contains(&0) {
        return Cow::Borrowed(text);
    }
    Cow::Owned(text.replace('\0', ""))
}

/// Bound malformed raw tool argument text embedded in `__parse_error`.
pub(crate) fn bound_malformed_tool_args_preview(arguments: &str) -> Cow<'_, str> {
    if arguments.len() <= MAX_PARSE_ERROR_RAW_BYTES {
        return Cow::Borrowed(arguments);
    }
    let preview = crate::text::truncate_utf8(arguments, MAX_PARSE_ERROR_RAW_BYTES);
    Cow::Owned(format!(
        "{preview} ({} bytes total; arguments were truncated or malformed)",
        arguments.len()
    ))
}

/// Strip control/noncharacter bytes and neutralize special-token delimiters
/// (`<|`, `|>`, `<｜`, `｜>`) in `messages`, plus clear historical reasoning
/// traces so strict server tokenizers can re-encode the prompt cleanly.
///
/// Returns `true` when at least one message field was modified.
pub(crate) fn sanitize_messages_for_tokenization(messages: &mut [Message]) -> bool {
    let mut changed = false;
    for message in messages {
        if message
            .reasoning_content
            .as_deref()
            .is_some_and(|text| !text.is_empty())
        {
            message.reasoning_content = None;
            changed = true;
        }
        for block in &mut message.content {
            match block {
                ContentBlock::Text { text } => {
                    changed |= sanitize_string_in_place(text);
                }
                ContentBlock::ToolUse { input, .. } => {
                    changed |= sanitize_json_value(input);
                }
                ContentBlock::ToolResult { content, .. } => match content {
                    ToolResultContentField::Text(text) => {
                        changed |= sanitize_string_in_place(text);
                    }
                    ToolResultContentField::Blocks(blocks) => {
                        for part in blocks {
                            if let ToolResultContent::Text { text } = part {
                                changed |= sanitize_string_in_place(text);
                            }
                        }
                    }
                },
                ContentBlock::Image { .. } | ContentBlock::GeminiState { .. } => {}
            }
        }
    }
    changed
}

fn sanitize_string_in_place(text: &mut String) -> bool {
    match sanitize_wire_text(text) {
        Cow::Borrowed(_) => false,
        Cow::Owned(cleaned) => {
            *text = cleaned;
            true
        }
    }
}

fn sanitize_json_value(value: &mut serde_json::Value) -> bool {
    match value {
        serde_json::Value::String(text) => sanitize_string_in_place(text),
        serde_json::Value::Array(items) => {
            let mut changed = false;
            for item in items {
                changed |= sanitize_json_value(item);
            }
            changed
        }
        serde_json::Value::Object(map) => {
            let mut changed = false;
            for entry in map.values_mut() {
                changed |= sanitize_json_value(entry);
            }
            changed
        }
        serde_json::Value::Null | serde_json::Value::Bool(_) | serde_json::Value::Number(_) => {
            false
        }
    }
}

fn is_disallowed_control_or_nonchar(ch: char) -> bool {
    let code = ch as u32;
    matches!(code, 0x00..=0x08 | 0x0B | 0x0C | 0x0E..=0x1F | 0x7F..=0x9F)
        || matches!(code, 0x202A..=0x202E | 0x2066..=0x2069)
        || matches!(code, 0xFDD0..=0xFDEF)
        || (code & 0xFFFE) == 0xFFFE
}

fn needs_tokenization_sanitization(text: &str) -> bool {
    text.chars().any(is_disallowed_control_or_nonchar)
        || text.contains("<|")
        || text.contains("|>")
        || text.contains("<｜")
        || text.contains("｜>")
}

pub(crate) fn sanitize_wire_text(text: &str) -> Cow<'_, str> {
    if !needs_tokenization_sanitization(text) {
        return Cow::Borrowed(text);
    }
    let filtered: String = text
        .chars()
        .filter(|ch| !is_disallowed_control_or_nonchar(*ch))
        .collect();
    let neutralized = filtered
        .replace("<|", "< |")
        .replace("|>", "| >")
        .replace("<｜", "< ｜")
        .replace("｜>", "｜ >");
    Cow::Owned(neutralized)
}

#[cfg(test)]
#[path = "sanitize_tests.rs"]
mod tests;
