#![cfg(test)]
#![cfg(unix)]

//! End-to-end JSON-RPC stdio tests driving the real `aster-acp` binary for:
//! 1. Immediate `_aster/queue/changed` enqueue ack while a turn owns `turn_queue`.
//! 2. Real crash-mid-tool (`tool.prepared` orphan) -> `interruptedTurnUnresolvedTool` ->
//!    refused prompt -> `_aster/session/reconcile_effects/v1` -> unlocked session & clean reload.
//! 3. Tampered fact log (`integrity_invalid`) -> fail-closed refusal on reconcile & prompt.
//! 4. `_aster/session/recover_run/v1` host method contract.

use std::io::{Read, Write};
use std::net::{SocketAddr, TcpListener, TcpStream};
use std::path::PathBuf;
use std::process::Stdio;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::time::Duration;

use aster_effect::{
    FileLog, LogStore as _, ModelDecision, NewFact, ToolCall, ToolInvocationIdentityV1,
    ToolPreparedV1, ToolRecoveryPolicy, TOOL_PREPARED_SCHEMA,
};
use serde_json::{json, Value};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader, Lines};
use tokio::process::{Child, ChildStdin, ChildStdout};

const MODEL_ID: &str = "mock/gpt";
const WAIT: Duration = Duration::from_secs(30);

struct MockModel {
    addr: SocketAddr,
    slow_seen: Arc<AtomicBool>,
}

fn spawn_mock_model() -> MockModel {
    let listener = TcpListener::bind("127.0.0.1:0").expect("bind mock model");
    let addr = listener.local_addr().expect("mock model addr");
    let slow_seen = Arc::new(AtomicBool::new(false));
    let seen = Arc::clone(&slow_seen);
    std::thread::spawn(move || {
        for stream in listener.incoming() {
            let Ok(mut stream) = stream else { continue };
            let seen = Arc::clone(&seen);
            std::thread::spawn(move || {
                let _ = stream.set_read_timeout(Some(Duration::from_secs(20)));
                if let Some(body) = read_http_body(&mut stream) {
                    let reply = decide_reply(&body, &seen);
                    let _ = write_http(&mut stream, &reply);
                }
            });
        }
    });
    MockModel { addr, slow_seen }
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

fn reply_tool_call(id: &str, name: &str, args: Value, streaming: bool) -> String {
    let args_str = args.to_string();
    if !streaming {
        return json!({
            "id": "cmpl",
            "object": "chat.completion",
            "choices": [{
                "index": 0,
                "message": {
                    "role": "assistant",
                    "content": null,
                    "tool_calls": [{
                        "id": id,
                        "type": "function",
                        "function": { "name": name, "arguments": args_str }
                    }]
                },
                "finish_reason": "tool_calls"
            }],
            "usage": { "prompt_tokens": 1, "completion_tokens": 1, "total_tokens": 2 }
        })
        .to_string();
    }
    let chunk = json!({
        "choices": [{
            "delta": {
                "role": "assistant",
                "tool_calls": [{
                    "index": 0,
                    "id": id,
                    "type": "function",
                    "function": { "name": name, "arguments": args_str }
                }]
            }
        }]
    });
    let done = json!({ "choices": [{ "delta": {}, "finish_reason": "tool_calls" }] });
    format!("data: {chunk}\n\ndata: {done}\n\ndata: [DONE]\n\n")
}

fn decide_reply(raw: &str, slow_seen: &AtomicBool) -> String {
    let parsed: Value = serde_json::from_str(raw).unwrap_or(Value::Null);
    let streaming = parsed["stream"].as_bool().unwrap_or(false);
    let messages = parsed["messages"].as_array().cloned().unwrap_or_default();
    let tools = parsed["tools"].as_array().cloned().unwrap_or_default();
    let has_task_tool = tools
        .iter()
        .any(|t| t["function"]["name"].as_str() == Some("task"));
    let has_tool_result = messages.iter().any(|m| m["role"] == "tool");
    let prompt = messages
        .iter()
        .rev()
        .find(|m| m["role"] == "user")
        .map(message_text)
        .unwrap_or_default();
    if prompt.contains("VERIFY_BACKGROUND_WRITE") {
        if messages
            .iter()
            .rev()
            .take_while(|m| m["role"] != "user")
            .any(|m| m["role"] == "tool")
        {
            return reply_text("WRITE_DONE", streaming);
        }
        return reply_tool_call(
            "bg-followup",
            "bash",
            json!({ "command": "printf settled >> background-followup.txt" }),
            streaming,
        );
    }
    if prompt.contains("VERIFY_BACKGROUND_TIMEOUT") {
        return match messages.iter().filter(|m| m["role"] == "tool").count() {
            0 => reply_tool_call(
                "bg-start",
                "background",
                json!({
                    "action": "start", "name": "dev-server",
                    "command": "sleep 30", "execution_timeout_ms": 1000
                }),
                streaming,
            ),
            1 => reply_tool_call(
                "bg-tail",
                "background",
                json!({ "action": "tail", "name": "dev-server", "timeout_ms": 5000 }),
                streaming,
            ),
            _ => reply_text("BACKGROUND_DONE", streaming),
        };
    }
    if prompt.contains("VERIFY_TIMEOUT_SETTLE") && has_task_tool {
        if !has_tool_result {
            return reply_tool_call(
                "auto-task-timeout",
                "task",
                json!({
                    "tasks": [{
                        "agent": "verification",
                        "description": "run timing-out verification command",
                        "prompt": "VERIFY_CHILD_TIMEOUT_RUN"
                    }]
                }),
                streaming,
            );
        }
        return reply_text("UNATTENDED_PARENT_HANDLED_TIMEOUT_CLEANLY", streaming);
    }
    if prompt.contains("VERIFY_CHILD_TIMEOUT_RUN") {
        if !has_tool_result {
            return reply_tool_call(
                "child-bash-timeout",
                "bash",
                json!({
                    "command": "sleep 5",
                    "timeout": 1000
                }),
                streaming,
            );
        }
        return reply_text("UNATTENDED_CHILD_OBSERVED_CLEAN_TIMEOUT", streaming);
    }
    if prompt.contains("VERIFY_DELEGATE") && has_task_tool {
        if !has_tool_result {
            return reply_tool_call(
                "auto-task",
                "task",
                json!({
                    "tasks": [{
                        "agent": "verification",
                        "description": "run unattended verification",
                        "prompt": "VERIFY_CHILD_RUN"
                    }]
                }),
                streaming,
            );
        }
        return reply_text("UNATTENDED_PARENT_VERIFIED", streaming);
    }
    if prompt.contains("VERIFY_CHILD_RUN") {
        if !has_tool_result {
            return reply_tool_call(
                "child-bash-1",
                "bash",
                json!({
                    "command": "sleep 0.3 && echo UNATTENDED_VERIFY_OK",
                    "timeout": 5000
                }),
                streaming,
            );
        }
        return reply_text("UNATTENDED_CHILD_DONE", streaming);
    }
    if let Some((_, marker)) = prompt.split_once("STDIO_EOF_BASH ") {
        let marker = marker.lines().next().unwrap_or("").trim();
        if !has_tool_result {
            return reply_tool_call(
                "call-stdio-eof-bash",
                "bash",
                json!({
                    "command": format!("echo started >> '{marker}'; sleep 30"),
                    "timeout": 30000
                }),
                streaming,
            );
        }
        return reply_text("STDIO_EOF_RESUMED_OK", streaming);
    }
    if let Some((_, marker)) = prompt.split_once("HARD_KILL_BASH ") {
        let marker = marker.lines().next().unwrap_or("").trim();
        if !has_tool_result {
            return reply_tool_call(
                "call-hard-kill-bash",
                "bash",
                json!({
                    "command": format!("echo executed >> '{marker}'; sleep 30"),
                    "timeout": 30000
                }),
                streaming,
            );
        }
        return reply_text("HARD_KILL_AFTER_TOOL", streaming);
    }
    if let Some((_, said)) = prompt.split_once("SAY: ") {
        return reply_text(said.lines().next().unwrap_or(""), streaming);
    }
    if prompt.contains("SLOW") {
        slow_seen.store(true, Ordering::SeqCst);
        std::thread::sleep(Duration::from_secs(40));
        return reply_text("too late", streaming);
    }
    reply_text("ok", streaming)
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
    fn new(model: &MockModel) -> Self {
        let root = tempfile::tempdir().expect("tempdir");
        let dir = |name: &str| {
            let p = root.path().join(name);
            std::fs::create_dir_all(&p).expect("mkdir");
            p
        };
        let workspace = std::fs::canonicalize(dir("workspace")).expect("canonicalize workspace");
        let (home, state, tmp, outside) = (dir("home"), dir("state"), dir("tmp"), dir("outside"));
        let config = outside.join("config.acl");
        std::fs::write(
            &config,
            format!(
                "providers \"mock\" {{\n  base_url = \"http://{}/v1\"\n  api_key = \"test\"\n  models \"gpt\" {{\n  }}\n}}\ndefault_model = \"{MODEL_ID}\"\n",
                model.addr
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
    seen: Vec<Value>,
    next_id: u64,
}

impl StdioWire {
    fn launch(fixture: &E2eFixture) -> Self {
        Self::launch_with_args(fixture, &[])
    }

    fn launch_with_args(fixture: &E2eFixture, extra_args: &[&str]) -> Self {
        let mut cmd = tokio::process::Command::new(env!("CARGO_BIN_EXE_aster-acp"));
        cmd.arg("--cwd")
            .arg(&fixture.workspace)
            .args(extra_args)
            .env("ASTER_CONFIG", &fixture.config)
            .env("ASTER_STATE_HOME", &fixture.state)
            .env("ASTER_DISABLE_GROK_ACCOUNT", "1")
            .env("ASTER_DISABLE_CURSOR_ACCOUNT", "1")
            .env("ASTER_ALLOW_PROCESS_HOST_SANDBOX", "1")
            .env("XAI_API_KEY", "sk-dummy-not-a-model")
            .env("HOME", &fixture.home)
            .env("GROK_HOME", fixture.home.join("grok"))
            .env("TMPDIR", &fixture.tmp)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .kill_on_drop(true);
        let mut child = cmd.spawn().expect("spawn aster-acp");
        let input = child.stdin.take().expect("stdin");
        let output = BufReader::new(child.stdout.take().expect("stdout")).lines();
        Self {
            child,
            input,
            output,
            seen: Vec::new(),
            next_id: 1,
        }
    }

    async fn send(&mut self, msg: Value) {
        self.input
            .write_all(format!("{msg}\n").as_bytes())
            .await
            .expect("write");
        self.input.flush().await.expect("flush");
    }

    async fn request(&mut self, method: &str, params: Value) -> u64 {
        let id = self.next_id;
        self.next_id += 1;
        self.send(json!({"jsonrpc": "2.0", "id": id, "method": method, "params": params}))
            .await;
        id
    }

    async fn notify(&mut self, method: &str, params: Value) {
        self.send(json!({"jsonrpc": "2.0", "method": method, "params": params}))
            .await;
    }

    async fn read_until(&mut self, what: &str, pred: impl Fn(&Value) -> bool) -> Value {
        if let Some(found) = self.seen.iter().find(|v| pred(v)).cloned() {
            return found;
        }
        let deadline = tokio::time::Instant::now() + WAIT;
        loop {
            let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
            assert!(!remaining.is_zero(), "timed out waiting for {what}");
            let line = tokio::time::timeout(remaining, self.output.next_line())
                .await
                .unwrap_or_else(|_| panic!("timeout waiting for {what}"))
                .expect("read stdout")
                .unwrap_or_else(|| panic!("EOF waiting for {what}"));
            if line.trim().is_empty() {
                continue;
            }
            let val: Value = serde_json::from_str(&line).expect("json line");
            self.seen.push(val.clone());
            if pred(&val) {
                return val;
            }
        }
    }

    async fn response(&mut self, id: u64) -> Value {
        self.read_until(&format!("response {id}"), |v| {
            v["id"] == id && v.get("method").is_none()
        })
        .await
    }

    async fn initialize(&mut self) {
        let id = self
            .request(
                "initialize",
                json!({
                    "protocolVersion": 1,
                    "clientCapabilities": {},
                    "clientInfo": { "name": "e2e-test", "version": "1.0.0" }
                }),
            )
            .await;
        let resp = self.response(id).await;
        assert!(resp.get("error").is_none(), "initialize failed: {resp}");
    }

    async fn new_session(&mut self, fixture: &E2eFixture) -> String {
        let id = self
            .request(
                "session/new",
                json!({ "cwd": fixture.workspace, "mcpServers": [] }),
            )
            .await;
        let resp = self.response(id).await;
        resp["result"]["sessionId"]
            .as_str()
            .expect("sessionId")
            .to_owned()
    }

    async fn shutdown(mut self) {
        drop(self.input);
        let _ = tokio::time::timeout(Duration::from_secs(5), self.child.wait()).await;
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn e2e_queued_prompt_gets_immediate_queue_changed_ack_while_running_turn_is_active() {
    let model = spawn_mock_model();
    let fixture = E2eFixture::new(&model);
    let mut wire = StdioWire::launch(&fixture);
    wire.initialize().await;
    let session = wire.new_session(&fixture).await;

    let first = wire
        .request(
            "session/prompt",
            json!({
                "sessionId": session,
                "prompt": [{ "type": "text", "text": "SLOW" }],
                "_meta": { "promptId": "p-slow" }
            }),
        )
        .await;
    let deadline = tokio::time::Instant::now() + WAIT;
    while !model.slow_seen.load(Ordering::SeqCst) {
        assert!(tokio::time::Instant::now() < deadline, "SLOW never started");
        tokio::time::sleep(Duration::from_millis(20)).await;
    }

    // Send a second prompt while SLOW owns `turn_queue`.
    let second = wire
        .request(
            "session/prompt",
            json!({
                "sessionId": session,
                "prompt": [{ "type": "text", "text": "SAY: queued-after-ack" }],
                "_meta": { "promptId": "p-queued" }
            }),
        )
        .await;

    // Immediate queued `_aster/queue/changed` MUST arrive while `p-slow` is still running!
    let ack = wire
        .read_until("immediate queued _aster/queue/changed", |v| {
            v["method"] == "_aster/queue/changed"
                && v["params"]["entries"]
                    .as_array()
                    .is_some_and(|arr| arr.iter().any(|e| e["id"] == "p-queued"))
        })
        .await;
    assert_eq!(ack["params"]["sessionId"], session);
    assert_eq!(ack["params"]["runningPromptId"], "p-slow");

    // Cancel `p-slow`; `p-queued` must promote and finish cleanly.
    wire.notify("session/cancel", json!({ "sessionId": session }))
        .await;
    let first_resp = wire.response(first).await;
    assert_eq!(first_resp["result"]["stopReason"], "cancelled");
    let second_resp = wire.response(second).await;
    assert_eq!(second_resp["result"]["stopReason"], "end_turn");
    assert_eq!(second_resp["result"]["_meta"]["promptId"], "p-queued");
    wire.shutdown().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn e2e_orphan_prepared_lock_reconciles_over_acp_stdio_and_unlocks_session() {
    let model = spawn_mock_model();
    let fixture = E2eFixture::new(&model);

    // Step 1: Create session and finish a clean turn so durable session exists.
    let mut wire = StdioWire::launch(&fixture);
    wire.initialize().await;
    let session = wire.new_session(&fixture).await;
    let init_turn = wire
        .request(
            "session/prompt",
            json!({
                "sessionId": session,
                "prompt": [{ "type": "text", "text": "SAY: initial" }],
                "_meta": { "promptId": "p-init" }
            }),
        )
        .await;
    let init_resp = wire.response(init_turn).await;
    assert_eq!(init_resp["result"]["stopReason"], "end_turn");
    wire.shutdown().await;

    // Step 2: Simulate a crash mid-tool by appending an orphaned `tool.prepared` fact.
    let effect_dir = aster_core::session_folder::effect_log_dir(&fixture.workspace, &session);
    let log = FileLog::open(&effect_dir).expect("open session fact log");
    let thread = aster_core::fact_control::thread_for_session(&session);
    let existing = log.read(&thread).expect("read facts");
    let next_turn = existing.iter().filter(|f| f.kind == "user.message").count() as u64 + 1;
    let call = ToolCall {
        id: "call-crash-mid-tool".into(),
        name: "bash".into(),
        args: json!({"command": "echo crash"}),
        needs_confirmation: false,
        text: None,
        reasoning: None,
    };
    let args_digest = aster_effect::tool_args_digest(&call.args).unwrap();
    let prep = ToolPreparedV1 {
        schema: TOOL_PREPARED_SCHEMA.into(),
        identity: ToolInvocationIdentityV1 {
            turn: next_turn,
            cycle: 0,
            batch_index: 0,
            tool_call_id: call.id.clone(),
            admission: None,
        },
        tool_name: "bash".into(),
        original_args_digest: args_digest.clone(),
        effective_args_digest: args_digest,
        recovery: ToolRecoveryPolicy::NeverReplay,
        baseline: None,
    };
    let orphan_key = prep.identity.key().unwrap();
    log.append(
        &thread,
        &[
            NewFact {
                kind: "user.message".into(),
                key: format!("u-crash-{next_turn}"),
                payload: json!({"text": "run interrupted command"}),
            },
            NewFact {
                kind: "model.turn".into(),
                key: format!("model:{next_turn}:0"),
                payload: serde_json::to_value(ModelDecision::Tool {
                    call,
                    also: Vec::new(),
                })
                .unwrap(),
            },
            NewFact {
                kind: "tool.prepared".into(),
                key: format!("prepared:{orphan_key}"),
                payload: json!({"prepared": prep}),
            },
        ],
        None,
    )
    .expect("append orphan prepared");
    drop(log);

    // Step 3: Relaunch `aster-acp`, load session -> must flag `interruptedTurnUnresolvedTool: true`.
    let mut wire = StdioWire::launch(&fixture);
    wire.initialize().await;
    let load_id = wire
        .request(
            "session/load",
            json!({ "sessionId": session, "cwd": fixture.workspace, "mcpServers": [] }),
        )
        .await;
    let load_resp = wire.response(load_id).await;
    assert_eq!(
        load_resp["result"]["_meta"]["interruptedTurnUnresolvedTool"], true,
        "reloaded session must surface unresolved tool boundary: {load_resp}"
    );
    assert!(
        load_resp["result"]["_meta"]["unresolvedObligationIds"]
            .as_array()
            .is_some_and(|arr| arr.iter().any(|k| k == &orphan_key)),
        "reloaded session must surface exact unresolvedObligationIds including {orphan_key}: {load_resp}"
    );

    // Step 4: Ordinary prompt MUST be refused fail-closed (`tool_effect_unresolved`).
    let blocked_id = wire
        .request(
            "session/prompt",
            json!({
                "sessionId": session,
                "prompt": [{ "type": "text", "text": "SAY: should-not-bypass" }],
                "_meta": { "promptId": "p-blocked" }
            }),
        )
        .await;
    let blocked_resp = wire.response(blocked_id).await;
    assert!(
        blocked_resp.get("error").is_some(),
        "locked session must refuse prompt: {blocked_resp}"
    );
    assert!(
        blocked_resp.to_string().contains("tool_effect_unresolved"),
        "expected tool_effect_unresolved error: {blocked_resp}"
    );

    // Step 5: Host invokes `_aster/session/reconcile_effects/v1` with `recoverRun: true`.
    let rec_id = wire
        .request(
            "_aster/session/reconcile_effects/v1",
            json!({ "sessionId": session, "recoverRun": true }),
        )
        .await;
    let rec_resp = wire.response(rec_id).await;
    assert!(
        rec_resp.get("error").is_none(),
        "reconcile failed: {rec_resp}"
    );
    assert_eq!(
        rec_resp["result"]["schema"],
        "aster.acp.session-reconcile-effects.v1"
    );
    assert_eq!(rec_resp["result"]["alreadyClear"], false);
    assert!(
        rec_resp["result"]["reconciledObligations"]
            .as_array()
            .is_some_and(|arr| arr.iter().any(|k| k == &orphan_key)),
        "reconciledObligations must include {orphan_key}: {rec_resp}"
    );
    assert!(
        rec_resp["result"]["workspaceDigest"]
            .as_str()
            .is_some_and(|d| d.starts_with("sha256:") && d.len() == 71),
        "workspaceDigest must be sha256:<64-hex>: {rec_resp}"
    );

    // Step 6: Second reconcile is idempotent (`alreadyClear: true`).
    let rec2_id = wire
        .request(
            "_aster/session/reconcile_effects/v1",
            json!({ "sessionId": session, "recoverRun": true }),
        )
        .await;
    let rec2_resp = wire.response(rec2_id).await;
    assert_eq!(rec2_resp["result"]["alreadyClear"], true);
    assert_eq!(rec2_resp["result"]["reconciledObligations"], json!([]));

    // Step 7: Subsequent prompt in the SAME session now succeeds!
    let next_id = wire
        .request(
            "session/prompt",
            json!({
                "sessionId": session,
                "prompt": [{ "type": "text", "text": "SAY: unlocked-and-continuing" }],
                "_meta": { "promptId": "p-unlocked" }
            }),
        )
        .await;
    let next_resp = wire.response(next_id).await;
    assert_eq!(
        next_resp["result"]["stopReason"], "end_turn",
        "reconciled session must succeed: {next_resp}"
    );
    wire.shutdown().await;

    // Step 8: Fresh reload confirms `interruptedTurnUnresolvedTool: false`.
    let mut wire = StdioWire::launch(&fixture);
    wire.initialize().await;
    let reload_id = wire
        .request(
            "session/load",
            json!({ "sessionId": session, "cwd": fixture.workspace, "mcpServers": [] }),
        )
        .await;
    let reload_resp = wire.response(reload_id).await;
    let final_log = FileLog::open(&effect_dir).expect("open final log");
    let final_facts = final_log.read(&thread).expect("read final facts");
    let final_probe = aster_effect::inspect_coding_phase(&final_facts).unwrap();
    let final_has_unknown =
        aster_core::fact_control::inspect_interrupted_turn(&fixture.workspace, &session);
    assert_eq!(
        reload_resp["result"]["_meta"]["interruptedTurnUnresolvedTool"],
        false,
        "reload_resp={reload_resp}, probe={final_probe:?}, state={final_has_unknown:?}, kinds={:?}",
        final_facts
            .iter()
            .map(|f| (&f.seq, &f.kind, &f.key))
            .collect::<Vec<_>>()
    );
    wire.shutdown().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn e2e_corrupted_integrity_log_fails_closed_and_recover_run_contract() {
    let model = spawn_mock_model();
    let fixture = E2eFixture::new(&model);

    // Create live session and verify `_aster/session/recover_run/v1`.
    let mut wire = StdioWire::launch(&fixture);
    wire.initialize().await;
    let session = wire.new_session(&fixture).await;

    let bad_recover = wire
        .request(
            "_aster/session/recover_run/v1",
            json!({ "sessionId": "nonexistent-session" }),
        )
        .await;
    assert!(wire.response(bad_recover).await.get("error").is_some());

    let ok_recover = wire
        .request(
            "_aster/session/recover_run/v1",
            json!({ "sessionId": session }),
        )
        .await;
    let ok_resp = wire.response(ok_recover).await;
    assert_eq!(
        ok_resp["result"]["schema"],
        "aster.acp.session-recover-run.v1"
    );
    assert_eq!(ok_resp["result"]["recovered"], true);

    let init_turn = wire
        .request(
            "session/prompt",
            json!({
                "sessionId": session,
                "prompt": [{ "type": "text", "text": "SAY: clean" }],
                "_meta": { "promptId": "p-clean" }
            }),
        )
        .await;
    assert_eq!(
        wire.response(init_turn).await["result"]["stopReason"],
        "end_turn"
    );
    wire.shutdown().await;

    // Inject a tampered `effect.reconciled` fact (forged digest key -> integrity_invalid).
    let effect_dir = aster_core::session_folder::effect_log_dir(&fixture.workspace, &session);
    let log = FileLog::open(&effect_dir).expect("open log");
    let thread = aster_core::fact_control::thread_for_session(&session);
    log.append(
        &thread,
        &[NewFact {
            kind: "effect.reconciled".into(),
            key: "effect-reconciled:forged-key-does-not-match-digest".into(),
            payload: json!({
                "schema": "aster.code.effect-reconciled.v1",
                "session_id": session,
                "thread_id": thread,
                "operator_action": "user_acknowledged_workspace_state",
                "reconciled_obligations": ["1:0:0:forged"],
                "workspace_digest": format!("sha256:{}", "0".repeat(64)),
                "reconciled_at_ms": 1_700_000_000_000u64,
            }),
        }],
        None,
    )
    .expect("append tampered fact");
    drop(log);

    // Relaunch and load: `_aster/session/reconcile_effects/v1` MUST fail closed.
    let mut wire = StdioWire::launch(&fixture);
    wire.initialize().await;
    let load_id = wire
        .request(
            "session/load",
            json!({ "sessionId": session, "cwd": fixture.workspace, "mcpServers": [] }),
        )
        .await;
    let _ = wire.response(load_id).await;

    let rec_id = wire
        .request(
            "_aster/session/reconcile_effects/v1",
            json!({ "sessionId": session, "recoverRun": true }),
        )
        .await;
    let rec_resp = wire.response(rec_id).await;
    assert!(
        rec_resp.get("error").is_some(),
        "corrupted integrity log must refuse reconciliation fail-closed: {rec_resp}"
    );
    assert!(
        rec_resp.to_string().contains("fact_log_integrity_invalid"),
        "expected fact_log_integrity_invalid: {rec_resp}"
    );

    // And prompt remains locked!
    let blocked_id = wire
        .request(
            "session/prompt",
            json!({
                "sessionId": session,
                "prompt": [{ "type": "text", "text": "SAY: must-fail" }],
                "_meta": { "promptId": "p-must-fail" }
            }),
        )
        .await;
    let blocked_resp = wire.response(blocked_id).await;
    assert!(
        blocked_resp.get("error").is_some(),
        "corrupted session must remain locked: {blocked_resp}"
    );
    wire.shutdown().await;
}

#[tokio::test]
async fn e2e_unattended_auto_verification_completes_cleanly_over_acp_stdio() {
    let model = spawn_mock_model();
    let fixture = E2eFixture::new(&model);
    let result_file = fixture.tmp.join("unattended-verify.result.json");
    let result_file_arg = result_file.to_string_lossy().into_owned();

    let mut wire = StdioWire::launch_with_args(
        &fixture,
        &[
            "--unattended",
            "--no-goal-continuation",
            "--engineering-policy",
            "none",
            "--result-file",
            &result_file_arg,
        ],
    );
    wire.initialize().await;
    let session = wire.new_session(&fixture).await;

    let prompt_id = wire
        .request(
            "session/prompt",
            json!({
                "sessionId": session,
                "prompt": [{ "type": "text", "text": "VERIFY_DELEGATE" }],
                "_meta": { "promptId": "p-unattended-verify" }
            }),
        )
        .await;
    let resp = wire.response(prompt_id).await;
    assert_eq!(
        resp["result"]["stopReason"], "end_turn",
        "unattended delegated verification must complete cleanly: {resp}"
    );

    let report: Value = serde_json::from_str(
        &std::fs::read_to_string(&result_file).expect("read unattended result file"),
    )
    .expect("parse unattended result JSON");
    assert_eq!(report["outcome"], "succeeded", "report: {report}");
    assert_eq!(report["reason"], "agent_end", "report: {report}");
    assert_eq!(report["terminalEvent"], true, "report: {report}");
    assert_eq!(report["errorCount"], 0, "report: {report}");
    wire.shutdown().await;
}

#[tokio::test]
async fn e2e_unattended_child_bash_timeout_under_process_host_settles_cleanly_without_lock() {
    let model = spawn_mock_model();
    let fixture = E2eFixture::new(&model);
    let result_file = fixture.tmp.join("unattended-bash-timeout.result.json");
    let result_file_arg = result_file.to_string_lossy().into_owned();

    let mut wire = StdioWire::launch_with_args(
        &fixture,
        &[
            "--unattended",
            "--no-goal-continuation",
            "--engineering-policy",
            "none",
            "--result-file",
            &result_file_arg,
        ],
    );
    wire.initialize().await;
    let session = wire.new_session(&fixture).await;

    let prompt_id = wire
        .request(
            "session/prompt",
            json!({
                "sessionId": session,
                "prompt": [{ "type": "text", "text": "VERIFY_TIMEOUT_SETTLE" }],
                "_meta": { "promptId": "p-unattended-timeout" }
            }),
        )
        .await;
    let resp = wire.response(prompt_id).await;
    assert_eq!(
        resp["result"]["stopReason"], "end_turn",
        "child bash timeout under process-host must settle cleanly without tool_effect_unresolved lock: {resp}"
    );

    let report: Value = serde_json::from_str(
        &std::fs::read_to_string(&result_file).expect("read unattended result file"),
    )
    .expect("parse unattended result JSON");
    assert_eq!(report["outcome"], "succeeded", "report: {report}");
    assert_eq!(report["reason"], "agent_end", "report: {report}");
    assert_eq!(report["terminalEvent"], true, "report: {report}");
    assert_eq!(report["errorCount"], 0, "report: {report}");
    wire.shutdown().await;
}

#[tokio::test]
async fn e2e_background_timeout_settles_before_followup_mutation() {
    let model = spawn_mock_model();
    let fixture = E2eFixture::new(&model);
    let mut wire = StdioWire::launch(&fixture);
    wire.initialize().await;
    let session = wire.new_session(&fixture).await;
    let mode = wire
        .request(
            "session/set_mode",
            json!({ "sessionId": session, "modeId":"yolo" }),
        )
        .await;
    let response = wire.response(mode).await;
    assert!(response.get("error").is_none(), "{response}");
    for prompt in ["VERIFY_BACKGROUND_TIMEOUT", "VERIFY_BACKGROUND_WRITE"] {
        let id = wire
            .request(
                "session/prompt",
                json!({
                    "sessionId": session,
                    "prompt": [{ "type": "text", "text": prompt }],
                    "_meta": { "promptId": prompt }
                }),
            )
            .await;
        let response = wire.response(id).await;
        assert_eq!(response["result"]["stopReason"], "end_turn", "{response}");
    }
    wire.shutdown().await;
    let dir = aster_core::session_folder::effect_log_dir(&fixture.workspace, &session);
    let thread = aster_core::fact_control::thread_for_session(&session);
    let facts = FileLog::open(&dir).unwrap().read(&thread).unwrap();
    let exits: Vec<_> = facts
        .iter()
        .filter(|fact| fact.kind == "background.output" && fact.payload["event"] == "exited")
        .collect();
    assert_eq!(
        exits.len(),
        1,
        "{:?}",
        facts.iter().map(|f| &f.kind).collect::<Vec<_>>()
    );
    assert_eq!(exits[0].payload["process_settled"], true);
    assert_eq!(exits[0].payload["disposition"], "timed_out");
    assert_eq!(
        std::fs::read_to_string(fixture.workspace.join("background-followup.txt")).unwrap(),
        "settled"
    );
}

async fn wait_for_file(path: &std::path::Path, what: &str) {
    let deadline = tokio::time::Instant::now() + Duration::from_secs(15);
    while tokio::time::Instant::now() < deadline {
        if path.exists() {
            return;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    panic!("timed out waiting for {what} at {}", path.display());
}

#[tokio::test]
async fn e2e_stdio_eof_during_never_replay_bash_settles_cleanly_without_orphan_obligation() {
    let model = spawn_mock_model();
    let fixture = E2eFixture::new(&model);
    let marker = fixture.workspace.join("stdio-eof-marker.txt");

    let mut wire = StdioWire::launch(&fixture);
    wire.initialize().await;
    let session = wire.new_session(&fixture).await;
    let mode_id = wire
        .request(
            "session/set_mode",
            json!({ "sessionId": session, "modeId": "yolo" }),
        )
        .await;
    let mode_resp = wire.response(mode_id).await;
    assert!(
        mode_resp.get("error").is_none(),
        "set_mode yolo failed: {mode_resp}"
    );

    let _prompt_id = wire
        .request(
            "session/prompt",
            json!({
                "sessionId": session,
                "prompt": [{ "type": "text", "text": format!("STDIO_EOF_BASH {}", marker.display()) }],
                "_meta": { "promptId": "p-stdio-eof" }
            }),
        )
        .await;

    // Wait until the `never_replay` bash command has durably prepared and started executing.
    wait_for_file(&marker, "never_replay bash marker").await;

    // Simulate clean client stdio EOF disconnect while bash is still running.
    let StdioWire {
        mut child,
        input,
        output: _output,
        ..
    } = wire;
    drop(input);
    let status = tokio::time::timeout(Duration::from_secs(20), child.wait())
        .await
        .expect("aster-acp must settle and exit after stdio EOF")
        .expect("wait aster-acp");
    assert!(
        status.success(),
        "aster-acp should exit cleanly after settling stdio EOF: {status:?}"
    );

    // Reconnect with a fresh aster-acp process and load the session.
    let mut wire = StdioWire::launch(&fixture);
    wire.initialize().await;
    let load_id = wire
        .request(
            "session/load",
            json!({ "sessionId": session, "cwd": fixture.workspace, "mcpServers": [] }),
        )
        .await;
    let load_resp = wire.response(load_id).await;
    assert_eq!(
        load_resp["result"]["_meta"]["interruptedTurnUnresolvedTool"], false,
        "graceful stdio EOF during never_replay bash must settle cleanly without unresolved obligation: {load_resp}"
    );
    assert_eq!(
        load_resp["result"]["_meta"]["unresolvedObligationIds"],
        json!([]),
        "expected empty unresolvedObligationIds after clean stdio EOF settlement: {load_resp}"
    );

    // Never replayed: marker must contain exactly 1 execution line.
    let lines = std::fs::read_to_string(&marker)
        .expect("read marker")
        .lines()
        .count();
    assert_eq!(lines, 1, "never_replay bash must not be replayed on reload");

    // Subsequent prompt in the same session succeeds without needing /reconcile.
    let next_id = wire
        .request(
            "session/prompt",
            json!({
                "sessionId": session,
                "prompt": [{ "type": "text", "text": "SAY: continued-after-eof" }],
                "_meta": { "promptId": "p-after-eof" }
            }),
        )
        .await;
    let next_resp = wire.response(next_id).await;
    assert_eq!(
        next_resp["result"]["stopReason"], "end_turn",
        "reconnected session after clean stdio EOF must continue normally: {next_resp}"
    );
    wire.shutdown().await;
}

#[tokio::test]
async fn e2e_hard_kill_during_never_replay_bash_surfaces_obligations_no_replay_and_reconciles() {
    let model = spawn_mock_model();
    let fixture = E2eFixture::new(&model);
    let marker = fixture.workspace.join("hard-kill-marker.txt");

    let mut wire = StdioWire::launch(&fixture);
    wire.initialize().await;
    let session = wire.new_session(&fixture).await;
    let mode_id = wire
        .request(
            "session/set_mode",
            json!({ "sessionId": session, "modeId": "yolo" }),
        )
        .await;
    let mode_resp = wire.response(mode_id).await;
    assert!(
        mode_resp.get("error").is_none(),
        "set_mode yolo failed: {mode_resp}"
    );

    let _prompt_id = wire
        .request(
            "session/prompt",
            json!({
                "sessionId": session,
                "prompt": [{ "type": "text", "text": format!("HARD_KILL_BASH {}", marker.display()) }],
                "_meta": { "promptId": "p-hard-kill" }
            }),
        )
        .await;

    // Wait until the `never_replay` bash command has durably prepared and executed its side effect.
    wait_for_file(&marker, "hard-kill bash marker").await;

    // Hard-kill aster-acp mid-tool before `tool.result` can commit.
    let StdioWire {
        mut child,
        input: _input,
        output: _output,
        ..
    } = wire;
    child.start_kill().expect("SIGKILL aster-acp");
    let _ = child.wait().await;

    // Reconnect and call `session/load`: must surface `interruptedTurnUnresolvedTool: true`
    // AND exact non-empty `unresolvedObligationIds`.
    let mut wire = StdioWire::launch(&fixture);
    wire.initialize().await;
    let load_id = wire
        .request(
            "session/load",
            json!({ "sessionId": session, "cwd": fixture.workspace, "mcpServers": [] }),
        )
        .await;
    let load_resp = wire.response(load_id).await;
    assert_eq!(
        load_resp["result"]["_meta"]["interruptedTurnUnresolvedTool"], true,
        "hard-killed mid-never_replay session must surface interruptedTurnUnresolvedTool: {load_resp}"
    );
    let surfaced_obligations = load_resp["result"]["_meta"]["unresolvedObligationIds"]
        .as_array()
        .expect("unresolvedObligationIds array")
        .clone();
    assert!(
        !surfaced_obligations.is_empty(),
        "hard-killed mid-never_replay session must surface exact obligation ids: {load_resp}"
    );

    // Ordinary prompt must fail closed with `tool_effect_unresolved` and never replay bash.
    let blocked_id = wire
        .request(
            "session/prompt",
            json!({
                "sessionId": session,
                "prompt": [{ "type": "text", "text": "SAY: must-fail-closed" }],
                "_meta": { "promptId": "p-hard-kill-blocked" }
            }),
        )
        .await;
    let blocked_resp = wire.response(blocked_id).await;
    assert_eq!(
        blocked_resp["error"]["data"]["kind"], "tool_effect_unresolved",
        "expected structured tool_effect_unresolved error: {blocked_resp}"
    );
    assert_eq!(
        blocked_resp["error"]["data"]["recovery"]["reconcileMethod"],
        "aster/session/reconcile_effects/v1",
        "recovery payload must advertise host reconciliation method: {blocked_resp}"
    );
    let lines = std::fs::read_to_string(&marker)
        .expect("read marker")
        .lines()
        .count();
    assert_eq!(
        lines, 1,
        "never_replay bash must NEVER be replayed across reconnect or failed prompt"
    );

    // Explicit host reconciliation clears exact obligations and unlocks the session.
    let rec_id = wire
        .request(
            "_aster/session/reconcile_effects/v1",
            json!({ "sessionId": session, "recoverRun": true }),
        )
        .await;
    let rec_resp = wire.response(rec_id).await;
    assert!(
        rec_resp.get("error").is_none(),
        "reconcile failed: {rec_resp}"
    );
    assert_eq!(rec_resp["result"]["alreadyClear"], false);
    assert_eq!(
        rec_resp["result"]["reconciledObligations"],
        Value::Array(surfaced_obligations)
    );

    let next_id = wire
        .request(
            "session/prompt",
            json!({
                "sessionId": session,
                "prompt": [{ "type": "text", "text": "SAY: unlocked-after-hard-kill" }],
                "_meta": { "promptId": "p-hard-kill-unlocked" }
            }),
        )
        .await;
    let next_resp = wire.response(next_id).await;
    assert_eq!(
        next_resp["result"]["stopReason"], "end_turn",
        "session must continue cleanly after host reconciliation: {next_resp}"
    );
    wire.shutdown().await;

    // Fresh reload confirms zero remaining obligations.
    let mut wire = StdioWire::launch(&fixture);
    wire.initialize().await;
    let reload_id = wire
        .request(
            "session/load",
            json!({ "sessionId": session, "cwd": fixture.workspace, "mcpServers": [] }),
        )
        .await;
    let reload_resp = wire.response(reload_id).await;
    assert_eq!(
        reload_resp["result"]["_meta"]["interruptedTurnUnresolvedTool"],
        false
    );
    assert_eq!(
        reload_resp["result"]["_meta"]["unresolvedObligationIds"],
        json!([])
    );
    wire.shutdown().await;
}
