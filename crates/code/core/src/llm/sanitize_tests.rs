use super::*;
use crate::llm::{ContentBlock, Message, ToolResultContent, ToolResultContentField};

#[test]
fn strip_nul_borrows_clean_text_and_removes_embedded_nul() {
    assert!(matches!(
        strip_nul("fn main() {}"),
        Cow::Borrowed("fn main() {}")
    ));
    assert_eq!(strip_nul("a\0b\0c").as_ref(), "abc");
}

#[test]
fn bound_malformed_tool_args_preserves_short_and_caps_huge_inputs() {
    assert_eq!(
        bound_malformed_tool_args_preview("invalid json").as_ref(),
        "invalid json"
    );
    let huge = "x".repeat(10_000);
    let bounded = bound_malformed_tool_args_preview(&huge);
    assert!(
        bounded.len() < 700,
        "bounded preview too large: {}",
        bounded.len()
    );
    assert!(bounded.contains("10000 bytes total"));
}

#[test]
fn sanitize_messages_neutralizes_special_tokens_controls_and_reasoning() {
    let mut messages = vec![
        Message {
            role: "assistant".to_string(),
            content: vec![
                ContentBlock::Text {
                    text: "checking <|im_end|> and \u{0000}\u{0007}ok\t\n".to_string(),
                },
                ContentBlock::ToolUse {
                    id: "call_1".to_string(),
                    name: "edit".to_string(),
                    input: serde_json::json!({"new_string": "<｜begin▁of▁sentence｜>"}),
                },
            ],
            reasoning_content: Some("stale reasoning <|endoftext|>".to_string()),
            transcript_text: None,
            transcript_visibility: Default::default(),
        },
        Message {
            role: "user".to_string(),
            content: vec![ContentBlock::ToolResult {
                tool_use_id: "call_1".to_string(),
                content: ToolResultContentField::Blocks(vec![ToolResultContent::Text {
                    text: "output <|tool_call_begin|>\u{202E}end".to_string(),
                }]),
                is_error: Some(false),
                trust: crate::llm::ToolResultTrustV1::WorkspaceData,
                redaction_reviewed: false,
            }],
            reasoning_content: None,
            transcript_text: None,
            transcript_visibility: Default::default(),
        },
    ];

    assert!(sanitize_messages_for_tokenization(&mut messages));
    assert!(messages[0].reasoning_content.is_none());
    assert_eq!(messages[0].text(), "checking < |im_end| > and ok\t\n");
    if let ContentBlock::ToolUse { input, .. } = &messages[0].content[1] {
        assert_eq!(input["new_string"], "< ｜begin▁of▁sentence｜ >");
    } else {
        panic!("expected ToolUse block");
    }
    if let ContentBlock::ToolResult {
        content: ToolResultContentField::Blocks(blocks),
        ..
    } = &messages[1].content[0]
    {
        let ToolResultContent::Text { text } = &blocks[0] else {
            panic!("expected Text block");
        };
        assert_eq!(text, "output < |tool_call_begin| >end");
    } else {
        panic!("expected ToolResult blocks");
    }

    // Second pass is idempotent.
    assert!(!sanitize_messages_for_tokenization(&mut messages));
}
