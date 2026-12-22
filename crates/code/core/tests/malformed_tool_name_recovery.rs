//! End-to-end verification for Issue #405:
//! Malformed tool names (empty, whitespace-only, >1024 bytes, control chars)
//! must be quarantined into a bounded, recoverable tool error without weakening
//! `ToolPreparedV1::validate()` or aborting parent runs / delegated subtasks.

use std::collections::VecDeque;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use aster_core::llm::{ContentBlock, LlmClient, Message, OpenAiClient, StreamEvent};
use aster_core::{Agent, AgentEvent, CodeConfig, SessionOptions};
use aster_effect::{
    ToolInvocationIdentityV1, ToolPreparedV1, ToolRecoveryPolicy, TOOL_PREPARED_SCHEMA,
};
use serde_json::{json, Value};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;

struct ScriptedOpenAiServer {
    base_url: String,
    requests: Arc<Mutex<Vec<Value>>>,
}

impl ScriptedOpenAiServer {
    async fn start(responses: Vec<(String, String)>) -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let queue = Arc::new(Mutex::new(VecDeque::from(responses)));
        let requests = Arc::new(Mutex::new(Vec::new()));
        let req_log = Arc::clone(&requests);

        tokio::spawn(async move {
            while let Ok((mut stream, _)) = listener.accept().await {
                let queue = Arc::clone(&queue);
                let req_log = Arc::clone(&req_log);
                tokio::spawn(async move {
                    let body = read_http_body(&mut stream).await;
                    if let Ok(json_body) = serde_json::from_slice::<Value>(&body) {
                        req_log.lock().unwrap().push(json_body);
                    }
                    let (content_type, payload) =
                        queue.lock().unwrap().pop_front().unwrap_or_else(|| {
                            (
                                "text/event-stream".into(),
                                sse_text_response("fallback-done"),
                            )
                        });
                    let header = format!(
                        "HTTP/1.1 200 OK\r\nContent-Type: {content_type}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                        payload.len()
                    );
                    let _ = stream.write_all(header.as_bytes()).await;
                    let _ = stream.write_all(payload.as_bytes()).await;
                    let _ = stream.shutdown().await;
                });
            }
        });

        Self {
            base_url: format!("http://{addr}/v1"),
            requests,
        }
    }
}

async fn read_http_body(stream: &mut tokio::net::TcpStream) -> Vec<u8> {
    let mut buf = Vec::new();
    let mut chunk = [0u8; 4096];
    let mut header_end = None;
    let mut content_length = 0usize;
    loop {
        let n = stream.read(&mut chunk).await.unwrap_or(0);
        if n == 0 {
            break;
        }
        buf.extend_from_slice(&chunk[..n]);
        if header_end.is_none() {
            if let Some(pos) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
                header_end = Some(pos + 4);
                let headers = String::from_utf8_lossy(&buf[..pos]);
                for line in headers.lines() {
                    if let Some((k, v)) = line.split_once(':') {
                        if k.trim().eq_ignore_ascii_case("content-length") {
                            content_length = v.trim().parse().unwrap_or(0);
                        }
                    }
                }
            }
        }
        if let Some(start) = header_end {
            if buf.len() >= start + content_length {
                return buf[start..start + content_length].to_vec();
            }
        }
    }
    buf
}

fn sse_tool_calls(calls: &[(&str, &str, &str)], include_done: bool) -> String {
    let mut out = String::new();
    for (index, (id, name, args)) in calls.iter().enumerate() {
        let chunk = json!({
            "id": "chatcmpl-test",
            "object": "chat.completion.chunk",
            "model": "qwen-test",
            "choices": [{
                "index": 0,
                "delta": {
                    "role": "assistant",
                    "tool_calls": [{
                        "index": index,
                        "id": id,
                        "type": "function",
                        "function": {
                            "name": name,
                            "arguments": args
                        }
                    }]
                },
                "finish_reason": null
            }]
        });
        out.push_str(&format!("data: {chunk}\n\n"));
    }
    let finish = json!({
        "id": "chatcmpl-test",
        "object": "chat.completion.chunk",
        "model": "qwen-test",
        "choices": [{
            "index": 0,
            "delta": {},
            "finish_reason": "tool_calls"
        }],
        "usage": { "prompt_tokens": 10, "completion_tokens": 5, "total_tokens": 15 }
    });
    out.push_str(&format!("data: {finish}\n\n"));
    if include_done {
        out.push_str("data: [DONE]\n\n");
    }
    out
}

fn sse_text_response(text: &str) -> String {
    let chunk = json!({
        "id": "chatcmpl-test",
        "object": "chat.completion.chunk",
        "model": "qwen-test",
        "choices": [{
            "index": 0,
            "delta": { "role": "assistant", "content": text },
            "finish_reason": null
        }]
    });
    let finish = json!({
        "id": "chatcmpl-test",
        "object": "chat.completion.chunk",
        "model": "qwen-test",
        "choices": [{
            "index": 0,
            "delta": {},
            "finish_reason": "stop"
        }],
        "usage": { "prompt_tokens": 10, "completion_tokens": 5, "total_tokens": 15 }
    });
    format!("data: {chunk}\n\ndata: {finish}\n\ndata: [DONE]\n\n")
}

#[tokio::test]
async fn openai_streaming_and_non_streaming_quarantine_empty_and_oversized_tool_names() {
    let huge_name = format!("corrupt_prefix_{}", "X".repeat(2048));
    let non_stream_json = json!({
        "id": "chatcmpl-1",
        "object": "chat.completion",
        "model": "qwen-test",
        "choices": [{
            "index": 0,
            "message": {
                "role": "assistant",
                "content": null,
                "tool_calls": [
                    { "id": "call_empty_ns", "type": "function", "function": { "name": "", "arguments": "{}" } },
                    { "id": "call_huge_ns", "type": "function", "function": { "name": huge_name, "arguments": "{}" } }
                ]
            },
            "finish_reason": "tool_calls"
        }],
        "usage": { "prompt_tokens": 5, "completion_tokens": 5, "total_tokens": 10 }
    })
    .to_string();

    let server = ScriptedOpenAiServer::start(vec![
        (
            "text/event-stream".into(),
            sse_tool_calls(
                &[
                    ("call_empty_s", "", "{}"),
                    ("call_huge_s", &huge_name, "{}"),
                ],
                true,
            ),
        ),
        (
            "text/event-stream".into(),
            sse_tool_calls(&[("call_eof_huge", &huge_name, "{}")], false),
        ),
        ("application/json".into(), non_stream_json),
    ])
    .await;

    let client = OpenAiClient::new("synthetic".into(), "qwen-test".into())
        .with_base_url(server.base_url.clone());

    // 1. Streaming with [DONE]
    let mut rx = client
        .complete_streaming(
            &[Message::user("hi")],
            None,
            &[],
            tokio_util::sync::CancellationToken::new(),
        )
        .await
        .unwrap();
    let mut started_names = Vec::new();
    let mut done_response = None;
    while let Some(event) = rx.recv().await {
        match event {
            StreamEvent::ToolUseStart { name, .. } => started_names.push(name),
            StreamEvent::Done(resp) => done_response = Some(resp),
            _ => {}
        }
    }
    for name in &started_names {
        assert_eq!(name, "__invalid_tool_name__");
        assert!(!name.contains("corrupt_prefix_"));
    }
    let resp = done_response.expect("streaming Done response");
    let tool_blocks: Vec<_> = resp
        .message
        .content
        .iter()
        .filter_map(|b| match b {
            ContentBlock::ToolUse { id, name, input } => Some((id.as_str(), name.as_str(), input)),
            _ => None,
        })
        .collect();
    assert_eq!(tool_blocks.len(), 2);
    assert_eq!(tool_blocks[0].0, "call_empty_s");
    assert_eq!(tool_blocks[0].1, "__invalid_tool_name__");
    assert!(tool_blocks[0].2["__parse_error"]
        .as_str()
        .unwrap()
        .contains("tool name was empty"));
    assert_eq!(tool_blocks[1].0, "call_huge_s");
    assert_eq!(tool_blocks[1].1, "__invalid_tool_name__");
    let huge_err = tool_blocks[1].2["__parse_error"].as_str().unwrap();
    assert!(huge_err.contains("exceeded the 1024-byte limit"));
    assert!(!huge_err.contains("corrupt_prefix_"));

    // 2. Streaming EOF without [DONE]
    let mut rx = client
        .complete_streaming(
            &[Message::user("hi")],
            None,
            &[],
            tokio_util::sync::CancellationToken::new(),
        )
        .await
        .unwrap();
    let mut eof_response = None;
    while let Some(event) = rx.recv().await {
        if let StreamEvent::Done(resp) = event {
            eof_response = Some(resp);
        }
    }
    let eof_resp = eof_response.expect("EOF Done response");
    assert!(matches!(
        &eof_resp.message.content[0],
        ContentBlock::ToolUse { id, name, input }
        if id == "call_eof_huge"
            && name == "__invalid_tool_name__"
            && input["__parse_error"].as_str().is_some_and(|s| s.contains("1024-byte limit"))
    ));

    // 3. Non-streaming completion
    let ns_resp = client
        .complete(&[Message::user("hi")], None, &[])
        .await
        .unwrap();
    let ns_calls = ns_resp.tool_calls();
    assert_eq!(ns_calls.len(), 2);
    assert_eq!(ns_calls[0].id, "call_empty_ns");
    assert_eq!(ns_calls[0].name, "__invalid_tool_name__");
    assert_eq!(ns_calls[1].id, "call_huge_ns");
    assert_eq!(ns_calls[1].name, "__invalid_tool_name__");
}

#[tokio::test]
async fn fact_run_and_delegated_subtask_recover_from_malformed_tool_names_with_strict_durable_facts(
) {
    // Verify durable fact validation itself remains strictly enforced.
    for invalid in ["", &"Z".repeat(1025)] {
        let bad = ToolPreparedV1 {
            schema: TOOL_PREPARED_SCHEMA.into(),
            identity: ToolInvocationIdentityV1 {
                turn: 1,
                cycle: 0,
                tool_call_id: "call-1".into(),
                batch_index: 0,
                admission: None,
            },
            tool_name: invalid.into(),
            original_args_digest: format!("sha256:{}", "a".repeat(64)),
            effective_args_digest: format!("sha256:{}", "a".repeat(64)),
            recovery: ToolRecoveryPolicy::NeverReplay,
            baseline: None,
        };
        assert!(
            bad.validate().is_err(),
            "ToolPreparedV1::validate must remain strict for invalid tool name len={}",
            invalid.len()
        );
    }

    let workspace = tempfile::tempdir().unwrap();
    std::fs::write(workspace.path().join("target.txt"), "hello-from-target\n").unwrap();
    let huge_name = format!("secret_corrupt_blob_{}", "Q".repeat(2048));

    // Scripted sequence:
    // 1. Parent turn 1: emits empty + >1024-byte malformed tool names
    // 2. Parent turn 2: recovers and delegates to `task` subtask
    // 3. Subtask turn 1: emits empty + >1024-byte malformed tool names
    // 4. Subtask turn 2: recovers and reads target.txt
    // 5. Subtask turn 3: returns subtask answer
    // 6. Parent turn 3: returns final parent answer
    let server = ScriptedOpenAiServer::start(vec![
        (
            "text/event-stream".into(),
            sse_tool_calls(
                &[
                    ("parent_empty", "", "{}"),
                    ("parent_huge", &huge_name, "{}"),
                ],
                true,
            ),
        ),
        (
            "text/event-stream".into(),
            sse_tool_calls(
                &[(
                    "parent_delegate",
                    "task",
                    r#"{"description":"read target","prompt":"Read target.txt and report its content","agent":"general"}"#,
                )],
                true,
            ),
        ),
        (
            "text/event-stream".into(),
            sse_tool_calls(
                &[
                    ("child_empty", "", "{}"),
                    ("child_huge", &huge_name, "{}"),
                ],
                true,
            ),
        ),
        (
            "text/event-stream".into(),
            sse_tool_calls(
                &[("child_read", "read", r#"{"file_path":"target.txt"}"#)],
                true,
            ),
        ),
        (
            "text/event-stream".into(),
            sse_text_response("subtask-read: hello-from-target"),
        ),
        (
            "text/event-stream".into(),
            sse_text_response("parent-recovered-ok"),
        ),
    ])
    .await;

    let acl = format!(
        r#"
default_model = "mock/qwen-test"
providers "mock" {{
  protocol = "openai"
  base_url = "{}"
  api_key = "synthetic"
  models "qwen-test" {{}}
}}
"#,
        server.base_url
    );
    let config = CodeConfig::from_acl(&acl).unwrap();
    let agent = Agent::from_config(config).await.unwrap();
    let options = SessionOptions::new()
        .with_session_id("malformed-tool-name-e2e")
        .with_model("mock/qwen-test")
        .with_planning_mode(aster_core::PlanningMode::Disabled)
        .with_confirmation_manager(Arc::new(aster_core::hitl::AutoApproveConfirmation))
        .with_assistant_final_response(true)
        .with_manual_delegation_enabled(true);
    let session = agent
        .session_async(
            workspace.path().to_string_lossy().to_string(),
            Some(options),
        )
        .await
        .unwrap();

    let mut stream = session
        .stream_with_run("Inspect target.txt via a subtask.", None)
        .await
        .unwrap();
    let mut final_text = None;
    let mut errors = Vec::new();
    let mut tool_ends = Vec::new();
    tokio::time::timeout(Duration::from_secs(30), async {
        while let Some(event) = stream.events.recv().await {
            match event {
                AgentEvent::End { text, .. } => final_text = Some(text),
                AgentEvent::Error { message } => errors.push(message),
                AgentEvent::ToolEnd {
                    id,
                    name,
                    exit_code,
                    output,
                    ..
                } => tool_ends.push((id, name, exit_code, output)),
                _ => {}
            }
        }
    })
    .await
    .expect("run timed out");
    stream.worker.await.unwrap();

    assert!(errors.is_empty(), "unexpected run errors: {errors:?}");
    assert_eq!(final_text.as_deref(), Some("parent-recovered-ok"));

    // Verify paired recoverable ToolEnd events for both parent AND subtask malformed calls.
    let empty_ends = tool_ends
        .iter()
        .filter(|(_, name, code, out)| {
            name == "__invalid_tool_name__" && *code == 1 && out.contains("tool name was empty")
        })
        .count();
    let huge_ends = tool_ends
        .iter()
        .filter(|(_, name, code, out)| {
            name == "__invalid_tool_name__"
                && *code == 1
                && out.contains("exceeded the 1024-byte limit")
                && !out.contains("secret_corrupt_blob_")
        })
        .count();
    assert_eq!(
        empty_ends, 2,
        "expected paired ToolEnd for both parent and subtask empty tool names: {tool_ends:?}"
    );
    assert_eq!(
        huge_ends, 2,
        "expected paired ToolEnd for both parent and subtask oversized tool names: {tool_ends:?}"
    );

    // Verify durable fact logs on disk contain strictly valid ToolPreparedV1
    // records and never persist raw malformed tool names.
    let mut checked_prepared = 0usize;
    let mut stack = vec![workspace.path().join(".aster")];
    while let Some(dir) = stack.pop() {
        let Ok(entries) = std::fs::read_dir(&dir) else {
            continue;
        };
        for entry in entries.flatten() {
            let path = entry.path();
            if path.is_dir() {
                stack.push(path);
            } else if path.extension().and_then(|e| e.to_str()) == Some("jsonl") {
                let raw = std::fs::read_to_string(&path).unwrap();
                assert!(
                    !raw.contains("secret_corrupt_blob_"),
                    "raw malformed tool name leaked into durable fact log {}",
                    path.display()
                );
                for line in raw.lines() {
                    let fact: Value = serde_json::from_str(line).unwrap();
                    if fact["type"] == "tool.prepared" {
                        let prepared: ToolPreparedV1 =
                            serde_json::from_value(fact["payload"]["prepared"].clone()).unwrap();
                        prepared
                            .validate()
                            .expect("durable ToolPreparedV1 must validate");
                        checked_prepared += 1;
                    }
                }
            }
        }
    }
    assert!(
        checked_prepared >= 5,
        "expected parent + subtask durable tool.prepared facts, saw {checked_prepared}"
    );

    // Verify the model received paired tool-result messages (matching call_id) for parent and subtask.
    {
        let requests = server.requests.lock().unwrap();
        assert_eq!(
            requests.len(),
            6,
            "expected 6 LLM rounds (3 parent + 3 subtask)"
        );
        for turn_idx in [1usize, 3usize] {
            let messages = requests[turn_idx]["messages"].as_array().unwrap();
            let assistant = messages
                .iter()
                .find(|m| m["role"] == "assistant" && m["tool_calls"].is_array())
                .expect("assistant tool_calls message");
            let call_ids: Vec<&str> = assistant["tool_calls"]
                .as_array()
                .unwrap()
                .iter()
                .map(|c| c["id"].as_str().unwrap())
                .collect();
            let result_ids: Vec<&str> = messages
                .iter()
                .filter(|m| m["role"] == "tool")
                .map(|m| m["tool_call_id"].as_str().unwrap())
                .collect();
            assert_eq!(call_ids.len(), 2);
            assert_eq!(
                call_ids, result_ids,
                "call_id pairing must be preserved on round {turn_idx}"
            );
        }
    }
    session.close().await;
    agent.close().await;
}
