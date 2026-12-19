use super::*;
use crate::tools::{builtin::read::ReadTool, Tool};

#[test]
fn responses_keeps_optional_read_arguments_without_weakening_local_validation() {
    let read = ReadTool;
    let client = CodexLoginClient::from_parts(
        "synthetic".into(),
        String::new(),
        "gpt-test",
        "schema-test",
        None,
    );
    let body = client.build_body(
        &[Message::user("read the work order")],
        None,
        &[read.definition()],
        true,
    );
    assert_eq!(
        body["tools"][0]["strict"], false,
        "Responses must not promote mutually exclusive optional arguments to required fields"
    );

    let validator = jsonschema::validator_for(&read.parameters()).unwrap();
    assert!(validator.is_valid(&json!({"file_path": ".wiki-task.md"})));
    assert!(validator.is_valid(&json!({"files": [{"path": ".wiki-task.md"}]})));
    assert!(!validator
        .is_valid(&json!({"file_path": ".wiki-task.md", "files": [{"path": ".wiki-task.md"}]})));
}

#[test]
fn responses_preserves_desktop_image_and_text_in_the_matching_tool_output() {
    let input = convert_messages(
        &[
            Message::tool_result("plain", "done", false),
            Message::tool_result_with_images(
                "screen",
                "Primary display",
                &[crate::llm::Attachment::png(vec![1, 2, 3])],
                false,
            ),
        ],
        &[],
    );
    assert_eq!(input.len(), 2);
    assert_eq!(input[0]["output"], "done");
    assert_eq!(input[1]["call_id"], "screen");
    assert_eq!(
        input[1]["output"],
        json!([
            {"type":"input_text","text":"Primary display"},
            {"type":"input_image","image_url":"data:image/png;base64,AQID"}
        ])
    );
}
