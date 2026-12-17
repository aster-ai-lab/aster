//! Hermetic end-to-end resilience tests for `/goal` lifecycle against the
//! real `aster-acp` binary over ACP stdio + local loopback HTTP/SSE mock.

#[path = "support/binaries.rs"]
mod binaries;

use std::cell::RefCell;
use std::io::{Read, Write};
use std::net::{SocketAddr, TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::rc::Rc;
use std::sync::{
    atomic::{AtomicBool, Ordering},
    Arc, Mutex,
};
use std::time::{Duration, Instant};

use agent_client_protocol as acp;
use async_trait::async_trait;
use tokio_util::compat::{TokioAsyncReadCompatExt, TokioAsyncWriteCompatExt};

const MODEL_ID: &str = "anthropic/claude-sonnet-4-20250514";

#[derive(Clone, Default)]
struct RecordingClient {
    chunks: Rc<RefCell<Vec<String>>>,
}

impl RecordingClient {
    fn streamed_text(&self) -> String {
        self.chunks.borrow().concat()
    }

    fn clear(&self) {
        self.chunks.borrow_mut().clear();
    }
}

#[async_trait(?Send)]
impl acp::Client for RecordingClient {
    async fn request_permission(
        &self,
        _args: acp::RequestPermissionRequest,
    ) -> Result<acp::RequestPermissionResponse, acp::Error> {
        Ok(acp::RequestPermissionResponse::new(
            acp::RequestPermissionOutcome::Selected(acp::SelectedPermissionOutcome::new(
                acp::PermissionOptionId::new("allow-once"),
            )),
        ))
    }

    async fn session_notification(&self, args: acp::SessionNotification) -> Result<(), acp::Error> {
        if let acp::SessionUpdate::AgentMessageChunk(chunk) = &args.update {
            if let acp::ContentBlock::Text(text) = &chunk.content {
                self.chunks.borrow_mut().push(text.text.clone());
            }
        }
        Ok(())
    }
}

struct AgentProc {
    child: tokio::process::Child,
    conn: Rc<acp::ClientSideConnection>,
    client: RecordingClient,
}

impl Drop for AgentProc {
    fn drop(&mut self) {
        let _ = self.child.start_kill();
    }
}

fn temp_root(tag: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!(
        "aster-goal-resilience-{tag}-{}",
        uuid::Uuid::new_v4()
    ));
    std::fs::create_dir_all(&dir).expect("create temp root");
    dir
}

fn write_anthropic_acl(workspace: &Path, base_url: &str) -> PathBuf {
    let dir = workspace.join(".aster");
    std::fs::create_dir_all(&dir).expect("acl dir");
    let path = dir.join("config.acl");
    std::fs::write(
        &path,
        format!(
            r#"
providers "anthropic" {{
  base_url = "{base_url}"
  api_key = "test"
  models "claude-sonnet-4-20250514" {{
  }}
}}
default_model = "{MODEL_ID}"
"#
        ),
    )
    .expect("write acl");
    path
}

fn read_http_request(stream: &mut TcpStream) -> Option<String> {
    let _ = stream.set_read_timeout(Some(Duration::from_secs(5)));
    let mut buf = Vec::new();
    let mut tmp = [0u8; 4096];
    let header_end = loop {
        let n = stream.read(&mut tmp).ok()?;
        if n == 0 {
            return None;
        }
        buf.extend_from_slice(&tmp[..n]);
        if let Some(pos) = buf.windows(4).position(|window| window == b"\r\n\r\n") {
            break pos + 4;
        }
        if buf.len() > 16_000_000 {
            return None;
        }
    };
    let headers = String::from_utf8_lossy(&buf[..header_end]);
    let mut length = 0_usize;
    for line in headers.lines() {
        if let Some(value) = line.to_ascii_lowercase().strip_prefix("content-length:") {
            length = value.trim().parse().unwrap_or(0);
        }
    }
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

fn write_anthropic_json(stream: &mut TcpStream, text: &str) -> std::io::Result<()> {
    let body = serde_json::json!({
        "id": "msg_mock",
        "type": "message",
        "role": "assistant",
        "model": "claude-sonnet-4-20250514",
        "content": [{"type": "text", "text": text}],
        "stop_reason": "end_turn",
        "usage": {"input_tokens": 10, "output_tokens": 8}
    })
    .to_string();
    let header = format!(
        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        body.len()
    );
    stream.write_all(header.as_bytes())?;
    stream.write_all(body.as_bytes())?;
    stream.flush()
}

fn write_sse_event(
    stream: &mut TcpStream,
    event: &str,
    data: &serde_json::Value,
) -> std::io::Result<()> {
    let frame = format!("event: {event}\ndata: {data}\n\n");
    stream.write_all(frame.as_bytes())?;
    stream.flush()
}

enum MockMode {
    StallFirstPlanningThenReply {
        reply: String,
    },
    SlowThinkingSsePlanningThenReply {
        plan_json: String,
        reply: String,
    },
    HoldPlanningUntilNotified {
        reply: String,
        notified: Arc<(std::sync::Mutex<bool>, std::sync::Condvar)>,
    },
}

struct MockServer {
    addr: SocketAddr,
    stop: Arc<AtomicBool>,
    handle: Option<std::thread::JoinHandle<()>>,
    held_sockets: Arc<Mutex<Vec<TcpStream>>>,
}

impl Drop for MockServer {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::SeqCst);
        let _ = TcpStream::connect(self.addr);
        self.held_sockets.lock().unwrap().clear();
        if let Some(handle) = self.handle.take() {
            let _ = handle.join();
        }
    }
}

fn is_planning_request(raw: &str) -> bool {
    raw.contains("pre_analysis") || raw.contains("Analyze this user request")
}

fn is_achievement_request(raw: &str) -> bool {
    raw.contains("goal_achievement") || raw.contains("\"achieved\"")
}

fn spawn_mock_server(mode: MockMode) -> MockServer {
    let listener = TcpListener::bind("127.0.0.1:0").expect("bind mock listener");
    let addr = listener.local_addr().expect("mock addr");
    let stop = Arc::new(AtomicBool::new(false));
    let stop_flag = stop.clone();
    let held_sockets = Arc::new(Mutex::new(Vec::new()));
    let held_ref = held_sockets.clone();

    let handle = std::thread::spawn(move || {
        let mut planning_seen = false;
        while !stop_flag.load(Ordering::SeqCst) {
            let Ok((mut stream, _)) = listener.accept() else {
                break;
            };
            if stop_flag.load(Ordering::SeqCst) {
                break;
            }
            let Some(raw) = read_http_request(&mut stream) else {
                continue;
            };
            match &mode {
                MockMode::StallFirstPlanningThenReply { reply } => {
                    if !planning_seen && is_planning_request(&raw) {
                        planning_seen = true;
                        held_ref.lock().unwrap().push(stream);
                    } else {
                        let _ = write_anthropic_json(&mut stream, reply);
                    }
                }
                MockMode::SlowThinkingSsePlanningThenReply { plan_json, reply } => {
                    if is_planning_request(&raw) {
                        let header = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n";
                        let _ = stream.write_all(header.as_bytes());
                        let _ = write_sse_event(
                            &mut stream,
                            "message_start",
                            &serde_json::json!({
                                "type": "message_start",
                                "message": {"usage": {"input_tokens": 12, "output_tokens": 0}}
                            }),
                        );
                        let _ = write_sse_event(
                            &mut stream,
                            "content_block_start",
                            &serde_json::json!({
                                "type": "content_block_start",
                                "index": 0,
                                "content_block": {"type": "thinking", "thinking": ""}
                            }),
                        );
                        for idx in 0..6 {
                            std::thread::sleep(Duration::from_millis(250));
                            if stop_flag.load(Ordering::SeqCst) {
                                break;
                            }
                            let _ = write_sse_event(
                                &mut stream,
                                "content_block_delta",
                                &serde_json::json!({
                                    "type": "content_block_delta",
                                    "index": 0,
                                    "delta": {"type": "thinking_delta", "thinking": format!("chunk {idx} ")}
                                }),
                            );
                        }
                        let _ = write_sse_event(
                            &mut stream,
                            "content_block_stop",
                            &serde_json::json!({"type": "content_block_stop", "index": 0}),
                        );
                        let _ = write_sse_event(
                            &mut stream,
                            "content_block_start",
                            &serde_json::json!({
                                "type": "content_block_start",
                                "index": 1,
                                "content_block": {"type": "text", "text": ""}
                            }),
                        );
                        let _ = write_sse_event(
                            &mut stream,
                            "content_block_delta",
                            &serde_json::json!({
                                "type": "content_block_delta",
                                "index": 1,
                                "delta": {"type": "text_delta", "text": plan_json}
                            }),
                        );
                        let _ = write_sse_event(
                            &mut stream,
                            "content_block_stop",
                            &serde_json::json!({"type": "content_block_stop", "index": 1}),
                        );
                        let _ = write_sse_event(
                            &mut stream,
                            "message_delta",
                            &serde_json::json!({
                                "type": "message_delta",
                                "delta": {"stop_reason": "end_turn"},
                                "usage": {"output_tokens": 25}
                            }),
                        );
                        let _ = write_sse_event(
                            &mut stream,
                            "message_stop",
                            &serde_json::json!({"type": "message_stop"}),
                        );
                    } else if is_achievement_request(&raw) {
                        let _ = write_anthropic_json(
                            &mut stream,
                            &serde_json::json!({"achieved": true, "progress": 1.0, "summary": "Done"})
                                .to_string(),
                        );
                    } else {
                        let _ = write_anthropic_json(&mut stream, reply);
                    }
                }
                MockMode::HoldPlanningUntilNotified { reply, notified } => {
                    if !planning_seen && is_planning_request(&raw) {
                        planning_seen = true;
                        {
                            let (lock, cvar) = &**notified;
                            let mut seen = lock.lock().unwrap();
                            *seen = true;
                            cvar.notify_all();
                        }
                        held_ref.lock().unwrap().push(stream);
                    } else {
                        let _ = write_anthropic_json(&mut stream, reply);
                    }
                }
            }
        }
    });

    MockServer {
        addr,
        stop,
        handle: Some(handle),
        held_sockets,
    }
}

async fn spawn_agent(
    workspace: &Path,
    config: &Path,
    home: &Path,
    extra_env: &[(&str, &str)],
) -> (AgentProc, acp::SessionId) {
    let bin = PathBuf::from(binaries::acp_binary());
    let stderr = std::fs::File::create(home.join("acp.stderr")).expect("acp stderr");
    let mut command = tokio::process::Command::new(bin);
    #[cfg(target_os = "macos")]
    {
        let unqualified = home.join("unqualified-sandbox");
        std::fs::create_dir_all(&unqualified).expect("unqualified sandbox");
        command.env("ASTER_SANDBOX_DIR", unqualified);
    }
    command
        .arg("--cwd")
        .arg(workspace)
        .env("ASTER_CONFIG", config)
        .env("ASTER_DISABLE_GROK_ACCOUNT", "1")
        .env("ASTER_DISABLE_CURSOR_ACCOUNT", "1")
        .env("HOME", home)
        .env("GROK_HOME", home.join("grok"))
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(stderr);
    for (key, value) in extra_env {
        command.env(key, value);
    }
    let mut child = command.spawn().expect("spawn aster-acp");
    let stdout = child.stdout.take().expect("stdout").compat();
    let stdin = child.stdin.take().expect("stdin").compat_write();
    let client = RecordingClient::default();
    let (conn, io) = acp::ClientSideConnection::new(client.clone(), stdin, stdout, |fut| {
        tokio::task::spawn_local(fut);
    });
    tokio::task::spawn_local(async move {
        let _ = io.await;
    });
    let conn = Rc::new(conn);
    acp::Agent::initialize(
        conn.as_ref(),
        acp::InitializeRequest::new(acp::ProtocolVersion::V1),
    )
    .await
    .expect("initialize");
    let session_id = acp::Agent::new_session(
        conn.as_ref(),
        acp::NewSessionRequest::new(workspace.to_path_buf()),
    )
    .await
    .expect("new_session")
    .session_id;
    (
        AgentProc {
            child,
            conn,
            client,
        },
        session_id,
    )
}

async fn send_prompt(
    agent: &AgentProc,
    session_id: &acp::SessionId,
    text: &str,
) -> Result<acp::PromptResponse, acp::Error> {
    agent.client.clear();
    acp::Agent::prompt(
        agent.conn.as_ref(),
        acp::PromptRequest::new(
            session_id.clone(),
            vec![acp::ContentBlock::Text(acp::TextContent::new(text))],
        ),
    )
    .await
}

async fn call_ext(
    agent: &AgentProc,
    method: &str,
    params: serde_json::Value,
) -> Result<serde_json::Value, acp::Error> {
    let raw = serde_json::value::to_raw_value(&params).expect("raw json");
    let response = acp::Agent::ext_method(
        agent.conn.as_ref(),
        acp::ExtRequest::new(method.to_string(), Arc::from(raw)),
    )
    .await?;
    Ok(serde_json::from_str(response.0.get()).expect("valid ext response"))
}

#[tokio::test(flavor = "current_thread")]
async fn e2e_fresh_goal_planning_idle_timeout_leaves_session_clean_and_allows_continue() {
    tokio::task::LocalSet::new()
        .run_until(async move {
            let root = temp_root("idle-timeout");
            let workspace = root.join("workspace");
            let home = root.join("home");
            std::fs::create_dir_all(&workspace).unwrap();
            std::fs::create_dir_all(&home).unwrap();

            let mock = spawn_mock_server(MockMode::StallFirstPlanningThenReply {
                reply: "NORMAL_CONTINUE_OK".into(),
            });
            let config = write_anthropic_acl(&workspace, &format!("http://{}/v1", mock.addr));
            let (agent, session_id) = spawn_agent(
                &workspace,
                &config,
                &home,
                &[
                    ("ASTER_GOAL_PLANNING_IDLE_TIMEOUT_MS", "600"),
                    ("ASTER_LLM_STREAM_IDLE_TIMEOUT_MS", "600"),
                ],
            )
            .await;

            let err = send_prompt(&agent, &session_id, "/goal 集成最新版本aster到towork")
                .await
                .unwrap_err();
            let data = err.data.expect("structured timeout data");
            assert_eq!(data["error_kind"], "goal_planning_timeout");
            assert_eq!(data["code"], "goal.planning_timeout");
            assert_eq!(data["recovery"]["goalSaved"], false);
            let msg = data["message"].as_str().unwrap();
            assert!(!msg.contains("目标已保存"), "must not claim saved: {msg}");
            assert!(!msg.contains("goal saved"), "must not claim saved: {msg}");
            assert!(!msg.contains("。。") && !msg.contains("。."), "{msg}");
            assert!(msg.matches("goal.planning_timeout").count() <= 1, "{msg}");

            let state = call_ext(
                &agent,
                "aster/goal/state",
                serde_json::json!({"session_id": session_id.0}),
            )
            .await
            .unwrap();
            assert_eq!(
                state["definition"],
                serde_json::Value::Null,
                "no goal should remain after timeout: {state}"
            );

            let cont = send_prompt(&agent, &session_id, "继续")
                .await
                .expect("ordinary continue must succeed cleanly");
            assert_eq!(cont.stop_reason, acp::StopReason::EndTurn);
            assert!(
                agent.client.streamed_text().contains("NORMAL_CONTINUE_OK"),
                "unexpected reply: {}",
                agent.client.streamed_text()
            );

            drop(agent);
            drop(mock);
            let _ = std::fs::remove_dir_all(&root);
        })
        .await;
}

#[tokio::test(flavor = "current_thread")]
async fn e2e_preexisting_unplanned_goal_refuses_continue_with_non_retryable_structured_error() {
    tokio::task::LocalSet::new()
        .run_until(async move {
            let root = temp_root("unplanned-refusal");
            let workspace = root.join("workspace");
            let home = root.join("home");
            std::fs::create_dir_all(&workspace).unwrap();
            std::fs::create_dir_all(&home).unwrap();

            let mock = spawn_mock_server(MockMode::StallFirstPlanningThenReply {
                reply: "SHOULD_NOT_REACH_MODEL".into(),
            });
            let config = write_anthropic_acl(&workspace, &format!("http://{}/v1", mock.addr));
            let (agent, session_id) = spawn_agent(&workspace, &config, &home, &[]).await;

            let initial_state = call_ext(
                &agent,
                "aster/goal/state",
                serde_json::json!({"session_id": session_id.0}),
            )
            .await
            .unwrap();
            let ws_ref = aster_core::workspace::WorkspaceServices::local(&workspace)
                .workspace_ref()
                .clone();
            let create = serde_json::json!({
                "kind": "create",
                "operation_id": "e2e-unplanned-create",
                "goal_id": "e2e-unplanned-goal",
                "session_id": session_id.0,
                "workspace": ws_ref,
                "goal": {
                    "description": "Pre-existing unplanned goal",
                    "success_criteria": ["Done"],
                    "progress": 0.0,
                    "achieved": false,
                    "created_at": 1,
                    "achieved_at": null
                },
                "non_goals": [],
                "scope_fact_sequences": [],
                "work_policy_digest": initial_state["work_policy_digest"],
                "expected_goal_revision": null,
                "expected_plan_revision": null,
                "expected_goal_sequence": null
            });
            call_ext(&agent, "aster/goal/definition", create)
                .await
                .expect("bind unplanned goal");

            let err = send_prompt(&agent, &session_id, "继续").await.unwrap_err();
            assert_eq!(err.code, acp::ErrorCode::InvalidParams);
            let data = err.data.expect("structured refusal data");
            assert_eq!(data["error_kind"], "goal_plan_required");
            assert_eq!(data["code"], "goal.host_driver_conflict");
            assert_eq!(data["retryable"], false);
            let msg = data["message"].as_str().unwrap();
            assert!(msg.contains("/goal resume"), "{msg}");
            assert!(msg.contains("/goal clear"), "{msg}");
            assert!(
                msg.matches("goal.host_driver_conflict").count() <= 1,
                "must not duplicate error prefix: {msg}"
            );

            drop(agent);
            drop(mock);
            let _ = std::fs::remove_dir_all(&root);
        })
        .await;
}

#[tokio::test(flavor = "current_thread")]
async fn e2e_slow_sse_thinking_stream_exceeds_idle_timeout_and_commits_goal() {
    tokio::task::LocalSet::new()
        .run_until(async move {
            let root = temp_root("sse-liveness");
            let workspace = root.join("workspace");
            let home = root.join("home");
            std::fs::create_dir_all(&workspace).unwrap();
            std::fs::create_dir_all(&home).unwrap();

            let plan_json = serde_json::json!({
                "intent": "plan",
                "requires_planning": true,
                "goal": {"description": "SSE liveness check", "success_criteria": ["Completed"]},
                "execution_plan": {
                    "complexity": "Simple",
                    "stages": [{"id": "s1", "description": "Execute and verify", "success_criteria": "Passed"}]
                },
                "optimized_input": "SSE liveness check"
            })
            .to_string();
            let mock = spawn_mock_server(MockMode::SlowThinkingSsePlanningThenReply {
                plan_json,
                reply: "SSE_GOAL_EXECUTED".into(),
            });
            let config = write_anthropic_acl(&workspace, &format!("http://{}/v1", mock.addr));
            let (agent, session_id) = spawn_agent(
                &workspace,
                &config,
                &home,
                &[
                    ("ASTER_GOAL_PLANNING_IDLE_TIMEOUT_MS", "800"),
                    ("ASTER_LLM_STREAM_IDLE_TIMEOUT_MS", "800"),
                    ("ASTER_GOAL_PLANNING_MAX_TIMEOUT_MS", "15000"),
                ],
            )
            .await;

            // 6 * 250ms = 1.5s > 800ms idle timeout, proving thinking_delta resets liveness.
            let resp = send_prompt(&agent, &session_id, "/goal Complete SSE liveness check")
                .await
                .expect("slow thinking_delta SSE must stay alive past 800ms idle window");
            assert_eq!(resp.stop_reason, acp::StopReason::EndTurn);

            let state = call_ext(&agent, "aster/goal/state", serde_json::json!({"session_id": session_id.0}))
                .await
                .unwrap();
            assert_eq!(state["definition"]["state"], "active");
            assert_eq!(state["definition"]["plan_accepted"], true);

            let retry = send_prompt(&agent, &session_id, "/goal  Complete SSE liveness check  ")
                .await
                .expect("resubmitting the bound objective must resume it");
            assert_eq!(retry.stop_reason, acp::StopReason::EndTurn);
            let after = call_ext(&agent, "aster/goal/state", serde_json::json!({"session_id": session_id.0}))
                .await.unwrap();
            for field in ["binding", "plan_revision", "plan_accepted"] {
                assert!(!state["definition"][field].is_null());
                assert_eq!(after["definition"][field], state["definition"][field]);
            }
            let conflict = send_prompt(&agent, &session_id, "/goal Complete SSE liveness check v2")
                .await.unwrap_err().data.unwrap();
            assert_eq!(conflict["code"], "goal.condition_unsupported");
            assert_eq!(conflict["retryable"], false);
            let message = conflict["message"].as_str().unwrap();
            assert!(message.contains("/goal resume") && message.contains("/new"), "{message}");
            assert!(!message.contains("aster/goal/definition"));
            let unchanged = call_ext(&agent, "aster/goal/state", serde_json::json!({"session_id": session_id.0}))
                .await.unwrap();
            assert_eq!(unchanged["definition"], after["definition"]);

            drop(agent);
            drop(mock);
            let _ = std::fs::remove_dir_all(&root);
        })
        .await;
}

#[tokio::test(flavor = "current_thread")]
async fn e2e_cancel_during_planning_leaves_no_goal_and_releases_permit() {
    tokio::task::LocalSet::new()
        .run_until(async move {
            let root = temp_root("cancel-planning");
            let workspace = root.join("workspace");
            let home = root.join("home");
            std::fs::create_dir_all(&workspace).unwrap();
            std::fs::create_dir_all(&home).unwrap();

            let notified = Arc::new((std::sync::Mutex::new(false), std::sync::Condvar::new()));
            let mock = spawn_mock_server(MockMode::HoldPlanningUntilNotified {
                reply: "AFTER_CANCEL_OK".into(),
                notified: notified.clone(),
            });
            let config = write_anthropic_acl(&workspace, &format!("http://{}/v1", mock.addr));
            let (agent, session_id) = spawn_agent(
                &workspace,
                &config,
                &home,
                &[
                    ("ASTER_GOAL_PLANNING_IDLE_TIMEOUT_MS", "10000"),
                    ("ASTER_LLM_STREAM_IDLE_TIMEOUT_MS", "10000"),
                ],
            )
            .await;

            let started = Instant::now();
            let cancel_sent = {
                let prompt_fut = send_prompt(&agent, &session_id, "/goal Cancel during planning");
                tokio::pin!(prompt_fut);

                let wait_notified = tokio::task::spawn_blocking(move || {
                    let (lock, cvar) = &*notified;
                    let mut guard = lock.lock().unwrap();
                    let deadline = Instant::now() + Duration::from_secs(5);
                    while !*guard {
                        let remaining = deadline.saturating_duration_since(Instant::now());
                        assert!(
                            !remaining.is_zero(),
                            "timed out waiting for planning request"
                        );
                        let (g, _) = cvar.wait_timeout(guard, remaining).unwrap();
                        guard = g;
                    }
                });

                tokio::select! {
                    res = &mut prompt_fut => {
                        panic!("planning finished unexpectedly before cancel: {res:?}");
                    }
                    _ = wait_notified => {
                        acp::Agent::cancel(
                            agent.conn.as_ref(),
                            acp::CancelNotification::new(session_id.clone()),
                        )
                        .await
                        .expect("send cancel");
                        let _outcome = tokio::time::timeout(Duration::from_secs(5), &mut prompt_fut)
                            .await
                            .expect("prompt must unwind promptly after cancel");
                        true
                    }
                }
            };
            assert!(cancel_sent);
            assert!(
                started.elapsed() < Duration::from_secs(6),
                "cancel took too long: {:?}",
                started.elapsed()
            );

            let state = call_ext(
                &agent,
                "aster/goal/state",
                serde_json::json!({"session_id": session_id.0}),
            )
            .await
            .unwrap();
            assert_eq!(
                state["definition"],
                serde_json::Value::Null,
                "cancelled planning must leave no Goal: {state}"
            );

            let next = send_prompt(&agent, &session_id, "hello after cancel")
                .await
                .expect("permit must be released for subsequent prompt");
            assert_eq!(next.stop_reason, acp::StopReason::EndTurn);
            assert!(
                agent.client.streamed_text().contains("AFTER_CANCEL_OK"),
                "unexpected reply after cancel: {}",
                agent.client.streamed_text()
            );

            drop(agent);
            drop(mock);
            let _ = std::fs::remove_dir_all(&root);
        })
        .await;
}
