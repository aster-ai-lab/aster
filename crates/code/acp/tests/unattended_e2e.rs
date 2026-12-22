//! `aster-acp --unattended` through the shipped binary against a local
//! OpenAI-compatible model. The same task in an interactive launch is the pin:
//! no host bind, and harness state stays where it always was.

use std::cell::{Cell, RefCell};
use std::io::{Read, Write};
use std::net::{SocketAddr, TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::rc::Rc;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use agent_client_protocol as acp;
#[path = "long_horizon/artifact.rs"]
mod artifact;
#[path = "long_horizon/candidate.rs"]
mod candidate;
#[path = "unattended_e2e/convergence.rs"]
mod convergence;
#[path = "unattended_e2e/fresh_review.rs"]
mod fresh_review;
#[path = "unattended_e2e/goal_feedback.rs"]
mod goal_feedback;
#[path = "unattended_e2e/permission_modes.rs"]
mod permission_modes;
#[path = "unattended_e2e/provider_failures.rs"]
mod provider_failures;
use async_trait::async_trait;
use tokio_util::compat::{TokioAsyncReadCompatExt, TokioAsyncWriteCompatExt};

const MODEL_ID: &str = "mock/gpt";

#[derive(Default)]
struct Script {
    convergence: convergence::ObservationScript,
    fresh_review: fresh_review::FreshReviewScript,
    bodies: Vec<String>,
    asked: bool,
    feedback_required: bool,
    feedback_seen: bool,
    delivered: bool,
    rejected_judgments: usize,
    searches: usize,
    written: bool,
    verified: bool,
    verification_attempts: usize,
    bashed: bool,
    skilled: bool,
    tool_seq: u64,
    refusal_requests: usize,
    child_refusal_requests: usize,
    child_parent_requests: usize,
    child_delegated: bool,
    child_failure_returned: bool,
    state_cycle_requests: usize,
    external_source: Option<PathBuf>,
    reuse_source_id: bool,
}

/// Searches the unattended model makes before writing: the bm25 query rides
/// the persistent `aster-vec` index, the grep one the trigram candidates.
const SEARCHES: [(&str, &str); 2] = [("bm25", "answer notes"), ("grep", "UNIVERSE")];

/// A SLOW-TASK parent request answers with text after this long, so every
/// attempt ends without tools and the host keeps continuing.
const SLOW_REPLY: Duration = Duration::from_millis(3500);

struct AgentProc {
    child: tokio::process::Child,
    conn: Rc<acp::ClientSideConnection>,
    permission_asks: Rc<Cell<u32>>,
    approve_permissions: Rc<Cell<bool>>,
    permission_ids: Rc<RefCell<Vec<String>>>,
    notifications: Rc<RefCell<Vec<serde_json::Value>>>,
}

impl Drop for AgentProc {
    fn drop(&mut self) {
        let _ = self.child.start_kill();
    }
}

fn isolate(label: &str) -> PathBuf {
    let path = std::env::temp_dir().join(format!(
        "aster-unattended-{label}-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|elapsed| elapsed.as_nanos())
            .unwrap_or(0)
    ));
    std::fs::create_dir_all(&path).expect("temp dir");
    path
}

fn write_acl(dir: &Path, base_url: &str) -> PathBuf {
    let path = dir.join("config.acl");
    std::fs::write(
        &path,
        format!(
            r#"
providers "mock" {{
  base_url = "{base_url}"
  api_key = "test"
  models "gpt" {{
  }}
}}
default_model = "{MODEL_ID}"
"#
        ),
    )
    .expect("acl");
    path
}

fn spawn_mock() -> (SocketAddr, Arc<Mutex<Script>>) {
    let listener = TcpListener::bind("127.0.0.1:0").expect("bind mock");
    let addr = listener.local_addr().expect("mock addr");
    let script = Arc::new(Mutex::new(Script::default()));
    let shared = Arc::clone(&script);
    std::thread::spawn(move || {
        for stream in listener.incoming() {
            let Ok(mut stream) = stream else { continue };
            let shared = Arc::clone(&shared);
            std::thread::spawn(move || {
                let _ = stream.set_read_timeout(Some(Duration::from_secs(20)));
                if let Some(body) = read_http_body(&mut stream) {
                    let hold_fresh_review = body
                        .contains("Drop claims that a check already proved the task.")
                        .then(|| shared.lock().unwrap().fresh_review.held.take())
                        .flatten();
                    if let Some(held) = hold_fresh_review {
                        held.send(stream).unwrap();
                        return;
                    }
                    let response = {
                        let mut guard = shared.lock().expect("mock");
                        guard.bodies.push(body.clone());
                        decide(&body, &mut guard)
                    };
                    if body.contains("SLOW-TASK") && body.contains("\"write\"") {
                        std::thread::sleep(SLOW_REPLY);
                    }
                    let _ = write_http(&mut stream, &response);
                }
            });
        }
    });
    (addr, script)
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

fn reply_text(text: &str, streaming: bool) -> String {
    if !streaming {
        return serde_json::json!({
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
    let chunk = serde_json::json!({ "choices": [{ "delta": { "content": text } }] });
    let done = serde_json::json!({ "choices": [{ "delta": {}, "finish_reason": "stop" }] });
    format!("data: {chunk}\n\ndata: {done}\n\ndata: [DONE]\n\n")
}

fn reply_tool(name: &str, args: serde_json::Value, seq: u64, streaming: bool) -> String {
    let id = format!("call_{name}_{seq}");
    let args = args.to_string();
    if !streaming {
        return serde_json::json!({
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
                        "function": { "name": name, "arguments": args }
                    }]
                },
                "finish_reason": "tool_calls"
            }],
            "usage": { "prompt_tokens": 1, "completion_tokens": 1, "total_tokens": 2 }
        })
        .to_string();
    }
    let chunk = serde_json::json!({
        "choices": [{
            "delta": {
                "tool_calls": [{
                    "index": 0,
                    "id": id,
                    "function": { "name": name, "arguments": args }
                }]
            }
        }]
    });
    let done = serde_json::json!({ "choices": [{ "delta": {}, "finish_reason": "tool_calls" }] });
    format!("data: {chunk}\n\ndata: {done}\n\ndata: [DONE]\n\n")
}

/// A model that asks once, writes once, then checks with a read-only tool
/// and stops whenever the last message is a tool result.
fn decide(raw: &str, script: &mut Script) -> String {
    let parsed: serde_json::Value = serde_json::from_str(raw).unwrap_or(serde_json::Value::Null);
    if let Some(body) = provider_failures::planning_reply(&parsed) {
        return body;
    }
    let streaming = parsed["stream"].as_bool().unwrap_or(false);
    if let Some(response) = fresh_review::reply(&parsed, &mut script.fresh_review, streaming) {
        return response;
    }
    if raw.contains("context-compaction engine") {
        if script.convergence.source.is_some() {
            script.convergence.compactions += 1;
            return reply_text("Goal: observe source.txt. Earlier observations are already recorded; continue from the latest result.", streaming);
        }
        return reply_text(
            "Goal: write answer.txt for UNATTENDED-TASK. The file exists. No check proved the task.",
            streaming,
        );
    }
    if raw.contains("You extract durable") {
        return reply_text("{\"items\":[]}", false);
    }
    let tool_names: Vec<&str> = parsed["tools"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|tool| tool["function"]["name"].as_str())
        .collect();
    let missing = script.feedback_required && !script.delivered;
    let judgment = serde_json::json!({"achieved": script.written && script.verified && !missing && !raw.contains("STALLED-GOAL"),
        "progress": if script.verified { 1.0 } else { 0.0 },
        "remaining_criteria": if missing { goal_feedback::criteria() } else { vec![] }});
    let checking = tool_names.contains(&"emit_goal_achievement")
        || parsed["response_format"]["json_schema"]["name"] == "goal_achievement"
        || parsed["messages"].as_array().is_some_and(|messages| messages.iter().any(|message| {
            message["role"] == "system" && message["content"].as_str().is_some_and(|text| text.starts_with("You are an evaluation assistant. Given a goal with success criteria and the current state, evaluate progress."))
        }));
    if checking && missing {
        script.rejected_judgments += 1;
    }
    if tool_names.contains(&"emit_goal_achievement") {
        script.tool_seq += 1;
        return reply_tool(
            "emit_goal_achievement",
            judgment,
            script.tool_seq,
            streaming,
        );
    }
    if parsed["response_format"]["json_schema"]["name"] == "goal_achievement" {
        return reply_text(&judgment.to_string(), streaming);
    }
    if parsed["messages"].as_array().is_some_and(|messages| {
        messages.iter().any(|message| {
            message["role"] == "system"
                && message["content"].as_str().is_some_and(|text| {
                    text.starts_with("You are an evaluation assistant. Given a goal with success criteria and the current state, evaluate progress.")
                })
        })
    }) {
        return reply_text(&judgment.to_string(), streaming);
    }
    if script.convergence.source.is_some() && tool_names.contains(&"read") {
        return convergence::observation_reply(&mut script.convergence, streaming);
    }
    if raw.contains("STATE-CYCLE-TASK") && tool_names.contains(&"write") {
        script.state_cycle_requests += 1;
        if script.state_cycle_requests == 2 {
            if let Some(path) = &script.external_source {
                std::fs::write(path, "external-input").expect("controlled external input");
            }
        }
        script.tool_seq += 1;
        return reply_tool(
            "write",
            serde_json::json!({"file_path":"source.txt", "content":if script.state_cycle_requests % 2 == 1 { "B" } else { "A" }}),
            if script.reuse_source_id {
                1
            } else {
                script.tool_seq
            },
            streaming,
        );
    }
    if raw.contains("CHILD-REFUSAL-TASK") && !tool_names.is_empty() {
        script.tool_seq += 1;
        if !tool_names.contains(&"task") && tool_names.contains(&"read") {
            script.child_refusal_requests += 1;
            return reply_tool(
                "read",
                serde_json::json!({"file_path":"source.txt"}),
                script.tool_seq,
                streaming,
            );
        }
        script.child_parent_requests += 1;
        if !script.child_delegated {
            script.child_delegated = true;
            return reply_tool(
                "task",
                serde_json::json!({"agent":"explore","description":"Read source","prompt":"CHILD-REFUSAL-TASK read source.txt."}),
                script.tool_seq,
                streaming,
            );
        }
        script.child_failure_returned = raw.contains("run.tool_refusal_cycle:");
        return reply_text("The child stopped after repeated tool refusals.", streaming);
    }
    if !raw.contains("UNATTENDED-TASK") || tool_names.is_empty() {
        return reply_text("ok", streaming);
    }
    // The read-only explorer automatic delegation starts before the parent.
    if !tool_names.contains(&"write") {
        return reply_text("explored: notes.md holds the answer", streaming);
    }
    let last_role = parsed["messages"]
        .as_array()
        .and_then(|messages| messages.last())
        .and_then(|message| message["role"].as_str())
        .unwrap_or("");
    if last_role == "user" {
        script.verified = false;
    }
    if raw.contains("SLOW-TASK") {
        return reply_text("still thinking", streaming);
    }
    script.tool_seq += 1;
    let seq = script.tool_seq;
    if raw.contains("REPEATED-REFUSAL-TASK") {
        script.refusal_requests += 1;
        return reply_tool(
            "read",
            serde_json::json!({"file_path":"source.txt"}),
            seq,
            streaming,
        );
    }
    if !script.asked && raw.contains("ASK-FIRST") {
        script.asked = true;
        return reply_tool(
            "ask_user",
            serde_json::json!({ "question": "Which file name should I use?" }),
            seq,
            streaming,
        );
    }
    if raw.contains("INCIDENT-GREP-FIRST") && script.searches == 0 {
        script.searches += 1;
        return reply_tool(
            "search",
            serde_json::json!({
                "mode": "grep",
                "query": "aster-convergence-plan\\.html|native-client-architecture\\.md|target-goal-issues|target-issue-search|\\.kimi-tmp",
                "path": ".",
                "include": "*.{md,html,toml,yml,yaml,json,acl,justfile}",
                "output_mode": "content",
                "limit": 40
            }),
            seq,
            streaming,
        );
    }
    if raw.contains("SEARCH-FIRST") && script.searches < SEARCHES.len() {
        let (mode, query) = SEARCHES[script.searches];
        script.searches += 1;
        return reply_tool(
            "search",
            serde_json::json!({ "mode": mode, "query": query }),
            seq,
            streaming,
        );
    }
    if raw.contains("MISSING-SKILL-FIRST") && !script.skilled {
        script.skilled = true;
        return reply_tool(
            "Skill",
            serde_json::json!({ "skill_name": "not-installed" }),
            seq,
            streaming,
        );
    }
    if raw.contains("BASH-FIRST") && !script.bashed {
        script.bashed = true;
        return reply_tool(
            "bash",
            serde_json::json!({ "command": "echo BASH-RAN" }),
            seq,
            streaming,
        );
    }
    if script.feedback_required
        && !script.delivered
        && raw.contains("Previous goal judgment feedback")
    {
        script.feedback_seen = goal_feedback::received(&parsed);
        if script.feedback_seen {
            script.delivered = true;
            script.verified = false;
            return reply_tool(
                "write",
                serde_json::json!({"file_path":"mutation.report.json", "content":"{\"verified\":true}\n"}),
                seq,
                streaming,
            );
        }
    }
    if !script.written {
        script.written = true;
        return reply_tool(
            "write",
            serde_json::json!({ "file_path": "answer.txt", "content": "42\n" }),
            seq,
            streaming,
        );
    }
    if !script.verified && raw.contains("Execute only the current admitted step `task`") {
        script.verified = true;
        script.verification_attempts += 1;
        return reply_tool(
            "bash",
            serde_json::json!({
                "command": if script.feedback_required && script.delivered { r#"test -f mutation.report.json && test "$(cat mutation.report.json)" = '{"verified":true}'"# } else { "test -f answer.txt && test \"$(cat answer.txt)\" = 42" },
                "sandbox_permissions": "require_escalated",
                "justification": "Verify the private fixture through approved host execution"
            }),
            seq,
            streaming,
        );
    }
    if last_role == "tool" {
        return reply_text("verified", streaming);
    }
    reply_tool(
        "read",
        serde_json::json!({ "file_path": "answer.txt" }),
        seq,
        streaming,
    )
}

struct TestClient {
    permission_asks: Rc<Cell<u32>>,
    approve_permissions: Rc<Cell<bool>>,
    permission_ids: Rc<RefCell<Vec<String>>>,
    notifications: Rc<RefCell<Vec<serde_json::Value>>>,
}

#[async_trait(?Send)]
impl acp::Client for TestClient {
    async fn request_permission(
        &self,
        args: acp::RequestPermissionRequest,
    ) -> Result<acp::RequestPermissionResponse, acp::Error> {
        self.permission_asks.set(self.permission_asks.get() + 1);
        self.permission_ids
            .borrow_mut()
            .push(args.tool_call.tool_call_id.to_string());
        let outcome = if self.approve_permissions.get() {
            args.options
                .iter()
                .find(|option| option.kind == acp::PermissionOptionKind::AllowOnce)
                .map(|option| {
                    acp::RequestPermissionOutcome::Selected(acp::SelectedPermissionOutcome::new(
                        option.option_id.clone(),
                    ))
                })
                .unwrap_or(acp::RequestPermissionOutcome::Cancelled)
        } else {
            acp::RequestPermissionOutcome::Cancelled
        };
        Ok(acp::RequestPermissionResponse::new(outcome))
    }

    async fn ext_notification(&self, args: acp::ExtNotification) -> Result<(), acp::Error> {
        if args.method.as_ref() == "aster/session_notification" {
            self.notifications
                .borrow_mut()
                .push(serde_json::from_str(args.params.get()).expect("Aster session notification"));
        }
        Ok(())
    }

    async fn session_notification(&self, args: acp::SessionNotification) -> Result<(), acp::Error> {
        self.notifications
            .borrow_mut()
            .push(serde_json::to_value(args).expect("notification"));
        Ok(())
    }
}

async fn spawn_agent(
    workspace: &Path,
    config: &Path,
    home: &Path,
    tmp: &Path,
    extra: &[&str],
) -> AgentProc {
    let bin = candidate::Candidate::acp_binary(
        env!("CARGO_BIN_EXE_aster-acp"),
        env!("ASTER_PAIR_BUILD_ID"),
    );
    let mut child = tokio::process::Command::new(bin)
        .args(extra)
        .arg("--cwd")
        .arg(workspace)
        .env("ASTER_CONFIG", config)
        .env("ASTER_DISABLE_GROK_ACCOUNT", "1")
        .env("ASTER_DISABLE_CURSOR_ACCOUNT", "1")
        .env("XAI_API_KEY", "sk-dummy-not-a-model")
        .env("HOME", home)
        .env("GROK_HOME", home.join("grok"))
        .env("TMPDIR", tmp)
        .env("TMP", tmp)
        .env("TEMP", tmp)
        .env_remove("XDG_RUNTIME_DIR")
        .env("XDG_STATE_HOME", home.join(".local/state"))
        .env("LOCALAPPDATA", home.join("AppData/Local"))
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .expect("spawn aster-acp");
    let stdout = child.stdout.take().expect("stdout").compat();
    let stdin = child.stdin.take().expect("stdin").compat_write();
    let permission_asks = Rc::new(Cell::new(0));
    let approve_permissions = Rc::new(Cell::new(false));
    let permission_ids = Rc::new(RefCell::new(Vec::new()));
    let notifications = Rc::new(RefCell::new(Vec::new()));
    let client = TestClient {
        permission_asks: Rc::clone(&permission_asks),
        approve_permissions: Rc::clone(&approve_permissions),
        permission_ids: Rc::clone(&permission_ids),
        notifications: Rc::clone(&notifications),
    };
    let (conn, io) = acp::ClientSideConnection::new(client, stdin, stdout, |fut| {
        tokio::task::spawn_local(fut);
    });
    tokio::task::spawn_local(async move {
        let _ = io.await;
    });
    AgentProc {
        child,
        conn: Rc::new(conn),
        permission_asks,
        approve_permissions,
        permission_ids,
        notifications,
    }
}

async fn open(agent: &AgentProc, workspace: &Path) -> acp::SessionId {
    acp::Agent::initialize(
        agent.conn.as_ref(),
        acp::InitializeRequest::new(acp::ProtocolVersion::V1),
    )
    .await
    .expect("initialize");
    acp::Agent::new_session(
        agent.conn.as_ref(),
        acp::NewSessionRequest::new(workspace.to_path_buf()),
    )
    .await
    .expect("new session")
    .session_id
}

async fn say(
    agent: &AgentProc,
    session: &acp::SessionId,
    text: &str,
) -> acp::Result<acp::PromptResponse> {
    let request = acp::PromptRequest::new(
        session.clone(),
        vec![acp::ContentBlock::Text(acp::TextContent::new(text))],
    );
    tokio::time::timeout(
        Duration::from_secs(180),
        acp::Agent::prompt(agent.conn.as_ref(), request),
    )
    .await
    .expect("prompt timed out")
}

fn entries(dir: &Path) -> Vec<String> {
    let mut names = std::fs::read_dir(dir)
        .map(|entries| {
            entries
                .flatten()
                .map(|entry| entry.file_name().to_string_lossy().into_owned())
                .collect::<Vec<_>>()
        })
        .unwrap_or_default();
    names.sort();
    names
}

// Keep observation independent of the executable. The run directory must
// survive cleanups of the child process's private temporary directory.
fn unattended_parent(home: &Path) -> PathBuf {
    if cfg!(target_os = "macos") {
        home.join("Library/Application Support/Aster/State/unattended-runs")
    } else if cfg!(windows) {
        home.join("AppData/Local/Aster/State/unattended-runs")
    } else {
        home.join(".local/state/aster/unattended-runs")
    }
}

fn private_fixture_facts(root: &Path) -> Vec<serde_json::Value> {
    let mut pending = vec![root.to_path_buf()];
    let mut facts = Vec::new();
    while let Some(path) = pending.pop() {
        // Temp trees can vanish between turns (drop/cleanup races); skip gone dirs.
        let Ok(entries) = std::fs::read_dir(&path) else {
            continue;
        };
        for entry in entries.flatten() {
            let Ok(kind) = entry.file_type() else {
                continue;
            };
            if kind.is_dir() {
                pending.push(entry.path());
            } else if kind.is_file() && entry.path().extension().is_some_and(|ext| ext == "jsonl") {
                let Ok(bytes) = std::fs::read(entry.path()) else {
                    continue;
                };
                assert!(bytes.len() < 4 * 1024 * 1024, "bounded synthetic fact log");
                let Ok(text) = String::from_utf8(bytes) else {
                    continue;
                };
                facts.extend(
                    text.lines()
                        .filter_map(|line| serde_json::from_str::<serde_json::Value>(line).ok()),
                );
            }
        }
    }
    facts
}

#[tokio::test(flavor = "current_thread")]
async fn default_goal_stagnation_writes_a_terminal_result_before_the_deadline() {
    tokio::task::LocalSet::new().run_until(async {
        let workspace = isolate("stalled-goal-ws");
        let outside = isolate("stalled-goal-state");
        let home = isolate("stalled-goal-home");
        let tmp = isolate("stalled-goal-tmp");
        let (addr, script) = spawn_mock();
        let config = write_acl(&outside, &format!("http://{addr}/v1"));
        let result_file = outside.join("result.json");
        let result_arg = result_file.display().to_string();
        let agent = spawn_agent(&workspace, &config, &home, &tmp, &[
            "--unattended", "--max-execution-ms", "60000", "--result-file", &result_arg,
        ]).await;
        let session = open(&agent, &workspace).await;
        let response = tokio::time::timeout(Duration::from_secs(10), say(
            &agent, &session, "UNATTENDED-TASK STALLED-GOAL write answer.txt and finish",
        )).await;
        // Check the same preconditions before interpreting a timeout: this
        // fixture really wrote, verified, then repeated read-only slices.
        let facts = private_fixture_facts(&unattended_parent(&home));
        let verified = facts.iter().find(|fact| fact["type"] == "turn.complete" && fact["payload"]["terminal"] == "verified").expect("a gate-verified real mutation")["seq"].as_u64().unwrap();
        assert!(facts.iter().any(|fact| fact["type"] == "tool.result"
            && fact["payload"]["receipt"]["effects"]["completeness"] == "complete"
            && fact["payload"]["receipt"]["effects"]["changes"].as_array().is_some_and(|changes| changes.iter().any(|change| change["path"] == "answer.txt" && change["before"]["kind"] == "missing" && change["after"]["kind"] == "file"))));
        assert!(facts.iter().any(|fact| fact["seq"].as_u64() > Some(verified) && fact["type"] == "tool.result"
            && fact["payload"]["receipt"]["outcome"] == "succeeded"
            && fact["payload"]["receipt"]["effects"]["changes"].as_array().is_some_and(Vec::is_empty)));
        assert!(!facts.iter().any(|fact| matches!(fact["type"].as_str(), Some("aster.goal.step.accepted" | "aster.goal.completed"))));
        assert_eq!(std::fs::read_to_string(workspace.join("answer.txt")).unwrap(), "42\n");
        let script = script.lock().unwrap();
        eprintln!("STALLED_GOAL_OBSERVATION {}", serde_json::json!({
            "workspace": workspace, "privateState": unattended_parent(&home),
            "written": script.written, "verificationAttempts": script.verification_attempts,
            "modelCalls": script.bodies.len(), "verifiedSequence": verified,
            "slices": facts.iter().filter(|fact| fact["type"] == "aster.goal.slice.admitted").count(),
            "resultExists": result_file.is_file(), "timedOut": response.is_err(),
        }));
        assert!(script.verification_attempts > 0);
        assert!(script.bodies.len() < 50, "{} local calls indicate continued idle admission", script.bodies.len());
        drop(script);
        let response = response.expect("default goal must stop admitting idle slices before the run deadline");
        // A rejected goal judgment is not converted into a successful goal.
        assert!(response.is_err());
        let record: serde_json::Value = serde_json::from_slice(&std::fs::read(&result_file).expect("terminal result")).unwrap();
        assert_eq!(record["outcome"], "failed", "{record}");
        assert_eq!(record["reason"], "execution_failed", "{record}");
        assert!(record["lastError"].as_str().unwrap().contains("goal.continuation_stopped"), "{record}");
        assert!(record["lastError"].as_str().unwrap().contains("needs_input"), "{record}");
        assert!(record["durationMs"].as_u64() < Some(10_000), "{record}");
        eprintln!("STALLED_GOAL_RESULT {record}");
    }).await;
}

#[tokio::test(flavor = "current_thread")]
async fn an_interactive_run_stops_generating_after_repeated_original_refusals() {
    tokio::task::LocalSet::new().run_until(async {
        let workspace = isolate("refusal-ws");
        let outside = isolate("refusal-state");
        let home = isolate("refusal-home");
        let tmp = isolate("refusal-tmp");
        std::fs::write(workspace.join("source.txt"), "unchanged source").unwrap();
        let (addr, script) = spawn_mock();
        let config = write_acl(&outside, &format!("http://{addr}/v1"));
        let agent = spawn_agent(&workspace, &config, &home, &tmp, &[]).await;
        let session = open(&agent, &workspace).await;
        let started = std::time::Instant::now();
        let response = tokio::time::timeout(Duration::from_secs(5), say(
            &agent, &session, "UNATTENDED-TASK REPEATED-REFUSAL-TASK inspect source.txt",
        )).await.expect("the original Run must stop before any long execution deadline");
        let error = response.expect_err("a refused execution loop is not successful completion");
        assert!(format!("{error:?}").contains("run.tool_refusal_cycle:"), "{error:?}");
        let calls = script.lock().unwrap().refusal_requests;
        let facts = private_fixture_facts(&workspace);
        let succeeded = facts.iter().filter(|fact| fact["type"] == "tool.result" && fact["payload"]["receipt"]["outcome"] == "succeeded").count();
        let denied = facts.iter().filter(|fact| fact["type"] == "tool.result" && fact["payload"]["receipt"]["outcome"] == "denied").count();
        assert_eq!(succeeded, 3);
        assert_eq!(denied, 2);
        assert_eq!(calls, 5);
        assert_eq!(std::fs::read_to_string(workspace.join("source.txt")).unwrap(), "unchanged source");
        eprintln!("ACP_REFUSAL_CYCLE_OBSERVATION {}", serde_json::json!({"workspace":workspace,"modelCalls":calls,"successfulReceipts":succeeded,"deniedReceipts":denied,"promptMs":started.elapsed().as_millis()}));
    }).await;
}

#[tokio::test(flavor = "current_thread")]
async fn a_delegated_child_refusal_returns_to_the_actual_acp_parent() {
    tokio::task::LocalSet::new().run_until(async {
        let workspace = isolate("child-refusal-ws");
        let outside = isolate("child-refusal-state");
        let home = isolate("child-refusal-home");
        let tmp = isolate("child-refusal-tmp");
        std::fs::write(workspace.join("source.txt"), "unchanged source").unwrap();
        let (addr, script) = spawn_mock();
        let config = write_acl(&outside, &format!("http://{addr}/v1"));
        let agent = spawn_agent(&workspace, &config, &home, &tmp, &[]).await;
        agent.approve_permissions.set(true);
        let session = open(&agent, &workspace).await;
        let started = std::time::Instant::now();
        let response = tokio::time::timeout(Duration::from_secs(5), say(&agent, &session,
            "UNATTENDED-TASK CHILD-REFUSAL-TASK delegate reading source.txt.",
        )).await.expect("the actual child and parent must settle promptly");
        assert!(response.is_ok(), "the parent can report the child's failure: {response:?}");
        assert!(agent.permission_asks.get() > 0, "the actual parent authorization must be exercised");
        let script = script.lock().unwrap();
        assert!(script.child_failure_returned, "the original child failure must reach the parent model");
        assert_eq!(script.child_refusal_requests, 5);
        assert_eq!(script.child_parent_requests, 2);
        let facts = private_fixture_facts(&workspace);
        let child_receipts: Vec<_> = facts.iter().filter(|fact| fact["type"] == "tool.result" && fact["payload"]["receipt"]["identity"]["admission"].is_null()).collect();
        let succeeded = child_receipts.iter().filter(|fact| fact["payload"]["receipt"]["outcome"] == "succeeded").count();
        let denied = child_receipts.iter().filter(|fact| fact["payload"]["receipt"]["outcome"] == "denied").count();
        assert_eq!((succeeded, denied), (3, 2));
        assert!(facts.iter().any(|fact| fact["type"] == "tool.result" && fact["payload"]["receipt"]["identity"]["admission"].is_object() && fact["payload"].to_string().contains("run.tool_refusal_cycle:")));
        assert_eq!(std::fs::read_to_string(workspace.join("source.txt")).unwrap(), "unchanged source");
        eprintln!("ACP_CHILD_REFUSAL_OBSERVATION {}", serde_json::json!({"workspace":workspace,"childModelCalls":script.child_refusal_requests,"parentModelCalls":script.child_parent_requests,"successfulChildReceipts":succeeded,"deniedChildReceipts":denied,"promptMs":started.elapsed().as_millis()}));
    }).await;
}

#[tokio::test(flavor = "current_thread")]
async fn a_successful_write_cycle_stops_before_another_actual_acp_generation() {
    actual_write_cycle(false, false).await;
}

#[tokio::test(flavor = "current_thread")]
async fn one_external_edit_does_not_disable_later_actual_acp_cycle_detection() {
    actual_write_cycle(true, false).await;
}

#[tokio::test(flavor = "current_thread")]
async fn reused_model_ids_keep_distinct_actual_acp_authorizations_and_rows() {
    actual_write_cycle(false, true).await;
}

async fn actual_write_cycle(external: bool, reused: bool) {
    tokio::task::LocalSet::new().run_until(async {
        let workspace = isolate("state-cycle-ws");
        let outside = isolate("state-cycle-state");
        let home = isolate("state-cycle-home");
        let tmp = isolate("state-cycle-tmp");
        std::fs::write(workspace.join("source.txt"), "A").unwrap();
        let (addr, script) = spawn_mock();
        script.lock().unwrap().reuse_source_id = reused;
        if external {
            script.lock().unwrap().external_source = Some(workspace.join("source.txt"));
        }
        let config = write_acl(&outside, &format!("http://{addr}/v1"));
        let agent = spawn_agent(&workspace, &config, &home, &tmp, &[]).await;
        agent.approve_permissions.set(true);
        let session = open(&agent, &workspace).await;
        let started = std::time::Instant::now();
        let response = tokio::time::timeout(Duration::from_secs(5), say(&agent, &session,
            "UNATTENDED-TASK STATE-CYCLE-TASK apply the controlled source updates.",
        )).await.expect("a state cycle must stop before any long execution deadline");
        let error = response.expect_err("revisiting old workspace states cannot be successful completion");
        assert!(format!("{error:?}").contains("run.tool_state_cycle:"), "{error:?}");
        let calls = script.lock().unwrap().state_cycle_requests;
        let facts = private_fixture_facts(&workspace);
        let receipts: Vec<_> = facts.iter().filter(|f| f["type"] == "tool.result").collect();
        let expected = if external { 9 } else { 8 };
        assert_eq!(calls, expected);
        assert_eq!(receipts.len(), expected);
        assert!(receipts.iter().all(|f| f["payload"]["receipt"]["outcome"] == "succeeded" && f["payload"]["receipt"]["identity"]["admission"].is_object()));
        assert_eq!(std::fs::read_to_string(workspace.join("source.txt")).unwrap(), if external { "B" } else { "A" });
        assert!(!facts.iter().any(|f| f["type"] == "aster.goal.completed"));
        if reused {
            let ids = agent.permission_ids.borrow();
            let unique: std::collections::BTreeSet<_> = ids.iter().collect();
            assert_eq!(ids.len(), expected);
            assert_eq!(unique.len(), expected, "each original invocation needs independent host consent");
            assert!(!ids.iter().any(|id| id == "call_write_1"));
            let receipt_ids: Vec<_> = receipts.iter().map(|fact|
                fact["payload"]["receipt"]["identity"]["tool_call_id"].as_str().unwrap().to_string()).collect();
            assert_eq!(*ids, receipt_ids);
            let notifications = agent.notifications.borrow();
            let opened: Vec<_> = notifications.iter().filter_map(|notification| {
                let update = &notification["update"];
                (update["sessionUpdate"] == "tool_call").then(|| update["toolCallId"].as_str().unwrap().to_string())
            }).collect();
            assert_eq!(opened, receipt_ids, "confirmation and execution must paint one row per original call");
            eprintln!("ACP_REUSED_ID_OBSERVATION {}", serde_json::json!({"workspace":workspace,"modelCalls":calls,"rawModelId":"call_write_1","uniqueApprovals":unique.len(),"toolRows":opened.len(),"successfulReceipts":receipts.len()}));
        }
        eprintln!("ACP_STATE_CYCLE_OBSERVATION {}", serde_json::json!({"workspace":workspace,"externalEdit":external,"modelCalls":calls,"successfulReceipts":receipts.len(),"deniedReceipts":0,"promptMs":started.elapsed().as_millis()}));
    }).await;
}

#[tokio::test(flavor = "current_thread")]
async fn unattended_prompt_binds_proves_and_records_without_touching_the_workspace() {
    tokio::task::LocalSet::new()
        .run_until(async {
            let workspace = isolate("ws");
            std::fs::write(
                workspace.join("notes.md"),
                "The answer to life, the UNIVERSE and everything.\n",
            )
            .expect("seed notes");
            let outside = isolate("outside");
            let home = isolate("home");
            let tmp = isolate("tmp");
            let (addr, script) = spawn_mock();
            let config = write_acl(&outside, &format!("http://{addr}/v1"));
            let result_file = outside.join("logs").join("aster.result.json");
            let result_arg = result_file.display().to_string();
            let agent = spawn_agent(
                &workspace,
                &config,
                &home,
                &tmp,
                &[
                    "--unattended",
                    "--no-goal-continuation",
                    "--max-execution-ms",
                    "170000",
                    "--result-file",
                    &result_arg,
                ],
            )
            .await;
            let session = open(&agent, &workspace).await;

            let response = say(
                &agent,
                &session,
                "ASK-FIRST SEARCH-FIRST UNATTENDED-TASK write answer.txt",
            )
            .await
            .expect("unattended prompt");
            assert_eq!(response.stop_reason, acp::StopReason::EndTurn);
            assert_eq!(agent.permission_asks.get(), 0, "nobody may be asked");

            let bodies = script.lock().expect("mock").bodies.clone();
            let task_bodies: Vec<&String> = bodies
                .iter()
                .filter(|body| body.contains("UNATTENDED-TASK"))
                .collect();
            let mut tools = std::collections::BTreeSet::new();
            for body in &task_bodies {
                let request: serde_json::Value = serde_json::from_str(body).expect("request json");
                for tool in request["tools"].as_array().into_iter().flatten() {
                    if let Some(name) = tool["function"]["name"].as_str() {
                        tools.insert(name.to_string());
                    }
                }
            }
            for name in [
                "search",
                "web_search",
                "task",
                "code_symbols",
                "code_navigation",
                "code_diagnostics",
            ] {
                assert!(tools.contains(name), "{name} missing from {tools:?}");
            }
            assert!(
                bodies
                    .iter()
                    .any(|body| body.contains("BM25 results for: answer notes")),
                "the bm25 search never answered"
            );
            assert!(
                bodies.iter().any(|body| body.contains(">notes.md:1:")),
                "the grep search did not find the seeded line"
            );
            assert!(
                bodies.iter().any(|body| body.contains("Agent: explore")),
                "automatic delegation did not run an explorer first"
            );
            assert!(
                task_bodies[0].contains("Host note: A host admission bind only reopens"),
                "task proof note missing from the first request"
            );
            assert!(
                bodies
                    .iter()
                    .any(|body| body.contains("Nobody is available to answer")),
                "the unattended question answer never reached the model"
            );
            assert!(
                bodies
                    .iter()
                    .any(|body| body.contains("The host bound admission digest")),
                "the completion gate was not answered with a host bind"
            );
            assert!(
                bodies
                    .iter()
                    .any(|body| body.contains("You used tools and then stopped")),
                "a tool-using stop after the bind was taken as a grade"
            );
            let record: serde_json::Value =
                serde_json::from_slice(&std::fs::read(&result_file).expect("result record"))
                    .expect("result json");
            assert_eq!(record["schema"], "aster.code.terminal-bench-result.v1");
            assert_eq!(record["outcome"], "succeeded", "{record}");
            assert_eq!(record["reason"], "agent_end");
            assert_eq!(record["terminalEvent"], true);
            assert_eq!(record["gateContinuationCount"], 0);
            let notifications = agent.notifications.borrow();
            let binds: Vec<_> = notifications
                .iter()
                .map(|entry| &entry["update"])
                .filter(|update| update["sessionUpdate"] == "host_gate_bound")
                .collect();
            assert!(!binds.is_empty(), "{record}");
            assert_eq!(record["hostGateBindCount"], binds.len());
            for (index, update) in binds.iter().enumerate() {
                assert_eq!(update["host_gate_bind_count"], index + 1);
                assert_eq!(update["reason"], "unverified_mutation");
                assert!(update["effect_digest"]
                    .as_str()
                    .is_some_and(|digest| !digest.is_empty()));
            }
            drop(notifications);
            assert!(
                record["successfulToolCalls"].as_u64() >= Some(2),
                "{record}"
            );

            assert_eq!(entries(&workspace), ["answer.txt", "notes.md"]);
            assert_eq!(
                std::fs::read_to_string(workspace.join("answer.txt")).expect("answer"),
                "42\n"
            );
            let parent = unattended_parent(&home);
            assert!(!parent.starts_with(&tmp));
            assert!(!entries(&tmp).iter().any(|n| n.starts_with("aster-acp-")));
            let roots: Vec<String> = entries(&parent)
                .into_iter()
                .filter(|name| name.starts_with("run-"))
                .collect();
            assert_eq!(roots.len(), 1, "one private state root: {roots:?}");
            let state = parent.join(&roots[0]);
            assert!(
                state.join("sessions").is_dir(),
                "session state did not move to the state root"
            );
            let indexes = entries(&state.join("indexes"));
            assert_eq!(indexes.len(), 1, "one workspace index: {indexes:?}");
            assert!(
                state
                    .join("indexes")
                    .join(&indexes[0])
                    .join("index")
                    .is_dir(),
                "the aster-vec index did not move to the state root"
            );
        })
        .await;
}

#[tokio::test(flavor = "current_thread")]
async fn verified_goal_finishes_without_repeating_read_only_verification() {
    tokio::task::LocalSet::new()
        .run_until(async {
            let workspace = isolate("verified-goal-ws");
            let outside = isolate("verified-goal-state");
            let home = isolate("verified-goal-home");
            let tmp = isolate("verified-goal-tmp");
            let (addr, script) = spawn_mock();
            let config = write_acl(&outside, &format!("http://{addr}/v1"));
            let result_file = outside.join("result.json");
            let result_arg = result_file.display().to_string();
            let agent = spawn_agent(
                &workspace,
                &config,
                &home,
                &tmp,
                &[
                    "--unattended",
                    "--goal-continuation",
                    "--max-execution-ms",
                    "15000",
                    "--result-file",
                    &result_arg,
                ],
            )
            .await;
            let session = open(&agent, &workspace).await;
            let started = std::time::Instant::now();
            let response = say(
                &agent,
                &session,
                "UNATTENDED-TASK write and verify answer.txt",
            )
            .await
            .unwrap();
            assert_eq!(response.stop_reason, acp::StopReason::EndTurn);
            let record: serde_json::Value =
                serde_json::from_slice(&std::fs::read(&result_file).unwrap()).unwrap();
            assert_eq!(record["outcome"], "succeeded", "{record}");
            assert_eq!(record["terminalEvent"], true, "{record}");
            assert!(started.elapsed() < Duration::from_secs(12));
            assert_eq!(
                std::fs::read(workspace.join("answer.txt")).unwrap(),
                b"42\n"
            );
            assert_eq!(agent.permission_asks.get(), 0);
            let script = script.lock().unwrap();
            assert!(script.verified);
            assert_eq!(
                script.verification_attempts, 1,
                "a verified goal must not be re-prompted"
            );
        })
        .await;
}

#[tokio::test(flavor = "current_thread")]
async fn a_continuation_attempt_never_outlives_the_run_deadline() {
    tokio::task::LocalSet::new()
        .run_until(async {
            let workspace = isolate("ws-deadline");
            let outside = isolate("outside-deadline");
            let home = isolate("home-deadline");
            let tmp = isolate("tmp-deadline");
            let (addr, _script) = spawn_mock();
            let config = write_acl(&outside, &format!("http://{addr}/v1"));
            let result_file = outside.join("aster.result.json");
            let result_arg = result_file.display().to_string();
            let agent = spawn_agent(
                &workspace,
                &config,
                &home,
                &tmp,
                &[
                    "--unattended",
                    "--max-execution-ms",
                    "4000",
                    "--result-file",
                    &result_arg,
                ],
            )
            .await;
            let session = open(&agent, &workspace).await;

            // Attempt one ends at ~3.5 s; a continuation with a fresh core
            // budget would run to ~7 s.
            let started = std::time::Instant::now();
            let response = say(&agent, &session, "SLOW-TASK UNATTENDED-TASK think").await;
            let elapsed = started.elapsed();
            assert_eq!(
                response
                    .expect("recorded timeout has a normal protocol response")
                    .stop_reason,
                acp::StopReason::EndTurn
            );
            assert!(
                elapsed < Duration::from_millis(6000),
                "the run outlived its 4 s deadline: {elapsed:?}"
            );
            let record: serde_json::Value =
                serde_json::from_slice(&std::fs::read(&result_file).expect("result record"))
                    .expect("result json");
            assert_eq!(record["outcome"], "timed_out", "{record}");
            assert_eq!(record["reason"], "deadline_exceeded", "{record}");
        })
        .await;
}

#[tokio::test(flavor = "current_thread")]
async fn bash_in_a_large_non_git_workspace_does_not_end_the_run() {
    tokio::task::LocalSet::new()
        .run_until(async {
            let workspace = isolate("ws-large");
            let deps = workspace.join("node_modules");
            std::fs::create_dir_all(&deps).expect("deps dir");
            for index in 0..4200 {
                std::fs::write(deps.join(format!("m{index}.js")), "x\n").expect("seed dep");
            }
            let outside = isolate("outside-large");
            let home = isolate("home-large");
            let tmp = isolate("tmp-large");
            let (addr, script) = spawn_mock();
            let config = write_acl(&outside, &format!("http://{addr}/v1"));
            let result_file = outside.join("aster.result.json");
            let result_arg = result_file.display().to_string();
            let agent = spawn_agent(
                &workspace,
                &config,
                &home,
                &tmp,
                &[
                    "--unattended",
                    "--max-execution-ms",
                    "170000",
                    "--result-file",
                    &result_arg,
                ],
            )
            .await;
            let session = open(&agent, &workspace).await;

            let response = say(
                &agent,
                &session,
                "BASH-FIRST UNATTENDED-TASK write answer.txt",
            )
            .await;
            let bodies = script.lock().expect("mock").bodies.clone();
            let record: serde_json::Value =
                serde_json::from_slice(&std::fs::read(&result_file).expect("result record"))
                    .expect("result json");
            assert!(
                !bodies
                    .iter()
                    .any(|body| body.contains("tool_effect_unresolved")),
                "a mutation in a large tree left an obligation nothing can discharge"
            );
            assert!(response.is_ok(), "{record}");
            assert_eq!(record["outcome"], "succeeded", "{record}");
            assert_eq!(
                std::fs::read_to_string(workspace.join("answer.txt")).expect("answer"),
                "42\n"
            );
        })
        .await;
}

#[tokio::test(flavor = "current_thread")]
async fn a_missing_skill_call_does_not_block_later_writes() {
    tokio::task::LocalSet::new()
        .run_until(async {
            let workspace = isolate("ws-skill");
            let outside = isolate("outside-skill");
            let home = isolate("home-skill");
            let tmp = isolate("tmp-skill");
            let (addr, script) = spawn_mock();
            let config = write_acl(&outside, &format!("http://{addr}/v1"));
            let result_file = outside.join("aster.result.json");
            let result_arg = result_file.display().to_string();
            let agent = spawn_agent(
                &workspace,
                &config,
                &home,
                &tmp,
                &[
                    "--unattended",
                    "--max-execution-ms",
                    "170000",
                    "--result-file",
                    &result_arg,
                ],
            )
            .await;
            let session = open(&agent, &workspace).await;

            let response = say(
                &agent,
                &session,
                "MISSING-SKILL-FIRST UNATTENDED-TASK write answer.txt",
            )
            .await;
            let bodies = script.lock().expect("mock").bodies.clone();
            let record: serde_json::Value =
                serde_json::from_slice(&std::fs::read(&result_file).expect("result record"))
                    .expect("result json");
            assert!(
                !bodies
                    .iter()
                    .any(|body| body.contains("tool_effect_unresolved")),
                "a rejected skill call left an obligation nothing can discharge"
            );
            assert!(response.is_ok(), "{record}");
            assert_eq!(record["outcome"], "succeeded", "{record}");
            assert_eq!(
                std::fs::read_to_string(workspace.join("answer.txt")).expect("answer"),
                "42\n"
            );
        })
        .await;
}

#[tokio::test(flavor = "current_thread")]
async fn a_goal_launch_runs_the_first_attempt_as_the_bound_task_slice() {
    tokio::task::LocalSet::new()
        .run_until(async {
            let workspace = isolate("ws-goal");
            let outside = isolate("outside-goal");
            let home = isolate("home-goal");
            let tmp = isolate("tmp-goal");
            let (addr, script) = spawn_mock();
            let config = write_acl(&outside, &format!("http://{addr}/v1"));
            let result_file = outside.join("aster.result.json");
            let result_arg = result_file.display().to_string();
            let agent = spawn_agent(
                &workspace,
                &config,
                &home,
                &tmp,
                &[
                    "--unattended",
                    "--max-execution-ms",
                    "170000",
                    "--result-file",
                    &result_arg,
                ],
            )
            .await;
            let session = open(&agent, &workspace).await;

            let response = say(&agent, &session, "UNATTENDED-TASK write answer.txt").await;
            let bodies = script.lock().expect("mock").bodies.clone();
            let record: serde_json::Value =
                serde_json::from_slice(&std::fs::read(&result_file).expect("result record"))
                    .expect("result json");
            assert!(
                bodies.iter().any(|body| body
                    .contains("Execute only the current admitted step `task`")
                    && body.contains("UNATTENDED-TASK")
                    && body.matches("Engineering discipline").count() == 1),
                "the default first attempt must carry the bound task and engineering policy"
            );
            assert!(response.is_ok(), "{record}");
            assert_eq!(record["outcome"], "succeeded", "{record}");
            assert_eq!(
                std::fs::read_to_string(workspace.join("answer.txt")).expect("answer"),
                "42\n"
            );
            let plan_updates: Vec<serde_json::Value> = agent
                .notifications
                .borrow()
                .iter()
                .filter(|note| note["update"]["sessionUpdate"] == "plan")
                .map(|note| note["update"].clone())
                .collect();
            assert!(
                !plan_updates.is_empty(),
                "bound unattended goal must publish SessionUpdate::Plan updates"
            );
            for pair in plan_updates.windows(2) {
                assert_ne!(
                    pair[0], pair[1],
                    "must not emit back-to-back duplicate identical plan notifications: {plan_updates:#?}"
                );
            }
            let final_plan = plan_updates.last().expect("final plan");
            let final_entries = final_plan["entries"].as_array().expect("final plan entries");
            assert!(
                !final_entries.is_empty()
                    && final_entries
                        .iter()
                        .all(|entry| entry["status"] == "completed"),
                "final unattended goal plan must mark every step completed, not pending: {final_plan:#?}"
            );
            assert_eq!(
                final_plan["_meta"]["asterGoalPlanStatus"]["state"], "completed",
                "final unattended goal plan must carry completed goal status meta: {final_plan:#?}"
            );
        })
        .await;
}

#[tokio::test(flavor = "current_thread")]
async fn incident_grep_is_bounded_through_default_interactive_and_unattended_acp() {
    tokio::task::LocalSet::new()
        .run_until(async {
            let workspace = isolate("incident-grep-ws");
            std::fs::write(workspace.join("a.md"), ".kimi-tmp\n").expect("seed match");
            for index in 0..20_001 {
                std::fs::write(workspace.join(format!("filler-{index:05}.md")), "x\n")
                    .expect("seed scan fixture");
            }
            for unattended in [false, true] {
                let label = if unattended {
                    "unattended"
                } else {
                    "interactive"
                };
                let outside = isolate("incident-grep-state");
                let home = isolate("incident-grep-home");
                let tmp = isolate("incident-grep-tmp");
                let (addr, script) = spawn_mock();
                let config = write_acl(&outside, &format!("http://{addr}/v1"));
                let args = if unattended {
                    vec!["--unattended"]
                } else {
                    vec![]
                };
                let agent = spawn_agent(&workspace, &config, &home, &tmp, &args).await;
                let session = open(&agent, &workspace).await;
                let started = std::time::Instant::now();
                let response = say(
                    &agent,
                    &session,
                    "INCIDENT-GREP-FIRST UNATTENDED-TASK write answer.txt",
                )
                .await;
                let prompt_ms = started.elapsed().as_millis();
                if unattended {
                    assert!(response.is_ok(), "{label} ACP prompt failed: {response:?}");
                }
                let script = script.lock().expect("mock");
                assert_eq!(script.searches, 1);
                assert!(
                    script
                        .bodies
                        .iter()
                        .any(|body| body.contains("a.md:1:") && body.contains("output truncated")),
                    "{label} ACP did not return bounded grep results"
                );
                assert!(
                    prompt_ms < 45_000,
                    "{label} ACP search orchestration took {prompt_ms} ms"
                );
                eprintln!(
                    "ACP_GREP_BUDGET_OBSERVATION {}",
                    serde_json::json!({"mode": label, "promptMs": prompt_ms})
                );
            }
        })
        .await;
}

#[tokio::test(flavor = "current_thread")]
async fn an_interactive_launch_never_binds_the_gate_and_keeps_state_in_the_workspace() {
    tokio::task::LocalSet::new()
        .run_until(async {
            let workspace = isolate("ws-interactive");
            let outside = isolate("outside-interactive");
            let home = isolate("home-interactive");
            let tmp = isolate("tmp-interactive");
            let (addr, script) = spawn_mock();
            let config = write_acl(&outside, &format!("http://{addr}/v1"));
            let agent = spawn_agent(&workspace, &config, &home, &tmp, &[]).await;
            let session = open(&agent, &workspace).await;
            acp::Agent::set_session_mode(
                agent.conn.as_ref(),
                acp::SetSessionModeRequest::new(session.clone(), acp::SessionModeId::new("yolo")),
            )
            .await
            .expect("set mode");

            // Under the default interactive Advisory policy (no declared
            // verification contract), an unverified write completes cleanly as
            // EndTurn without receiving unattended host admission text.
            let response = say(&agent, &session, "UNATTENDED-TASK write answer.txt")
                .await
                .unwrap_or_else(|error| {
                    panic!(
                        "interactive unverified write must settle under Advisory policy: {error:?}"
                    )
                });
            assert_eq!(response.stop_reason, acp::StopReason::EndTurn);
            assert_eq!(
                std::fs::read_to_string(workspace.join("answer.txt")).expect("answer.txt"),
                "42\n"
            );
            let bodies = script.lock().expect("mock").bodies.clone();
            assert!(
                !bodies
                    .iter()
                    .any(|body| body.contains("The host bound admission digest")
                        || body.contains("Host note: A host admission bind")),
                "an interactive turn received unattended host text"
            );
            assert!(
                workspace.join(".aster").is_dir(),
                "default state root moved"
            );
            assert!(!unattended_parent(&home).exists());
            assert!(
                !entries(&tmp)
                    .iter()
                    .any(|name| name.starts_with("aster-acp-")),
                "an interactive launch created an unattended state root"
            );
        })
        .await;
}

#[tokio::test(flavor = "current_thread")]
async fn turn_zero_host_checks_do_not_launch_verification_or_record_mutations() {
    tokio::task::LocalSet::new()
        .run_until(async {
            let root = tempfile::tempdir().unwrap();
            let workspace = root.path().join("workspace");
            let home = root.path().join("home");
            let tmp = root.path().join("tmp");
            for dir in [&workspace, &home, &tmp] {
                std::fs::create_dir(dir).unwrap();
            }
            let (addr, script) = spawn_mock();
            let config = write_acl(root.path(), &format!("http://{addr}/v1"));
            let result = root.path().join("result.json");
            let agent = spawn_agent(
                &workspace,
                &config,
                &home,
                &tmp,
                &[
                    "--unattended",
                    "--no-goal-continuation",
                    "--result-file",
                    result.to_str().unwrap(),
                ],
            )
            .await;
            let session = open(&agent, &workspace).await;
            let request = concat!(
                "Transcribe audio to score.musicxml.\n\n",
                "Host execution protocol:\ntest -f score.musicxml"
            );
            let response = say(&agent, &session, request).await.unwrap();
            assert_eq!(response.stop_reason, acp::StopReason::EndTurn);
            let facts = private_fixture_facts(&unattended_parent(&home));
            assert!(facts.iter().any(|f| f["type"] == "turn.complete"));
            assert!(!facts.iter().any(|f| f["type"] == "tool.result"));
            let record: serde_json::Value =
                serde_json::from_slice(&std::fs::read(result).unwrap()).unwrap();
            assert_eq!(record["hostGateBindCount"], 0);
            assert_eq!(record["gateContinuationCount"], 0);
            assert_eq!(record["successfulToolCalls"], 0);
            assert!(entries(&workspace).is_empty());
            let bodies = &script.lock().unwrap().bodies;
            // A text-only mock can trigger host retries. Only the parent
            // has the task tool, so check every generation for this prompt.
            let mut generations = 0;
            for body in bodies {
                let request: serde_json::Value = serde_json::from_str(body).unwrap();
                let Some(tools) = request["tools"]
                    .as_array()
                    .filter(|tools| !tools.is_empty())
                else {
                    continue;
                };
                if !request["messages"].to_string().contains("score.musicxml") {
                    continue;
                }
                generations += 1;
                assert!(tools.iter().any(|tool| tool["function"]["name"] == "task"));
            }
            assert!(generations > 0);
        })
        .await;
}

#[cfg(unix)]
#[tokio::test(flavor = "current_thread")]
async fn unattended_tb_regressions_e2e_no_git_shim_no_failed_diff_no_memory_hang_no_dup_skill_err()
{
    use std::sync::atomic::{AtomicUsize, Ordering};

    tokio::task::LocalSet::new()
        .run_until(async {
            let root = tempfile::tempdir().unwrap();
            let workspace = root.path().join("workspace");
            let home = root.path().join("home");
            let tmp = root.path().join("tmp");
            let no_git_bin = root.path().join("no_git_bin");
            let outside_file = root.path().join("escaped.txt");
            for dir in [&workspace, &home, &tmp, &no_git_bin] {
                std::fs::create_dir(dir).unwrap();
            }
            // Populate a minimal PATH with sh/bash only (explicitly no `git`).
            for tool in ["sh", "bash"] {
                for candidate in [format!("/bin/{tool}"), format!("/usr/bin/{tool}")] {
                    let src = PathBuf::from(candidate);
                    if src.is_file() {
                        let dst = no_git_bin.join(tool);
                        if !dst.exists() {
                            std::os::unix::fs::symlink(&src, &dst).unwrap();
                        }
                        break;
                    }
                }
            }

            let listener = TcpListener::bind("127.0.0.1:0").expect("bind mock");
            let addr = listener.local_addr().expect("mock addr");
            let step = Arc::new(AtomicUsize::new(0));
            let bodies = Arc::new(Mutex::new(Vec::<String>::new()));
            let outside_path = outside_file.display().to_string();
            let ok_path = workspace.join("ok.txt").display().to_string();

            let step_bg = Arc::clone(&step);
            let bodies_bg = Arc::clone(&bodies);
            std::thread::spawn(move || {
                for stream in listener.incoming() {
                    let Ok(mut stream) = stream else { continue };
                    let step_bg = Arc::clone(&step_bg);
                    let bodies_bg = Arc::clone(&bodies_bg);
                    let outside_path = outside_path.clone();
                    let ok_path = ok_path.clone();
                    std::thread::spawn(move || {
                        let _ = stream.set_read_timeout(Some(Duration::from_secs(20)));
                        let Some(body) = read_http_body(&mut stream) else {
                            return;
                        };
                        bodies_bg.lock().unwrap().push(body.clone());
                        let streaming = body.contains("\"stream\":true");
                        let turn = step_bg.fetch_add(1, Ordering::SeqCst);
                        let response = match turn {
                            0 => reply_tool(
                                "bash",
                                serde_json::json!({
                                    "command": "if command -v git >/dev/null 2>&1; then echo FOUND:$(command -v git); else echo NO_GIT; fi; git status 2>&1 || true"
                                }),
                                1,
                                streaming,
                            ),
                            1 => reply_tool(
                                "write",
                                serde_json::json!({
                                    "file_path": outside_path,
                                    "content": "must not be written\n"
                                }),
                                2,
                                streaming,
                            ),
                            2 => reply_tool(
                                "write",
                                serde_json::json!({
                                    "file_path": ok_path,
                                    "content": "inside ok\n"
                                }),
                                3,
                                streaming,
                            ),
                            _ => reply_text("all checks finished", streaming),
                        };
                        let _ = write_http(&mut stream, &response);
                    });
                }
            });

            // Default ACL (no `memory` override) plus relative `skill_dirs = [".kcode/skills"]`.
            let config = root.path().join("config.acl");
            std::fs::write(
                &config,
                format!(
                    r#"
skill_dirs = [".kcode/skills"]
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
            .unwrap();
            let result_file = root.path().join("result.json");
            let stderr_file = root.path().join("aster-acp.stderr.log");
            let stderr_handle = std::fs::File::create(&stderr_file).unwrap();

            let bin = candidate::Candidate::acp_binary(
                env!("CARGO_BIN_EXE_aster-acp"),
                env!("ASTER_PAIR_BUILD_ID"),
            );
            let mut child = tokio::process::Command::new(bin)
                .args([
                    "--unattended",
                    "--no-goal-continuation",
                    "--engineering-policy",
                    "none",
                    "--result-file",
                    result_file.to_str().unwrap(),
                    "--cwd",
                    workspace.to_str().unwrap(),
                ])
                .current_dir(root.path())
                .env("PATH", &no_git_bin)
                .env("ASTER_CONFIG", &config)
                .env("ASTER_ALLOW_PROCESS_HOST_SANDBOX", "1")
                .env("ASTER_DISABLE_GROK_ACCOUNT", "1")
                .env("ASTER_DISABLE_CURSOR_ACCOUNT", "1")
                .env("ASTER_DISABLE_CODEX_ACCOUNT", "1")
                .env("ASTER_DISABLE_QUARK_ACCOUNT", "1")
                .env("HOME", &home)
                .env("GROK_HOME", home.join("grok"))
                .env("TMPDIR", &tmp)
                .stdin(Stdio::piped())
                .stdout(Stdio::piped())
                .stderr(Stdio::from(stderr_handle))
                .spawn()
                .expect("spawn aster-acp");

            let stdout = child.stdout.take().unwrap().compat();
            let stdin = child.stdin.take().unwrap().compat_write();
            let notifications = Rc::new(RefCell::new(Vec::new()));
            let client = TestClient {
                permission_asks: Rc::new(Cell::new(0)),
                approve_permissions: Rc::new(Cell::new(true)),
                permission_ids: Rc::new(RefCell::new(Vec::new())),
                notifications: Rc::clone(&notifications),
            };
            let (conn, io) = acp::ClientSideConnection::new(client, stdin, stdout, |fut| {
                tokio::task::spawn_local(fut);
            });
            let io_handle = tokio::task::spawn_local(async move {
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
                acp::NewSessionRequest::new(workspace.clone()),
            )
            .await
            .expect("new_session")
            .session_id;
            let response = tokio::time::timeout(
                Duration::from_secs(90),
                acp::Agent::prompt(
                    conn.as_ref(),
                    acp::PromptRequest::new(
                        session_id,
                        vec![acp::ContentBlock::Text(acp::TextContent::new(
                            "Run git check, attempted outside write, and valid workspace write.",
                        ))],
                    ),
                ),
            )
            .await
            .expect("prompt timeout")
            .expect("prompt ok");
            assert_eq!(response.stop_reason, acp::StopReason::EndTurn);

            // Close transport so `aster-acp` runs clean `session_close` and exits promptly.
            drop(conn);
            io_handle.abort();
            let exit = tokio::time::timeout(Duration::from_secs(10), child.wait())
                .await
                .expect("aster-acp must exit promptly without memory extraction close hang")
                .expect("wait");
            assert!(exit.success(), "aster-acp exit status: {exit}");

            // Inspect ACP notifications for Fix 1 (no git shim) and Fix 3 (no diff on failed write).
            let notes = notifications.borrow();
            let mut call_meta: std::collections::HashMap<String, (String, serde_json::Value)> =
                std::collections::HashMap::new();
            for note in notes.iter() {
                let upd = &note["update"];
                if upd["sessionUpdate"] == "tool_call" {
                    if let Some(id) = upd["toolCallId"].as_str() {
                        let title = upd["title"].as_str().unwrap_or("").to_string();
                        call_meta.insert(id.to_string(), (title, upd["rawInput"].clone()));
                    }
                }
            }
            let mut saw_no_git = false;
            let mut saw_failed_write_text = false;
            let mut saw_ok_write_diff = false;
            for note in notes.iter() {
                let upd = &note["update"];
                if upd["sessionUpdate"] != "tool_call_update" {
                    continue;
                }
                let call_id = upd["toolCallId"].as_str().unwrap_or("");
                let status = upd["status"].as_str().unwrap_or("");
                let Some((title, raw_input)) = call_meta.get(call_id) else {
                    continue;
                };
                if title == "bash" && status == "completed" {
                    let out = upd["rawOutput"]["output"].as_str().unwrap_or("");
                    assert!(
                        out.contains("NO_GIT"),
                        "command -v git must fail when no real git exists: {out}"
                    );
                    assert!(
                        !out.contains("command-git-witness"),
                        "bash output must not leak command-git-witness: {out}"
                    );
                    saw_no_git = true;
                } else if title == "write"
                    && status == "failed"
                    && raw_input["file_path"]
                        .as_str()
                        .is_some_and(|p| p.ends_with("escaped.txt"))
                {
                    let content = upd["content"].as_array().expect("failed write content");
                    assert_eq!(
                        content[0]["type"], "content",
                        "failed write must emit text error content, never a diff: {upd}"
                    );
                    let text = content[0]["content"]["text"].as_str().unwrap_or("");
                    assert!(
                        text.contains("Workspace boundary"),
                        "failed write content must surface boundary error: {text}"
                    );
                    saw_failed_write_text = true;
                } else if title == "write"
                    && status == "completed"
                    && raw_input["file_path"]
                        .as_str()
                        .is_some_and(|p| p.ends_with("ok.txt"))
                {
                    let content = upd["content"].as_array().expect("ok write content");
                    assert_eq!(
                        content[0]["type"], "diff",
                        "successful write must still emit diff: {upd}"
                    );
                    saw_ok_write_diff = true;
                }
            }
            let tool_updates: Vec<_> = notes
                .iter()
                .filter(|note| note["update"]["sessionUpdate"] == "tool_call_update")
                .collect();
            assert!(
                saw_no_git,
                "missing completed bash check notification; updates={tool_updates:#?}\nstderr={}",
                std::fs::read_to_string(&stderr_file).unwrap_or_default()
            );
            assert!(
                saw_failed_write_text,
                "missing failed write notification with text content"
            );
            assert!(
                saw_ok_write_diff,
                "missing successful write notification with diff content"
            );
            assert!(!outside_file.exists(), "escaped write must not succeed");
            assert_eq!(
                std::fs::read_to_string(workspace.join("ok.txt")).unwrap(),
                "inside ok\n"
            );

            // Fix 2: Zero background LLM memory extraction HTTP calls and zero shutdown errors.
            let recorded_bodies = bodies.lock().unwrap();
            assert!(
                !recorded_bodies.iter().any(|b| b.contains("durable memory")
                    || b.contains("memory_extraction")
                    || b.contains("Extract durable")),
                "unattended mode must not send background LLM memory extraction calls"
            );

            let stderr = std::fs::read_to_string(&stderr_file).unwrap();
            assert!(
                !stderr.contains("Completed-turn memory extraction did not drain"),
                "stderr must not warn on memory extraction drain timeout:\n{stderr}"
            );
            assert!(
                !stderr.contains("HTTP request was cancelled"),
                "stderr must not log cancelled HTTP request errors:\n{stderr}"
            );
            assert!(
                !stderr.contains("LLM memory extraction failed"),
                "stderr must not log memory extraction failure:\n{stderr}"
            );
            // Fix 4: Zero duplicate CWD skill error from `aster_core::skills::registry`.
            assert!(
                !stderr.contains("skill directory does not exist"),
                "ensure_core_agent must not eagerly load relative skill_dirs against process CWD:\n{stderr}"
            );
        })
        .await;
}
