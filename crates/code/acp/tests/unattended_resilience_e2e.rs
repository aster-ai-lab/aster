//! Real `aster-acp` stdio end-to-end tests for provider and storage resilience:
//! 1. Unattended state root is isolated from `/tmp/aster-acp-*` cleanup globs.
//! 2. Deleting the active unattended state root mid-run fails closed with a
//!    typed terminal outcome (`fact_store_unavailable`), structured JSON-RPC
//!    error (-32042), non-empty diagnostics, and `terminalEvent=true`.
//! 3. Streaming malformed tool names (empty and >1024 bytes) recover cleanly in
//!    an unattended ACP run instead of aborting.
//! 4. Thinking-only Messages clients retain automatic tools during JSON repair.

use std::collections::VecDeque;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use serde_json::{json, Value};
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader, Lines};
use tokio::net::TcpListener;
use tokio::process::{Child, ChildStdin, ChildStdout};

struct ScriptedGateway {
    base_url: String,
    requests: Arc<Mutex<Vec<Value>>>,
}

impl ScriptedGateway {
    async fn start(responses: Vec<String>) -> Self {
        Self::with_status("200 OK", responses).await
    }

    async fn with_status(status: &'static str, responses: Vec<String>) -> Self {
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
                    let payload = queue
                        .lock()
                        .unwrap()
                        .pop_front()
                        .unwrap_or_else(|| sse_text_response("unexpected-extra-round"));
                    let content_type = if payload.starts_with('{') {
                        "application/json"
                    } else {
                        "text/event-stream"
                    };
                    let header = format!(
                        "HTTP/1.1 {status}\r\nContent-Type: {content_type}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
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

fn sse_tool_calls(calls: &[(&str, &str, &str)]) -> String {
    let mut out = String::new();
    for (index, (id, name, args)) in calls.iter().enumerate() {
        let chunk = json!({
            "id": "chatcmpl-acp",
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
        "id": "chatcmpl-acp",
        "object": "chat.completion.chunk",
        "model": "qwen-test",
        "choices": [{
            "index": 0,
            "delta": {},
            "finish_reason": "tool_calls"
        }],
        "usage": { "prompt_tokens": 12, "completion_tokens": 6, "total_tokens": 18 }
    });
    out.push_str(&format!("data: {finish}\n\ndata: [DONE]\n\n"));
    out
}

fn sse_text_response(text: &str) -> String {
    let chunk = json!({
        "id": "chatcmpl-acp",
        "object": "chat.completion.chunk",
        "model": "qwen-test",
        "choices": [{
            "index": 0,
            "delta": { "role": "assistant", "content": text },
            "finish_reason": null
        }]
    });
    let finish = json!({
        "id": "chatcmpl-acp",
        "object": "chat.completion.chunk",
        "model": "qwen-test",
        "choices": [{
            "index": 0,
            "delta": {},
            "finish_reason": "stop"
        }],
        "usage": { "prompt_tokens": 12, "completion_tokens": 6, "total_tokens": 18 }
    });
    format!("data: {chunk}\n\ndata: {finish}\n\ndata: [DONE]\n\n")
}

struct AcpAgent {
    child: Child,
    input: ChildStdin,
    output: Lines<BufReader<ChildStdout>>,
    seen: Vec<Value>,
}

impl AcpAgent {
    fn launch(home: &Path, workspace: &Path, config: &Path, result_file: &Path) -> Self {
        Self::start(home, workspace, config, Some(result_file))
    }

    fn start(home: &Path, workspace: &Path, config: &Path, result_file: Option<&Path>) -> Self {
        let mut cmd = tokio::process::Command::new(env!("CARGO_BIN_EXE_aster-acp"));
        let tmp = home.join("tmp");
        std::fs::create_dir_all(&tmp).unwrap();
        if let Some(result_file) = result_file {
            cmd.arg("--unattended")
                .arg("--no-goal-continuation")
                .arg("--engineering-policy")
                .arg("none")
                .arg("--max-execution-ms")
                .arg("30000")
                .arg("--result-file")
                .arg(result_file);
        }
        cmd.current_dir(workspace)
            .arg("--cwd")
            .arg(workspace)
            .arg("--config")
            .arg(config)
            .env_clear()
            .env("PATH", std::env::var_os("PATH").unwrap_or_default())
            .env("HOME", home)
            .env("TMPDIR", tmp)
            .env("XDG_STATE_HOME", home.join(".local/state"))
            .env("ASTER_HOME", home.join(".aster-home"))
            .env("ASTER_STATE_HOME", home.join(".aster-state"))
            .env("ASTER_LOG_DIR", home.join(".aster-logs"))
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .kill_on_drop(true);
        // Winsock resolves providers under SystemRoot even for loopback connections.
        #[cfg(windows)]
        cmd.env(
            "SystemRoot",
            std::env::var_os("SystemRoot").expect("Windows SystemRoot"),
        );
        let mut child = cmd.spawn().unwrap();
        Self {
            input: child.stdin.take().unwrap(),
            output: BufReader::new(child.stdout.take().unwrap()).lines(),
            child,
            seen: Vec::new(),
        }
    }

    async fn rpc(&mut self, request: Value) -> Value {
        let id = request["id"].clone();
        self.input
            .write_all(format!("{request}\n").as_bytes())
            .await
            .unwrap();
        self.input.flush().await.unwrap();
        tokio::time::timeout(Duration::from_secs(30), async {
            loop {
                let line = self
                    .output
                    .next_line()
                    .await
                    .unwrap()
                    .expect("ACP stdout ended unexpectedly");
                let value: Value = serde_json::from_str(&line).unwrap();
                self.seen.push(value.clone());
                if value.get("method").is_none() && value["id"] == id {
                    return value;
                }
            }
        })
        .await
        .expect("ACP RPC timed out")
    }
}

fn write_config(path: &Path, base_url: &str) {
    std::fs::write(
        path,
        format!(
            r#"
default_model = "mock/qwen-test"
import_accounts = []
project_doc_max_bytes = 0
providers "mock" {{
  protocol = "openai"
  base_url = "{base_url}"
  api_key = "synthetic"
  models "qwen-test" {{}}
}}
"#
        ),
    )
    .unwrap();
}

#[cfg(unix)]
fn unattended_runs_parent(home: &Path) -> PathBuf {
    #[cfg(target_os = "macos")]
    {
        home.join("Library/Application Support/Aster/State/unattended-runs")
    }
    #[cfg(not(target_os = "macos"))]
    {
        home.join(".local/state/aster/unattended-runs")
    }
}

#[cfg(unix)]
#[tokio::test]
async fn unattended_state_root_survives_tmp_aster_acp_glob_cleanup() {
    let root = tempfile::tempdir().unwrap();
    let home = root.path().join("home");
    let workspace = root.path().join("workspace");
    std::fs::create_dir_all(&home).unwrap();
    std::fs::create_dir_all(&workspace).unwrap();
    let stale = home.join("tmp/aster-acp-stale");
    std::fs::create_dir_all(&stale).unwrap();
    std::fs::write(workspace.join("note.txt"), "state-root-intact\n").unwrap();
    let result_file = root.path().join("aster.result.json");

    let gateway = ScriptedGateway::start(vec![
        sse_tool_calls(&[(
            "call_cleanup",
            "bash",
            r#"{"command":"rm -rf ../home/tmp/aster-acp-* && cat note.txt"}"#,
        )]),
        sse_text_response("cleanup-completed"),
    ])
    .await;
    let config = root.path().join("config.acl");
    write_config(&config, &gateway.base_url);

    let mut agent = AcpAgent::launch(&home, &workspace, &config, &result_file);
    let init = agent
        .rpc(json!({"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":1,"clientCapabilities":{}}}))
        .await;
    assert!(init.get("result").is_some(), "{init}");
    let opened = agent
        .rpc(json!({"jsonrpc":"2.0","id":2,"method":"session/new","params":{"cwd":workspace,"mcpServers":[]}}))
        .await;
    let session_id = opened["result"]["sessionId"].as_str().unwrap().to_string();

    let prompt = agent
        .rpc(json!({
            "jsonrpc":"2.0",
            "id":3,
            "method":"session/prompt",
            "params":{"sessionId":session_id,"prompt":[{"type":"text","text":"Clean up temp files and read note.txt."}]}
        }))
        .await;
    assert_eq!(prompt["result"]["stopReason"], "end_turn", "{prompt}");

    let report: Value = serde_json::from_slice(&std::fs::read(&result_file).unwrap()).unwrap();
    assert_eq!(report["outcome"], "succeeded", "{report}");
    assert_eq!(report["reason"], "agent_end", "{report}");
    assert_eq!(report["terminalEvent"], true, "{report}");
    assert_eq!(report["exitCode"], 0, "{report}");
    assert!(!stale.exists(), "cleanup must run");
    assert!(
        !workspace.join(".aster").exists(),
        "unattended run must not pollute the graded workspace"
    );
    assert!(
        unattended_runs_parent(&home).is_dir(),
        "unattended state root must live under the isolated home state parent"
    );

    agent.child.kill().await.unwrap();
    let _ = agent.child.wait().await;
}

#[cfg(unix)]
#[tokio::test]
async fn unattended_fact_store_deletion_fails_closed_with_typed_terminal_outcome() {
    let root = tempfile::tempdir().unwrap();
    let home = root.path().join("home");
    let workspace = root.path().join("workspace");
    std::fs::create_dir_all(&home).unwrap();
    std::fs::create_dir_all(&workspace).unwrap();
    let result_file = root.path().join("aster.result.json");
    let state_parent = unattended_runs_parent(&home);

    // Tool 1 deletes the active unattended state root mid-run (simulating Issue #404).
    let delete_cmd = format!(
        "rm -rf '../home/{}'",
        state_parent.strip_prefix(&home).unwrap().display()
    );
    let delete_args = json!({ "command": delete_cmd }).to_string();
    let gateway = ScriptedGateway::start(vec![
        sse_tool_calls(&[("call_delete_store", "bash", &delete_args)]),
        sse_text_response("MUST_NEVER_BE_REACHED"),
    ])
    .await;
    let config = root.path().join("config.acl");
    write_config(&config, &gateway.base_url);

    let mut agent = AcpAgent::launch(&home, &workspace, &config, &result_file);
    let _ = agent
        .rpc(json!({"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":1,"clientCapabilities":{}}}))
        .await;
    let opened = agent
        .rpc(json!({"jsonrpc":"2.0","id":2,"method":"session/new","params":{"cwd":workspace,"mcpServers":[]}}))
        .await;
    let session_id = opened["result"]["sessionId"].as_str().unwrap().to_string();

    let prompt = agent
        .rpc(json!({
            "jsonrpc":"2.0",
            "id":3,
            "method":"session/prompt",
            "params":{"sessionId":session_id,"prompt":[{"type":"text","text":"Run cleanup."}]}
        }))
        .await;

    // Must fail closed with typed JSON-RPC error (-32042), NOT opaque Internal error (-32603).
    assert_eq!(prompt["error"]["code"], -32042, "{prompt}");
    assert_eq!(
        prompt["error"]["message"], "Durable fact store unavailable",
        "{prompt}"
    );
    assert_eq!(
        prompt["error"]["data"]["code"], "fact_store_unavailable",
        "{prompt}"
    );
    assert_eq!(prompt["error"]["data"]["retryable"], false, "{prompt}");
    assert!(
        prompt["error"]["data"]["message"]
            .as_str()
            .is_some_and(|m| m.contains("fact store unavailable")),
        "{prompt}"
    );

    // Typed terminal outcome notification must have been emitted on the ACP stream.
    let saw_terminal_outcome = agent.seen.iter().any(|msg| {
        msg["method"] == "_aster/turn/outcome"
            && msg["params"]["outcome"]["terminal"] == "fact_store_unavailable"
            && msg["params"]["outcome"]["status"] == "failed"
    });
    assert!(
        saw_terminal_outcome,
        "expected typed aster/turn/outcome notification, saw: {:?}",
        agent.seen
    );

    // Persisted unattended result record must carry typed reason, terminalEvent=true, and diagnostics.
    let report: Value = serde_json::from_slice(&std::fs::read(&result_file).unwrap()).unwrap();
    assert_eq!(report["outcome"], "failed", "{report}");
    assert_eq!(report["reason"], "fact_store_unavailable", "{report}");
    assert_eq!(report["terminalEvent"], true, "{report}");
    assert_eq!(report["exitCode"], 1, "{report}");
    assert!(
        report["lastError"]
            .as_str()
            .is_some_and(|m| m.contains("fact store unavailable")),
        "{report}"
    );

    // Must NOT continue silently to Round 2 after the fact store disappeared.
    assert_eq!(
        gateway.requests.lock().unwrap().len(),
        1,
        "must fail closed immediately without calling model again after store loss"
    );

    agent.child.kill().await.unwrap();
    let _ = agent.child.wait().await;
}

#[tokio::test]
async fn unattended_acp_recovers_from_streaming_malformed_tool_names() {
    let root = tempfile::tempdir().unwrap();
    let home = root.path().join("home");
    let workspace = root.path().join("workspace");
    std::fs::create_dir_all(&home).unwrap();
    std::fs::create_dir_all(&workspace).unwrap();
    std::fs::write(workspace.join("check.txt"), "malformed-recovered\n").unwrap();
    let result_file = root.path().join("aster.result.json");
    let huge_name = format!("raw_garbage_name_{}", "M".repeat(2048));

    let gateway = ScriptedGateway::start(vec![
        sse_tool_calls(&[
            ("call_bad_empty", "", "{}"),
            ("call_bad_huge", &huge_name, "{}"),
        ]),
        sse_tool_calls(&[("call_good_read", "read", r#"{"file_path":"check.txt"}"#)]),
        sse_text_response("recovered-after-malformed-tool-names"),
    ])
    .await;
    let config = root.path().join("config.acl");
    write_config(&config, &gateway.base_url);

    let mut agent = AcpAgent::launch(&home, &workspace, &config, &result_file);
    let _ = agent
        .rpc(json!({"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":1,"clientCapabilities":{}}}))
        .await;
    let opened = agent
        .rpc(json!({"jsonrpc":"2.0","id":2,"method":"session/new","params":{"cwd":workspace,"mcpServers":[]}}))
        .await;
    let session_id = opened["result"]["sessionId"].as_str().unwrap().to_string();

    let prompt = agent
        .rpc(json!({
            "jsonrpc":"2.0",
            "id":3,
            "method":"session/prompt",
            "params":{"sessionId":session_id,"prompt":[{"type":"text","text":"Read check.txt."}]}
        }))
        .await;
    assert_eq!(prompt["result"]["stopReason"], "end_turn", "{prompt}");

    let report: Value = serde_json::from_slice(&std::fs::read(&result_file).unwrap()).unwrap();
    assert_eq!(report["outcome"], "succeeded", "{report}");
    assert_eq!(report["reason"], "agent_end", "{report}");
    assert_eq!(report["terminalEvent"], true, "{report}");
    assert_eq!(report["exitCode"], 0, "{report}");
    assert!(
        report["successfulToolCalls"].as_u64().unwrap_or(0) >= 1,
        "{report}"
    );
    // Raw oversized malformed tool name must never appear in ACP wire notifications.
    let wire_dump = serde_json::to_string(&agent.seen).unwrap();
    assert!(
        !wire_dump.contains("raw_garbage_name_"),
        "raw oversized tool name leaked into ACP wire notifications"
    );

    agent.child.kill().await.unwrap();
    let _ = agent.child.wait().await;
}

fn messages_sse(call: Option<(&str, &str)>, output: &str) -> String {
    let (block, delta, stop) = match call {
        Some((id, name)) => (
            json!({"type":"tool_use","id":id,"name":name,"input":{}}),
            json!({"type":"input_json_delta","partial_json":output}),
            "tool_use",
        ),
        None => (
            json!({"type":"text","text":""}),
            json!({"type":"text_delta","text":output}),
            "end_turn",
        ),
    };
    [
        json!({"type":"message_start","message":{"id":"msg","model":"k3.1-pro","usage":{"input_tokens":5,"output_tokens":0}}}),
        json!({"type":"content_block_start","index":0,"content_block":block}),
        json!({"type":"content_block_delta","index":0,"delta":delta}),
        json!({"type":"content_block_stop","index":0}),
        json!({"type":"message_delta","delta":{"stop_reason":stop},"usage":{"output_tokens":3}}),
        json!({"type":"message_stop"})
    ].into_iter().map(|event| format!("event: {}\ndata: {event}\n\n",event["type"].as_str().unwrap())).collect()
}

#[tokio::test]
async fn kimi_thinking_allows_real_tools_and_nested_structured_repair() {
    let root = tempfile::tempdir().unwrap();
    let home = root.path().join("home");
    let workspace = root.path().join("workspace");
    std::fs::create_dir_all(&home).unwrap();
    std::fs::create_dir_all(&workspace).unwrap();
    std::fs::write(workspace.join("check.txt"), "fixture-reading-27").unwrap();
    let reply = |object: Value| {
        json!({
            "type":"message", "role":"assistant", "model":"k3.1-pro", "id":"nested",
            "content":[{"type":"text","text":object.to_string()}],
            "stop_reason":"end_turn", "usage":{"input_tokens":5,"output_tokens":3}
        })
        .to_string()
    };
    let generate = json!({
        "prompt": "Return the measurement",
        "schema": {
            "type": "object",
            "required": ["measurement"],
            "properties": {"measurement": {"type": "integer"}}
        },
        "mode": "tool",
        "max_repair_attempts": 1
    });
    let gateway = ScriptedGateway::start(vec![
        messages_sse(
            Some(("plan1", "update_plan")),
            r#"{"plan":[{"step":"Read fixture","status":"in_progress"}]}"#,
        ),
        messages_sse(Some(("read1", "read")), r#"{"file_path":"check.txt"}"#),
        messages_sse(Some(("object1", "generate_object")), &generate.to_string()),
        reply(json!({"measurement":"invalid"})),
        reply(json!({"measurement":27})),
        reply(json!({"intent":"Explore"})),
        messages_sse(None, "The measurement is 27."),
    ])
    .await;
    let (agent, prompt) = kimi_prompt(root.path(), &home, &workspace, &gateway).await;
    assert_eq!(prompt["result"]["stopReason"], "end_turn", "{prompt}");
    assert!(agent
        .seen
        .iter()
        .any(|event| event["params"]["update"]["content"]["text"] == "The measurement is 27."));
    let requests = gateway.requests.lock().unwrap();
    assert_eq!(requests.len(), 7);
    for (round, body) in requests.iter().enumerate() {
        assert_eq!(body["model"], "k3.1-pro");
        assert_eq!(
            body["stream"].as_bool().unwrap_or(false),
            !matches!(round, 3..=5)
        );
        assert_ne!(body["thinking"]["type"], "disabled");
        assert!(body.get("tool_choice").is_none());
    }
    for body in &requests[3..5] {
        assert!(body.get("tools").is_none());
        assert!(body["messages"].to_string().contains("measurement"));
    }
    assert!(requests[5]["messages"].to_string().contains("intent"));
    assert!(requests[5].get("tools").is_none());
    for (index, name, text) in [
        (1, "update_plan", "Read fixture"),
        (2, "read", "fixture-reading-27"),
        (6, "generate_object", "27"),
    ] {
        // Core assigns canonical IDs before replaying a tool/result pair.
        let mut blocks = requests[index]["messages"]
            .as_array()
            .unwrap()
            .iter()
            .flat_map(|m| m["content"].as_array().into_iter().flatten());
        let call = blocks
            .find(|b| b["type"] == "tool_use" && b["name"] == name)
            .unwrap();
        let id = call["id"].as_str().unwrap();
        let result = blocks
            .find(|b| b["type"] == "tool_result" && b["tool_use_id"] == id)
            .unwrap();
        assert_ne!(result["is_error"], true, "{result}");
        let content = result["content"].as_str().unwrap();
        assert!(content.contains(text), "{result}");
        if name == "generate_object" {
            let (_, payload) = content.split_once('\n').unwrap();
            let output: Value = serde_json::from_str(payload).unwrap();
            assert_eq!(output["repair_rounds"], 1);
            assert_eq!(output["mode_used"], "prompt");
            assert_eq!(output["object"], json!({"measurement":27}));
        }
    }
}

async fn kimi_prompt(
    root: &Path,
    home: &Path,
    workspace: &Path,
    gateway: &ScriptedGateway,
) -> (AcpAgent, Value) {
    let config = root.join("config.acl");
    std::fs::write(
        &config,
        format!(
            r#"
default_model = "mock/k3.1-pro"
import_accounts = []
project_doc_max_bytes = 0
providers "mock" {{
  protocol = "anthropic"
  base_url = "{}"
  api_key = "synthetic"
  models "k3.1-pro" {{}}
}}
"#,
            gateway.base_url
        ),
    )
    .unwrap();
    let mut agent = AcpAgent::start(home, workspace, &config, None);
    agent.rpc(json!({"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":1,"clientCapabilities":{}}})).await;
    let opened = agent.rpc(json!({"jsonrpc":"2.0","id":2,"method":"session/new","params":{"cwd":workspace,"mcpServers":[]}})).await;
    let prompt = agent.rpc(json!({"jsonrpc":"2.0","id":3,"method":"session/prompt","params":{"sessionId":opened["result"]["sessionId"],"prompt":[{"type":"text","text":"Read check.txt and report its measurement."}]}})).await;
    agent.child.kill().await.unwrap();
    let _ = agent.child.wait().await;
    (agent, prompt)
}

#[tokio::test]
async fn kimi_thinking_provider_rejection_is_typed_and_not_replayed() {
    let root = tempfile::tempdir().unwrap();
    let home = root.path().join("home");
    let workspace = root.path().join("workspace");
    std::fs::create_dir_all(&home).unwrap();
    std::fs::create_dir_all(&workspace).unwrap();
    let gateway = ScriptedGateway::with_status("400 Bad Request", vec![
        json!({"type":"error","error":{"type":"invalid_request_error","message":"synthetic-private-body"}}).to_string()
    ]).await;
    let (agent, prompt) = kimi_prompt(root.path(), &home, &workspace, &gateway).await;
    assert_eq!(gateway.requests.lock().unwrap().len(), 1);
    let data = &prompt["error"]["data"];
    assert_eq!(data["code"], "provider_request_rejected", "{prompt}");
    assert_eq!(data["http_status"], 400);
    assert_eq!(data["phase"], "model_request");
    assert_eq!(data["retryable"], false);
    assert!(!prompt.to_string().contains("synthetic-private-body"));
    assert!(!serde_json::to_string(&agent.seen)
        .unwrap()
        .contains("synthetic-private-body"));
}
