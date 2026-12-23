use super::{structured, AnthropicClient, LlmClient, Message};

#[test]
fn kimi_explicit_force_is_rejected_without_mutating_thinking() {
    let directive = structured::StructuredDirective {
        force_tool: Some("emit_result".into()),
        ..Default::default()
    };
    for model in [
        "k3.1-pro",
        "kimi-k3.1-pro",
        "k3.1-pro-highspeed",
        "kimi-k3.1-pro-highspeed",
    ] {
        let client = AnthropicClient::new("test-key".into(), model.into());
        for enabled in [false, true] {
            let mut req = client.build_request(&[Message::user("x")], None, &[]);
            if enabled {
                req["thinking"] = serde_json::json!({"type": "enabled", "budget_tokens": 2048});
            }
            let thinking = req.get("thinking").cloned();
            client.apply_directive(&mut req, &directive);
            assert_eq!(req["tool_choice"]["name"], "emit_result");
            assert_ne!(req["thinking"]["type"], "disabled", "{model}");
            assert_eq!(req.get("thinking"), thinking.as_ref());
            assert!(client
                .validate_request(&req)
                .unwrap_err()
                .is::<crate::llm::NonRetryableLlmError>());
            assert_eq!(
                client.native_structured_support(),
                structured::NativeStructuredSupport::None
            );
        }
    }
}

use serde_json::{json, Value};
use structured::{StructuredMode, StructuredRequest};
use wiremock::{matchers::path, Mock, MockServer, ResponseTemplate};

fn request(mode: StructuredMode) -> StructuredRequest {
    StructuredRequest {
        prompt: "Return the count".into(),
        system: None,
        schema: json!({"type":"object","required":["count"],"properties":{"count":{"type":"integer"}}}),
        schema_name: "count_items".into(),
        schema_description: None,
        mode,
        max_repair_attempts: 1,
    }
}

#[tokio::test]
async fn kimi_structured_messages_use_validated_json() {
    let server = MockServer::start().await;
    Mock::given(path("/coding/v1/messages")).respond_with(|r: &wiremock::Request| {
        let body: Value = r.body_json().unwrap();
        if body["thinking"]["type"] == "disabled" || matches!(body["tool_choice"]["type"].as_str(), Some("tool" | "any")) {
            return ResponseTemplate::new(400).set_body_json(json!({"type":"error","error":{"type":"invalid_request_error","message":"tool_choice 'specified' is incompatible with thinking enabled"}}));
        }
        if body["stream"] == true {
            let events = [
                json!({"type":"message_start","message":{"usage":{"input_tokens":3,"output_tokens":0}}}),
                json!({"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}),
                json!({"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"{\"count\":2}"}}),
                json!({"type":"content_block_stop","index":0}),
                json!({"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":5}}),
                json!({"type":"message_stop"}),
            ];
            let stream: String = events.iter().map(|event| format!("event: {}\ndata: {event}\n\n", event["type"].as_str().unwrap())).collect();
            return ResponseTemplate::new(200).set_body_raw(stream, "text/event-stream");
        }
        ResponseTemplate::new(200).set_body_json(json!({"id":"msg","type":"message","role":"assistant","model":"k3.1-pro","content":[{"type":"text","text":"{\"count\":2}"}],"stop_reason":"end_turn","usage":{"input_tokens":3,"output_tokens":5}}))
    }).mount(&server).await;
    let client = AnthropicClient::new("test-key".into(), "k3.1-pro".into())
        .with_base_url(format!("{}/coding", server.uri()));
    for mode in [
        StructuredMode::Auto,
        StructuredMode::Tool,
        StructuredMode::Strict,
        StructuredMode::Json,
        StructuredMode::Prompt,
    ] {
        let result = structured::generate_blocking(&client, &request(mode))
            .await
            .unwrap();
        assert_eq!(result.mode_used, StructuredMode::Prompt);
        assert_eq!(result.object, json!({"count":2}));
        let streamed = structured::generate_streaming(&client, &request(mode), Box::new(|_| {}))
            .await
            .unwrap();
        assert_eq!(streamed.mode_used, StructuredMode::Prompt);
        assert_eq!(streamed.object, result.object);
    }
    assert_eq!(server.received_requests().await.unwrap().len(), 10);
}

#[tokio::test]
async fn kimi_direct_force_is_terminal_before_http() {
    let server = MockServer::start().await;
    let client = AnthropicClient::new("synthetic".into(), "moonshotai/kimi-k3.1-pro".into())
        .with_base_url(server.uri());
    let directive = structured::StructuredDirective {
        force_tool: Some("emit".into()),
        ..Default::default()
    };
    let messages = [Message::user("x")];
    let tools = [super::ToolDefinition {
        name: "emit".into(),
        description: "emit".into(),
        parameters: json!({"type":"object"}),
    }];
    for error in [
        client
            .complete_structured(&messages, None, &tools, &directive)
            .await
            .unwrap_err(),
        client
            .complete_streaming_structured(
                &messages,
                None,
                &tools,
                &directive,
                super::CancellationToken::new(),
            )
            .await
            .unwrap_err(),
    ] {
        let failure = error
            .downcast_ref::<crate::llm::NonRetryableLlmError>()
            .unwrap();
        assert_eq!(failure.status(), None);
    }
    assert!(server.received_requests().await.unwrap().is_empty());
}

#[test]
fn kimi_coding_endpoint_and_thinking_controls() {
    use structured::NativeStructuredSupport::{ForcedTool, None as PromptOnly};
    for (url, expected) in [
        ("https://api.kimi.com/coding/v1/", PromptOnly),
        ("https://api.kimi.ai/coding", PromptOnly),
        ("https://api.kimi.com.other.invalid/coding", ForcedTool),
        ("https://api.kimi.com/coding-custom", ForcedTool),
    ] {
        let client = AnthropicClient::new("test".into(), "custom".into()).with_base_url(url.into());
        assert_eq!(client.native_structured_support(), expected);
        if expected == PromptOnly {
            for thinking in ["enabled", "adaptive"] {
                assert!(client
                    .validate_request(
                        &json!({"thinking":{"type":thinking},"tool_choice":{"type":"auto"}})
                    )
                    .is_ok());
            }
            for invalid in [
                json!({"thinking":{"type":"disabled"}}),
                json!({"tool_choice":{"type":"any"}}),
            ] {
                assert!(client
                    .validate_request(&invalid)
                    .unwrap_err()
                    .is::<crate::llm::NonRetryableLlmError>());
            }
        }
    }
}

#[tokio::test]
async fn kimi_invalid_schema_output_exhausts_repair_and_cancel_sends_nothing() {
    let server = MockServer::start().await;
    Mock::given(path("/v1/messages")).respond_with(ResponseTemplate::new(200).set_body_json(json!({
        "id":"msg","type":"message","role":"assistant","model":"k3.1-pro","content":[{"type":"text","text":"{\"count\":false}"}],"stop_reason":"end_turn","usage":{"input_tokens":3,"output_tokens":5}
    }))).mount(&server).await;
    let client =
        AnthropicClient::new("test".into(), "kimi-for-coding".into()).with_base_url(server.uri());
    let req = request(StructuredMode::Auto);
    let cancel = super::CancellationToken::new();
    cancel.cancel();
    assert!(
        structured::generate_blocking_with_cancellation(&client, &req, cancel)
            .await
            .is_err()
    );
    assert!(server.received_requests().await.unwrap().is_empty());
    assert!(structured::generate_blocking(&client, &req).await.is_err());
    let requests = server.received_requests().await.unwrap();
    assert_eq!(requests.len(), 2);
    for req in requests {
        let body: Value = req.body_json().unwrap();
        assert!(body.get("tool_choice").is_none());
        assert_ne!(body["thinking"]["type"], "disabled");
    }
}

#[tokio::test]
async fn kimi_chat_completions_rejects_forced_functions_before_http() {
    let server = MockServer::start().await;
    let client = crate::llm::OpenAiClient::new("synthetic".into(), "k3.1-pro".into())
        .with_base_url(server.uri());
    let directive = structured::StructuredDirective {
        force_tool: Some("emit".into()),
        ..Default::default()
    };
    let messages = [Message::user("x")];
    for error in [
        client
            .complete_structured(&messages, None, &[], &directive)
            .await
            .unwrap_err(),
        client
            .complete_streaming_structured(
                &messages,
                None,
                &[],
                &directive,
                super::CancellationToken::new(),
            )
            .await
            .unwrap_err(),
    ] {
        assert_eq!(
            error
                .downcast_ref::<crate::llm::NonRetryableLlmError>()
                .unwrap()
                .status(),
            None
        );
    }
    assert!(server.received_requests().await.unwrap().is_empty());
    assert_eq!(
        client.native_structured_support(),
        structured::NativeStructuredSupport::None
    );
}
