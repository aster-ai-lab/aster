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

/// Maximum valid tool name byte length (aligned with `ToolPreparedV1::validate`).
pub(crate) const MAX_TOOL_NAME_BYTES: usize = 1024;

/// Bounded, non-executable placeholder identity for malformed model tool names.
/// Never matches a registered tool and always carries `__parse_error` so the
/// runtime returns a recoverable tool error while preserving `call_id` pairing
/// and strict `ToolPreparedV1::validate()` invariants.
pub(crate) const INVALID_TOOL_NAME_SENTINEL: &str = "__invalid_tool_name__";

/// Return a stable metadata reason when a model-supplied tool name is malformed
/// and cannot legally enter durable tool facts.
pub(crate) fn malformed_tool_name_reason(name: &str) -> Option<&'static str> {
    if name.is_empty() {
        Some("empty")
    } else if name.len() > MAX_TOOL_NAME_BYTES {
        Some("too_long")
    } else if name.trim().is_empty() {
        Some("whitespace_only")
    } else if name.chars().any(char::is_control) {
        Some("control_chars")
    } else {
        None
    }
}

/// Safe tool name for streaming start events so raw malformed tool names never
/// leak into UI/ACP tool rows.
pub(crate) fn safe_stream_tool_name(name: &str) -> String {
    if malformed_tool_name_reason(name).is_some() {
        INVALID_TOOL_NAME_SENTINEL.to_string()
    } else {
        name.to_string()
    }
}

/// Quarantine a malformed tool name into [`INVALID_TOOL_NAME_SENTINEL`] paired
/// with a bounded `__parse_error` payload. Valid names pass through untouched.
/// Logs only safe metadata (reason and byte length), never raw malformed text.
pub(crate) fn quarantine_tool_call(
    raw_name: String,
    input: serde_json::Value,
) -> (String, serde_json::Value) {
    let Some(reason) = malformed_tool_name_reason(&raw_name) else {
        return (raw_name, input);
    };
    let raw_name_bytes = raw_name.len();
    tracing::warn!(
        reason,
        raw_name_bytes,
        max_name_bytes = MAX_TOOL_NAME_BYTES,
        "Quarantined malformed tool name from model response"
    );
    let detail = match reason {
        "empty" => "Malformed tool call: tool name was empty; emit a valid tool name from the declared tool catalog".to_string(),
        "whitespace_only" => format!(
            "Malformed tool call: tool name contained only whitespace ({raw_name_bytes} bytes); emit a valid tool name from the declared tool catalog"
        ),
        "too_long" => format!(
            "Malformed tool call: tool name exceeded the {MAX_TOOL_NAME_BYTES}-byte limit ({raw_name_bytes} bytes); emit a valid tool name from the declared tool catalog"
        ),
        _ => format!(
            "Malformed tool call: tool name contained invalid control characters ({raw_name_bytes} bytes); emit a valid tool name from the declared tool catalog"
        ),
    };
    (
        INVALID_TOOL_NAME_SENTINEL.to_string(),
        serde_json::json!({ "__parse_error": detail }),
    )
}

/// Build a [`ContentBlock::ToolUse`], quarantining malformed tool names before
/// argument parsing so raw malformed names are never logged or persisted.
pub(crate) fn sanitize_tool_use_block(
    id: String,
    raw_name: String,
    parse_input: impl FnOnce(&str) -> serde_json::Value,
) -> ContentBlock {
    if malformed_tool_name_reason(&raw_name).is_some() {
        let (name, input) = quarantine_tool_call(raw_name, serde_json::Value::Null);
        return ContentBlock::ToolUse { id, name, input };
    }
    let input = parse_input(&raw_name);
    ContentBlock::ToolUse {
        id,
        name: raw_name,
        input,
    }
}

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
