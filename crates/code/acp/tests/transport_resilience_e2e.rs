#![cfg(test)]
#![cfg(unix)]

//! End-to-end JSON-RPC stdio tests driving the real `aster-acp` binary against
//! real loopback TCP fault-injection servers:
//! 1. Real TCP `SO_LINGER(0)` (`Connection reset by peer` / `os error 54`) on
//!    the first 2 connections -> transparent recovery inside a single turn.
//! 2. Silent response-headers stall past `ASTER_LLM_STREAM_HEADERS_TIMEOUT_MS`
//!    twice -> transparent recovery on attempt 3.
//! 3. Real `/goal` where slice 1 exhausts transient 503s (`Retry-After: 0.01`)
//!    -> clean slice reconciliation + automatic cooldown recovery into slice 2
//!    -> Goal reaches `end_turn` without user intervention.
//! 4. Real `/goal` where slice 1 returns `401 Unauthorized` -> fails closed
//!    immediately with zero auto-recovery slices.

use std::net::SocketAddr;
use std::path::PathBuf;
use std::process::Stdio;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::Arc;
use std::time::Duration;

use serde_json::{json, Value};
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader, Lines};
use tokio::net::{TcpListener, TcpStream};
use tokio::process::{Child, ChildStdin, ChildStdout};

const MODEL_ID: &str = "mock/gpt";
const WAIT: Duration = Duration::from_secs(30);

#[derive(Clone, Copy)]
enum FaultPlan {
    /// Reset the first N execution connections with TCP RST (`SO_LINGER(0)`).
    TcpResetThenOk,
    /// Hold the first N execution connections silent (no headers) then succeed.
    SilentHeadersThenOk,
    /// Return 503 with `Retry-After: 0.01` for the first N execution requests, then 200 OK.
    GoalTransient503ThenOk,
    /// Return 401 Unauthorized on every execution request.
    GoalPermanent401,
    /// Reset the first N execution connections on an OpenAI Responses SSE endpoint (`CodexLoginClient`).
    ResponsesTcpResetThenOk,
}

struct FaultServer {
    addr: SocketAddr,
    exec_calls: Arc<AtomicUsize>,
}

async fn spawn_fault_server(plan: FaultPlan, fault_count: usize) -> FaultServer {
    let listener = TcpListener::bind("127.0.0.1:0")
        .await
        .expect("bind loopback fault server");
    let addr = listener.local_addr().expect("fault server addr");
    let remaining_faults = Arc::new(AtomicUsize::new(fault_count));
    let exec_calls = Arc::new(AtomicUsize::new(0));
    let exec_calls_bg = Arc::clone(&exec_calls);

    tokio::spawn(async move {
        while let Ok((mut stream, _)) = listener.accept().await {
            let remaining_faults = Arc::clone(&remaining_faults);
            let exec_calls = Arc::clone(&exec_calls_bg);
            tokio::spawn(async move {
                let Some(body) = read_http_body(&mut stream).await else {
                    return;
                };
                let parsed: Value = serde_json::from_str(&body).unwrap_or(Value::Null);
                let streaming = parsed
                    .get("stream")
                    .and_then(Value::as_bool)
                    .unwrap_or(false);
                let is_planning = body.contains("pre_analysis")
                    || body.contains("Analyze this user request")
                    || body.contains("session_title");

                if is_planning {
                    let plan_json = json!({
                        "intent": "plan",
                        "requires_planning": true,
                        "goal": {
                            "description": "End-to-end resilience check",
                            "success_criteria": ["Done"]
                        },
                        "execution_plan": {
                            "complexity": "Simple",
                            "stages": [{
                                "id": "s1",
                                "description": "Complete task reliably",
                                "success_criteria": "Passed"
                            }]
                        },
                        "optimized_input": "End-to-end resilience check"
                    })
                    .to_string();
                    let reply = reply_text(&plan_json, streaming);
                    let _ = write_http_200(&mut stream, &reply).await;
                    return;
                }

                exec_calls.fetch_add(1, Ordering::SeqCst);
                let should_fault = remaining_faults
                    .try_update(Ordering::SeqCst, Ordering::SeqCst, |n| n.checked_sub(1))
                    .is_ok();

                if should_fault {
                    match plan {
                        FaultPlan::TcpResetThenOk | FaultPlan::ResponsesTcpResetThenOk => {
                            #[allow(deprecated)]
                            let _ = stream.set_linger(Some(Duration::ZERO));
                            drop(stream);
                            return;
                        }
                        FaultPlan::SilentHeadersThenOk => {
                            tokio::time::sleep(Duration::from_secs(3)).await;
                            return;
                        }
                        FaultPlan::GoalTransient503ThenOk => {
                            let err =
                                r#"{"error":{"type":"server_error","message":"transient 503"}}"#;
                            let resp = format!(
                                "HTTP/1.1 503 Service Unavailable\r\nContent-Type: application/json\r\nRetry-After: 0.01\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                                err.len(),
                                err
                            );
                            let _ = stream.write_all(resp.as_bytes()).await;
                            let _ = stream.shutdown().await;
                            return;
                        }
                        FaultPlan::GoalPermanent401 => {
                            let err = r#"{"error":{"type":"authentication_error","message":"invalid key"}}"#;
                            let resp = format!(
                                "HTTP/1.1 401 Unauthorized\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                                err.len(),
                                err
                            );
                            let _ = stream.write_all(resp.as_bytes()).await;
                            let _ = stream.shutdown().await;
                            return;
                        }
                    }
                }

                let reply = if matches!(plan, FaultPlan::ResponsesTcpResetThenOk) {
                    reply_responses_sse("responses-resilience-e2e-ok")
                } else {
                    reply_text("resilience-e2e-ok", streaming)
                };
                let _ = write_http_200(&mut stream, &reply).await;
            });
        }
    });

    FaultServer { addr, exec_calls }
}

async fn read_http_body(stream: &mut TcpStream) -> Option<String> {
    let mut buf = Vec::new();
    let mut tmp = [0_u8; 8192];
    let header_end = loop {
        let n = tokio::time::timeout(Duration::from_secs(15), stream.read(&mut tmp))
            .await
            .ok()?
            .ok()?;
        if n == 0 {
            return None;
        }
        buf.extend_from_slice(&tmp[..n]);
        if let Some(pos) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
            break pos + 4;
        }
    };
    let headers = String::from_utf8_lossy(&buf[..header_end]).to_ascii_lowercase();
    let length = headers
        .lines()
        .find_map(|line| line.strip_prefix("content-length:"))
        .and_then(|v| v.trim().parse::<usize>().ok())
        .unwrap_or(0);
    while buf.len() < header_end + length {
        let n = tokio::time::timeout(Duration::from_secs(15), stream.read(&mut tmp))
            .await
            .ok()?
            .ok()?;
        if n == 0 {
            break;
        }
        buf.extend_from_slice(&tmp[..n]);
    }
    let end = (header_end + length).min(buf.len());
    Some(String::from_utf8_lossy(&buf[header_end..end]).into_owned())
}

async fn write_http_200(stream: &mut TcpStream, body: &str) -> std::io::Result<()> {
    let content_type = if body.starts_with("data:") {
        "text/event-stream"
    } else {
        "application/json"
    };
    let header = format!(
        "HTTP/1.1 200 OK\r\nContent-Type: {content_type}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        body.len()
    );
    stream.write_all(header.as_bytes()).await?;
    stream.write_all(body.as_bytes()).await?;
    stream.shutdown().await
}

fn reply_text(text: &str, streaming: bool) -> String {
    if !streaming {
        return json!({
            "id": "cmpl",
            "object": "chat.completion",
            "choices": [{
                "index": 0,
                "message": { "role": "assistant", "content": text },
                "finish_reason": "stop"
            }],
            "usage": { "prompt_tokens": 1, "completion_tokens": 1, "total_tokens": 2 }
        })
        .to_string();
    }
    let chunk = json!({ "choices": [{ "delta": { "content": text } }] });
    let done = json!({ "choices": [{ "delta": {}, "finish_reason": "stop" }] });
    format!("data: {chunk}\n\ndata: {done}\n\ndata: [DONE]\n\n")
}

fn reply_responses_sse(text: &str) -> String {
    let delta = json!({ "type": "response.output_text.delta", "delta": text });
    let done = json!({
        "type": "response.completed",
        "response": {
            "id": "resp-e2e-1",
            "usage": { "input_tokens": 2, "output_tokens": 2, "total_tokens": 4 }
        }
    });
    format!("data: {delta}\n\ndata: {done}\n\n")
}

struct E2eFixture {
    _root: tempfile::TempDir,
    workspace: PathBuf,
    home: PathBuf,
    state: PathBuf,
    tmp: PathBuf,
    config: PathBuf,
}

impl E2eFixture {
    fn new(addr: SocketAddr) -> Self {
        Self::with_protocol(addr, None)
    }

    fn with_protocol(addr: SocketAddr, protocol: Option<&str>) -> Self {
        let root = tempfile::tempdir().expect("tempdir");
        let dir = |name: &str| {
            let p = root.path().join(name);
            std::fs::create_dir_all(&p).expect("mkdir");
            p
        };
        let workspace = std::fs::canonicalize(dir("workspace")).expect("canonicalize workspace");
        let (home, state, tmp, outside) = (dir("home"), dir("state"), dir("tmp"), dir("outside"));
        let config = outside.join("config.acl");
        let protocol_line = protocol
            .map(|p| format!("  protocol = \"{p}\"\n"))
            .unwrap_or_default();
        std::fs::write(
            &config,
            format!(
                "providers \"mock\" {{\n{protocol_line}  base_url = \"http://{addr}/v1\"\n  api_key = \"test\"\n  models \"gpt\" {{\n  }}\n}}\ndefault_model = \"{MODEL_ID}\"\n",
            ),
        )
        .expect("write config");
        Self {
            _root: root,
            workspace,
            home,
            state,
            tmp,
            config,
        }
    }
}

struct StdioWire {
    child: Child,
    input: ChildStdin,
    output: Lines<BufReader<ChildStdout>>,
    notifications: Vec<Value>,
    next_id: u64,
}

impl StdioWire {
    fn launch(fixture: &E2eFixture, extra_env: &[(&str, &str)]) -> Self {
        let mut cmd = tokio::process::Command::new(env!("CARGO_BIN_EXE_aster-acp"));
        cmd.arg("--cwd")
            .arg(&fixture.workspace)
            .env("ASTER_CONFIG", &fixture.config)
            .env("ASTER_STATE_HOME", &fixture.state)
            .env("ASTER_DISABLE_GROK_ACCOUNT", "1")
            .env("ASTER_DISABLE_CURSOR_ACCOUNT", "1")
            .env("ASTER_DISABLE_CODEX_ACCOUNT", "1")
            .env("ASTER_DISABLE_SYSTEM_PROXY", "1")
            .env_remove("http_proxy")
            .env_remove("HTTP_PROXY")
            .env_remove("https_proxy")
            .env_remove("HTTPS_PROXY")
            .env_remove("all_proxy")
            .env_remove("ALL_PROXY")
            .env("XAI_API_KEY", "sk-dummy-not-a-model")
            .env("HOME", &fixture.home)
            .env("GROK_HOME", fixture.home.join("grok"))
            .env("TMPDIR", &fixture.tmp)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .kill_on_drop(true);
        for (k, v) in extra_env {
            cmd.env(k, v);
        }
        let mut child = cmd.spawn().expect("spawn aster-acp");
        let input = child.stdin.take().expect("stdin");
        let output = BufReader::new(child.stdout.take().expect("stdout")).lines();
        Self {
            child,
            input,
            output,
            notifications: Vec::new(),
            next_id: 1,
        }
    }

    async fn call(&mut self, method: &str, params: Value) -> Value {
        let id = self.next_id;
        self.next_id += 1;
        let line = serde_json::to_string(&json!({
            "jsonrpc": "2.0",
            "id": id,
            "method": method,
            "params": params,
        }))
        .expect("serialize request");
        self.input
            .write_all(format!("{line}\n").as_bytes())
            .await
            .expect("write rpc");
        self.input.flush().await.expect("flush rpc");

        tokio::time::timeout(WAIT, async {
            loop {
                let raw = self
                    .output
                    .next_line()
                    .await
                    .expect("read stdout")
                    .expect("aster-acp stdout closed early");
                let msg: Value = serde_json::from_str(&raw).expect("valid json-rpc line");
                if msg.get("id").and_then(Value::as_u64) == Some(id) {
                    return msg;
                }
                self.notifications.push(msg);
            }
        })
        .await
        .unwrap_or_else(|_| panic!("timed out waiting for {method} response"))
    }

    fn retry_notice_count(&self) -> usize {
        self.notifications
            .iter()
            .filter(|msg| {
                msg.pointer("/params/update/sessionUpdate")
                    .and_then(Value::as_str)
                    == Some("retry_state")
            })
            .count()
    }

    async fn initialize_and_new_session(&mut self, fixture: &E2eFixture) -> String {
        let init = self
            .call(
                "initialize",
                json!({
                    "protocolVersion": 1,
                    "clientCapabilities": {},
                    "clientInfo": { "name": "transport-resilience-e2e", "version": "0.1" }
                }),
            )
            .await;
        assert!(init.get("result").is_some(), "initialize failed: {init}");
        let created = self
            .call(
                "session/new",
                json!({
                    "cwd": fixture.workspace,
                    "mcpServers": []
                }),
            )
            .await;
        created["result"]["sessionId"]
            .as_str()
            .expect("sessionId")
            .to_string()
    }

    async fn shutdown(mut self) {
        let _ = self.child.kill().await;
    }
}

#[tokio::test]
async fn e2e_real_tcp_connection_reset_recovers_transparently_in_single_turn() {
    let server = spawn_fault_server(FaultPlan::TcpResetThenOk, 2).await;
    let fixture = E2eFixture::new(server.addr);
    let mut wire = StdioWire::launch(&fixture, &[]);
    let session_id = wire.initialize_and_new_session(&fixture).await;

    let reply = wire
        .call(
            "session/prompt",
            json!({
                "sessionId": session_id,
                "prompt": [{ "type": "text", "text": "say hello after two tcp resets" }]
            }),
        )
        .await;
    assert_eq!(
        reply["result"]["stopReason"], "end_turn",
        "two real TCP RSTs must recover transparently inside a single turn: {reply}"
    );
    assert!(
        server.exec_calls.load(Ordering::SeqCst) >= 3,
        "expected 2 TCP resets + 1 succeeding attempt"
    );
    assert!(
        wire.retry_notice_count() >= 2,
        "client must observe live retry_state notifications during TCP RST recovery, got {}",
        wire.retry_notice_count()
    );
    wire.shutdown().await;
}

#[tokio::test]
async fn e2e_silent_headers_timeout_recovers_transparently_on_retry() {
    let server = spawn_fault_server(FaultPlan::SilentHeadersThenOk, 2).await;
    let fixture = E2eFixture::new(server.addr);
    let mut wire = StdioWire::launch(&fixture, &[("ASTER_LLM_STREAM_HEADERS_TIMEOUT_MS", "200")]);
    let session_id = wire.initialize_and_new_session(&fixture).await;

    let reply = wire
        .call(
            "session/prompt",
            json!({
                "sessionId": session_id,
                "prompt": [{ "type": "text", "text": "recover from silent proxy headers" }]
            }),
        )
        .await;
    assert_eq!(
        reply["result"]["stopReason"], "end_turn",
        "two silent-header timeouts must recover transparently: {reply}"
    );
    assert!(server.exec_calls.load(Ordering::SeqCst) >= 3);
    assert!(
        wire.retry_notice_count() >= 2,
        "client must observe live retry_state notifications during silent-header timeout recovery, got {}",
        wire.retry_notice_count()
    );
    wire.shutdown().await;
}

#[tokio::test]
async fn e2e_goal_auto_recovers_after_slice_1_exhausts_transient_503() {
    let server = spawn_fault_server(FaultPlan::GoalTransient503ThenOk, 11).await;
    let fixture = E2eFixture::new(server.addr);
    let mut wire = StdioWire::launch(&fixture, &[]);
    let session_id = wire.initialize_and_new_session(&fixture).await;

    let reply = wire
        .call(
            "session/prompt",
            json!({
                "sessionId": session_id,
                "prompt": [{ "type": "text", "text": "/goal Complete task reliably" }]
            }),
        )
        .await;
    assert_eq!(
        reply["result"]["stopReason"], "end_turn",
        "Goal must auto-recover into slice 2 after slice 1 transient 503 exhaustion: {reply}"
    );
    assert!(
        server.exec_calls.load(Ordering::SeqCst) >= 12,
        "slice 1 exhausted 11 transient attempts and slice 2 completed"
    );
    assert!(
        wire.retry_notice_count() >= 1,
        "Goal slice retries must emit live retry_state notifications to the client, got {}",
        wire.retry_notice_count()
    );
    wire.shutdown().await;
}

#[tokio::test]
async fn e2e_goal_fails_closed_immediately_on_permanent_401_without_auto_recovery() {
    let server = spawn_fault_server(FaultPlan::GoalPermanent401, 5).await;
    let fixture = E2eFixture::new(server.addr);
    let mut wire = StdioWire::launch(&fixture, &[]);
    let session_id = wire.initialize_and_new_session(&fixture).await;

    let reply = wire
        .call(
            "session/prompt",
            json!({
                "sessionId": session_id,
                "prompt": [{ "type": "text", "text": "/goal Stop on permanent 401" }]
            }),
        )
        .await;
    assert!(
        reply.get("error").is_some(),
        "permanent 401 must fail closed without auto-recovery: {reply}"
    );
    assert_eq!(
        server.exec_calls.load(Ordering::SeqCst),
        1,
        "permanent 401 must run exactly once with 0 HTTP retries and 0 Goal recovery slices"
    );
    assert_eq!(
        wire.retry_notice_count(),
        0,
        "permanent 401 must emit 0 retry_state notifications"
    );
    wire.shutdown().await;
}

#[tokio::test]
async fn e2e_openai_responses_protocol_recovers_tcp_reset_without_redundant_fallback_and_emits_retry_state(
) {
    let server = spawn_fault_server(FaultPlan::ResponsesTcpResetThenOk, 2).await;
    let fixture = E2eFixture::with_protocol(server.addr, Some("openai-responses"));
    let mut wire = StdioWire::launch(&fixture, &[]);
    let session_id = wire.initialize_and_new_session(&fixture).await;

    let reply = wire
        .call(
            "session/prompt",
            json!({
                "sessionId": session_id,
                "prompt": [{ "type": "text", "text": "recover codex responses after two tcp resets" }]
            }),
        )
        .await;
    assert_eq!(
        reply["result"]["stopReason"], "end_turn",
        "Codex/Responses protocol must recover transparently from two TCP RSTs: {reply}"
    );
    assert_eq!(
        server.exec_calls.load(Ordering::SeqCst),
        3,
        "expected exact 2 TCP resets + 1 succeeding Responses SSE call (no redundant Leg-2 replay)"
    );
    assert!(
        wire.retry_notice_count() >= 2,
        "Codex/Responses retries must stream live retry_state notifications, got {}",
        wire.retry_notice_count()
    );
    wire.shutdown().await;
}
