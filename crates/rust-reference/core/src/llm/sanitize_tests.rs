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

#[test]
fn quarantine_tool_call_rejects_empty_whitespace_oversized_and_control_names() {
    let (name, input) = quarantine_tool_call("read".into(), serde_json::json!({"file_path": "a"}));
    assert_eq!(name, "read");
    assert_eq!(input["file_path"], "a");

    let exact_max = "a".repeat(MAX_TOOL_NAME_BYTES);
    let (name, input) = quarantine_tool_call(exact_max.clone(), serde_json::json!({}));
    assert_eq!(name, exact_max);
    assert!(input.get("__parse_error").is_none());

    for (raw, expected_fragment) in [
        (String::new(), "tool name was empty"),
        ("   \t ".to_string(), "only whitespace"),
        (
            "x".repeat(MAX_TOOL_NAME_BYTES + 1),
            "exceeded the 1024-byte limit (1025 bytes)",
        ),
        (
            "secret_payload_".to_string() + &"z".repeat(2048),
            "exceeded the 1024-byte limit (2063 bytes)",
        ),
        (
            "read\nsecret_line".to_string(),
            "invalid control characters",
        ),
    ] {
        let (q_name, q_input) = quarantine_tool_call(raw.clone(), serde_json::json!({"k": "v"}));
        assert_eq!(q_name, INVALID_TOOL_NAME_SENTINEL);
        let err = q_input["__parse_error"]
            .as_str()
            .expect("quarantined call must carry __parse_error");
        assert!(
            err.contains(expected_fragment),
            "expected {expected_fragment:?} in {err:?}"
        );
        // Raw malformed payload must never be embedded into the error text.
        if !raw.is_empty() && raw.contains("secret") {
            assert!(
                !err.contains("secret"),
                "raw malformed tool name must not leak into error payload: {err:?}"
            );
        }
    }

    // sanitize_tool_use_block skips parse_input for malformed names so argument
    // parsers never receive or log raw malformed tool names.
    let mut parser_called = false;
    let block = sanitize_tool_use_block("call_bad".into(), "y".repeat(1500), |_| {
        parser_called = true;
        serde_json::json!({})
    });
    assert!(!parser_called);
    match block {
        ContentBlock::ToolUse { id, name, input } => {
            assert_eq!(id, "call_bad");
            assert_eq!(name, INVALID_TOOL_NAME_SENTINEL);
            assert!(input["__parse_error"]
                .as_str()
                .is_some_and(|msg| msg.contains("1500 bytes")));
        }
        other => panic!("expected ToolUse, got {other:?}"),
    }

    assert_eq!(safe_stream_tool_name("read"), "read");
    assert_eq!(safe_stream_tool_name(""), INVALID_TOOL_NAME_SENTINEL);
    assert_eq!(
        safe_stream_tool_name(&"a".repeat(MAX_TOOL_NAME_BYTES + 1)),
        INVALID_TOOL_NAME_SENTINEL
    );
}
