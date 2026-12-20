//! Real-binary stdio E2E test for interactive confirmation timeout lifecycle
//! across Aster Core and Aster ACP (issue #394 backend/protocol foundation).
//!
//! Spawns the shipped `aster-acp` binary with an isolated local HTTP mock LLM:
//! 1. Opens a session with `_meta["aster/confirmationTimeoutSecs"] = 1`.
//! 2. Verifies `session/request_permission` carries authoritative timeout metadata,
//!    unanswered asks fail closed without executing the guarded tool, and ACP emits
//!    `ToolCallUpdate(Failed)` carrying `_meta["aster/confirmationTimedOut"]`.
//! 3. Live-reconfigures the same session via `aster/session/confirmation_timeout`
//!    to `0` (`neverExpires: true`), retries on a follow-up turn, waits past the
//!    old 1s deadline, approves, and verifies the tool executes cleanly.

use std::cell::RefCell;
use std::io::{Read, Write};
use std::net::{SocketAddr, TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::rc::Rc;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use agent_client_protocol as acp;
use async_trait::async_trait;
use serde_json::{json, Value};
use tokio_util::compat::{TokioAsyncReadCompatExt, TokioAsyncWriteCompatExt};

const MODEL_ID: &str = "mock/gpt";

fn spawn_mock_llm(tool_results: Arc<Mutex<Vec<String>>>) -> SocketAddr {
    let listener = TcpListener::bind("127.0.0.1:0").expect("bind mock llm");
    let addr = listener.local_addr().expect("mock addr");
    std::thread::spawn(move || {
        for stream in listener.incoming() {
            let Ok(mut stream) = stream else { continue };
            let tool_results = Arc::clone(&tool_results);
            std::thread::spawn(move || {
                let _ = stream.set_read_timeout(Some(Duration::from_secs(20)));
                if let Some(body) = read_http_body(&mut stream) {
                    let _ = write_http(&mut stream, &decide(&body, &tool_results));
                }
            });
        }
    });
    addr
}

fn read_http_body(stream: &mut TcpStream) -> Option<String> {
    let mut buf = Vec::new();
    let mut tmp = [0_u8; 8192];
    let header_end = loop {
        let n = stream.read(&mut tmp).ok()?;
        if n == 0 {
            return None;
        }
        buf.extend_from_slice(&tmp[..n]);
        if let Some(pos) = buf.windows(4).position(|window| window == b"\r\n\r\n") {
            break pos + 4;
        }
    };
    let headers = String::from_utf8_lossy(&buf[..header_end]).to_ascii_lowercase();
    let length = headers
        .lines()
        .find_map(|line| line.strip_prefix("content-length:"))
        .and_then(|value| value.trim().parse::<usize>().ok())
        .unwrap_or(0);
    while buf.len() < header_end + length {
        let n = stream.read(&mut tmp).ok()?;
        if n == 0 {
            break;
        }
        buf.extend_from_slice(&tmp[..n]);
    }
    let end = (header_end + length).min(buf.len());
    Some(String::from_utf8_lossy(&buf[header_end..end]).into_owned())
}

fn write_http(stream: &mut TcpStream, body: &str) -> std::io::Result<()> {
    let content_type = if body.starts_with("data:") {
        "text/event-stream"
    } else {
        "application/json"
    };
    let header = format!(
        "HTTP/1.1 200 OK\r\nContent-Type: {content_type}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        body.len()
    );
    stream.write_all(header.as_bytes())?;
    stream.write_all(body.as_bytes())?;
    stream.flush()
}

fn reply(delta: Value, finish: &str, streaming: bool) -> String {
    if !streaming {
        let mut message = delta;
        message["role"] = "assistant".into();
        return json!({
            "id": "cmpl",
            "object": "chat.completion",
            "choices": [{ "index": 0, "message": message, "finish_reason": finish }],
            "usage": { "prompt_tokens": 1, "completion_tokens": 1, "total_tokens": 2 }
        })
        .to_string();
    }
    let chunk = json!({ "choices": [{ "delta": delta }] });
    let done = json!({ "choices": [{ "delta": {}, "finish_reason": finish }] });
    format!("data: {chunk}\n\ndata: {done}\n\ndata: [DONE]\n\n")
}

fn message_text(message: &Value) -> String {
    match &message["content"] {
        Value::String(text) => text.clone(),
        Value::Array(parts) => parts
            .iter()
            .filter_map(|part| part["text"].as_str())
            .collect::<Vec<_>>()
            .join(""),
        _ => String::new(),
    }
}

fn decide(raw: &str, tool_results: &Arc<Mutex<Vec<String>>>) -> String {
    let parsed: Value = serde_json::from_str(raw).unwrap_or(Value::Null);
    let streaming = parsed["stream"].as_bool().unwrap_or(false);
    let messages = parsed["messages"].as_array().cloned().unwrap_or_default();
    let last_user_pos = messages
        .iter()
        .rposition(|m| m["role"] == "user")
        .unwrap_or(0);
    let recent_tools: Vec<String> = messages[last_user_pos..]
        .iter()
        .filter(|m| m["role"] == "tool")
        .map(message_text)
        .collect();
    if !recent_tools.is_empty() {
        tool_results
            .lock()
            .expect("tool_results")
            .extend(recent_tools);
        return reply(json!({ "content": "turn settled" }), "stop", streaming);
    }
    let turn_index = messages.iter().filter(|m| m["role"] == "user").count();
    let call_id = format!("call_write_{turn_index}");
    let args = json!({
        "file_path": "created_by_tool.txt",
        "content": "approved after retry\n"
    })
    .to_string();
    let call = json!({
        "content": null,
        "tool_calls": [{
            "index": 0,
            "id": call_id,
            "type": "function",
            "function": { "name": "write", "arguments": args }
        }]
    });
    reply(call, "tool_calls", streaming)
}

#[derive(Clone, Copy)]
enum PermissionBehavior {
    StallBeyondTimeout,
    WaitTwoSecondsThenApprove,
}

struct RecordingClient {
    behavior: Rc<RefCell<PermissionBehavior>>,
    permission_metas: Rc<RefCell<Vec<Option<Value>>>>,
    timeout_notifications: Rc<RefCell<Vec<Value>>>,
    failed_tool_texts: Rc<RefCell<Vec<String>>>,
}

#[async_trait(?Send)]
impl acp::Client for RecordingClient {
    async fn request_permission(
        &self,
        args: acp::RequestPermissionRequest,
    ) -> Result<acp::RequestPermissionResponse, acp::Error> {
        let timeout_meta = args
            .meta
            .as_ref()
            .and_then(|meta| meta.get("aster/confirmationTimeout"))
            .cloned();
        self.permission_metas.borrow_mut().push(timeout_meta);
        let mode = *self.behavior.borrow();
        match mode {
            PermissionBehavior::StallBeyondTimeout => {
                // Stall long enough for the 1s server-side timeout to fire first.
                tokio::time::sleep(Duration::from_secs(5)).await;
                Ok(acp::RequestPermissionResponse::new(
                    acp::RequestPermissionOutcome::Cancelled,
                ))
            }
            PermissionBehavior::WaitTwoSecondsThenApprove => {
                // Sleep past the earlier 1s timeout to prove neverExpires holds open.
                tokio::time::sleep(Duration::from_millis(1600)).await;
                Ok(acp::RequestPermissionResponse::new(
                    acp::RequestPermissionOutcome::Selected(acp::SelectedPermissionOutcome::new(
                        acp::PermissionOptionId::new("allow-once"),
                    )),
                ))
            }
        }
    }

    async fn session_notification(&self, args: acp::SessionNotification) -> Result<(), acp::Error> {
        if let Some(timed_out) = args
            .meta
            .as_ref()
            .and_then(|meta| meta.get("aster/confirmationTimedOut"))
        {
            self.timeout_notifications
                .borrow_mut()
                .push(timed_out.clone());
        }
        if let acp::SessionUpdate::ToolCallUpdate(update) = &args.update {
            if update.fields.status == Some(acp::ToolCallStatus::Failed) {
                if let Some(content) = &update.fields.content {
                    for block in content {
                        if let acp::ToolCallContent::Content(inner) = block {
                            if let acp::ContentBlock::Text(text) = &inner.content {
                                self.failed_tool_texts.borrow_mut().push(text.text.clone());
                            }
                        }
                    }
                }
            }
        }
        Ok(())
    }
}

fn isolate(root: &Path, label: &str) -> PathBuf {
    let path = root.join(label);
    std::fs::create_dir_all(&path).expect("temp dir");
    path
}

#[tokio::test]
async fn real_aster_acp_stdio_confirmation_timeout_and_live_never_reconfigure_e2e() {
    let tool_results = Arc::new(Mutex::new(Vec::new()));
    let addr = spawn_mock_llm(Arc::clone(&tool_results));

    let root = tempfile::tempdir().expect("root");
    let workspace = isolate(root.path(), "workspace");
    let outside = isolate(root.path(), "outside");
    let config = outside.join("config.acl");
    std::fs::write(
        &config,
        format!(
            r#"
providers "mock" {{
  base_url = "http://{addr}/v1"
  api_key = "test"
  models "gpt" {{
  }}
}}
default_model = "{MODEL_ID}"
"#
        ),
    )
    .expect("acl");

    let home = isolate(root.path(), "home");
    let state = isolate(root.path(), "state");
    let tmp = isolate(root.path(), "tmp");

    let bin = PathBuf::from(env!("CARGO_BIN_EXE_aster-acp"));
    let mut child = tokio::process::Command::new(bin)
        .arg("--cwd")
        .arg(&workspace)
        .env("ASTER_CONFIG", &config)
        .env("ASTER_STATE_HOME", &state)
        .env("ASTER_DISABLE_GROK_ACCOUNT", "1")
        .env("ASTER_DISABLE_CURSOR_ACCOUNT", "1")
        .env("XAI_API_KEY", "sk-dummy-not-a-model")
        .env("HOME", &home)
        .env("GROK_HOME", home.join("grok"))
        .env("TMPDIR", &tmp)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .kill_on_drop(true)
        .spawn()
        .expect("spawn aster-acp");

    let stdout = child.stdout.take().expect("stdout").compat();
    let stdin = child.stdin.take().expect("stdin").compat_write();

    let local = tokio::task::LocalSet::new();
    local
        .run_until(async {
            let behavior = Rc::new(RefCell::new(PermissionBehavior::StallBeyondTimeout));
            let permission_metas = Rc::new(RefCell::new(Vec::new()));
            let timeout_notifications = Rc::new(RefCell::new(Vec::new()));
            let failed_tool_texts = Rc::new(RefCell::new(Vec::new()));

            let client = RecordingClient {
                behavior: Rc::clone(&behavior),
                permission_metas: Rc::clone(&permission_metas),
                timeout_notifications: Rc::clone(&timeout_notifications),
                failed_tool_texts: Rc::clone(&failed_tool_texts),
            };
            let (conn, io) = acp::ClientSideConnection::new(client, stdin, stdout, |fut| {
                tokio::task::spawn_local(fut);
            });
            let io_task = tokio::task::spawn_local(io);

            acp::Agent::initialize(
                &conn,
                acp::InitializeRequest::new(acp::ProtocolVersion::LATEST),
            )
            .await
            .expect("initialize");

            // 1. Open session with 1-second confirmation timeout via _meta.
            let opened = acp::Agent::new_session(
                &conn,
                acp::NewSessionRequest::new(&workspace).meta(
                    json!({
                        "asterEngineering": {"policy": "none"},
                        "aster/confirmationTimeoutSecs": 1
                    })
                    .as_object()
                    .unwrap()
                    .clone(),
                ),
            )
            .await
            .expect("new_session");
            let session_id = opened.session_id;

            // 2. First turn: client stalls; 1s timeout expires, emits structured notification,
            //    and the guarded write MUST NOT touch disk.
            let turn1 = tokio::time::timeout(
                Duration::from_secs(15),
                acp::Agent::prompt(
                    &conn,
                    acp::PromptRequest::new(
                        session_id.clone(),
                        vec![acp::ContentBlock::Text(acp::TextContent::new(
                            "Create created_by_tool.txt",
                        ))],
                    ),
                ),
            )
            .await
            .expect("turn 1 settles")
            .expect("turn 1 ok");
            assert_eq!(turn1.stop_reason, acp::StopReason::EndTurn);
            assert!(
                !workspace.join("created_by_tool.txt").exists(),
                "timed-out write tool must NOT execute"
            );
            assert_eq!(
                permission_metas.borrow().as_slice(),
                &[Some(json!({"timeoutSecs": 1, "neverExpires": false}))]
            );
            let timeouts = timeout_notifications.borrow().clone();
            assert_eq!(timeouts.len(), 1, "expected 1 confirmationTimedOut update");
            assert_eq!(timeouts[0]["toolName"], "write");
            assert_eq!(timeouts[0]["timeoutSecs"], 1);
            assert_eq!(timeouts[0]["reason"], "permission_timeout");
            assert!(
                timeouts[0]["message"]
                    .as_str()
                    .unwrap_or_default()
                    .contains("timed out after 1 second"),
                "unexpected timeout message: {}",
                timeouts[0]
            );
            let failed = failed_tool_texts.borrow().clone();
            assert!(
                failed
                    .iter()
                    .any(|text| text.contains("timed out after 1 second")),
                "failed ToolCallUpdate must name the timeout reason: {failed:?}"
            );

            // 3. Reconfigure the SAME live session to never expire (0) via ext_method.
            let raw_params = serde_json::value::to_raw_value(&json!({
                "sessionId": session_id.0.as_ref(),
                "timeoutSecs": 0
            }))
            .unwrap();
            let ext_resp = acp::Agent::ext_method(
                &conn,
                acp::ExtRequest::new("aster/session/confirmation_timeout", raw_params.into()),
            )
            .await
            .expect("set confirmation timeout to never");
            let ext_json: Value = serde_json::from_str(ext_resp.0.get()).expect("ext json");
            assert_eq!(ext_json["result"]["timeoutSecs"], Value::Null);
            assert_eq!(ext_json["result"]["neverExpires"], true);

            // 4. Follow-up retry turn: client waits 1.6s (> old 1s timeout) then approves;
            //    write succeeds and creates the file on disk.
            *behavior.borrow_mut() = PermissionBehavior::WaitTwoSecondsThenApprove;
            let turn2 = tokio::time::timeout(
                Duration::from_secs(15),
                acp::Agent::prompt(
                    &conn,
                    acp::PromptRequest::new(
                        session_id.clone(),
                        vec![acp::ContentBlock::Text(acp::TextContent::new(
                            "Continue and retry creating created_by_tool.txt",
                        ))],
                    ),
                ),
            )
            .await
            .expect("turn 2 settles")
            .expect("turn 2 ok");
            assert_eq!(turn2.stop_reason, acp::StopReason::EndTurn);
            assert_eq!(
                permission_metas.borrow().as_slice(),
                &[
                    Some(json!({"timeoutSecs": 1, "neverExpires": false})),
                    Some(json!({"timeoutSecs": null, "neverExpires": true})),
                ]
            );
            assert_eq!(
                std::fs::read_to_string(workspace.join("created_by_tool.txt")).unwrap(),
                "approved after retry\n"
            );

            io_task.abort();
            let _ = io_task.await;
        })
        .await;
}
