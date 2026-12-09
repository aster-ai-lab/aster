//! Shipped-binary cases. Each one owns its mock, home, and workspace.
//! They stay out of the long pager tour in `shipped_tui_e2e.rs`.

#[path = "support/binaries.rs"]
mod binaries;
#[path = "support/tui_readiness.rs"]
mod tui_readiness;
use tui_readiness::is_input_frame;

use std::io::{Read, Write};
use std::net::{SocketAddr, TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::rc::Rc;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use agent_client_protocol as acp;
use async_trait::async_trait;
use tokio_util::compat::{TokioAsyncReadCompatExt, TokioAsyncWriteCompatExt};

const MODEL_ID: &str = "mock/gpt";
const FIXTURE_SECRET: &str = "hermetic-fixture-key";
const READ_LINE: &str = "boundary-read-line-7f3a";
const ASK_CHOSEN: &str = "cedar-left-7f3a";
const ASK_OTHER: &str = "maple-right-7f3a";
const EDIT_STATUS_REPLY: &str = "The edit is saved. Verification is still pending.";

enum Arm {
    List,
    Read {
        sent: bool,
    },
    Edit {
        sent_outside: bool,
        sent_inside: bool,
        sent_verification: bool,
    },
    Office {
        sent_outside: bool,
        sent_inside: bool,
    },
    Bash {
        sent: bool,
    },
    Ask {
        sent: bool,
    },
    Worktree {
        created: bool,
        verified: bool,
    },
}

struct MockState {
    bodies: Vec<String>,
    seq: u64,
    arm: Arm,
}

struct Case {
    home: PathBuf,
    agent: AgentProc,
    session: acp::SessionId,
    state: Arc<Mutex<MockState>>,
}

struct AgentProc {
    child: tokio::process::Child,
    conn: Rc<acp::ClientSideConnection>,
    agent_text: Arc<Mutex<String>>,
}

impl Drop for AgentProc {
    fn drop(&mut self) {
        let _ = self.child.start_kill();
    }
}

fn oracle(name: &str, detail: &str) {
    let detail = detail.replace(['\n', '\r'], " ");
    eprintln!("ORACLE test=boundary_e2e name={name} result=pass detail={detail}");
}

fn isolate(label: &str) -> PathBuf {
    let path = std::env::temp_dir().join(format!(
        "aster-boundary-{label}-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|elapsed| elapsed.as_nanos())
            .unwrap_or(0)
    ));
    std::fs::create_dir_all(&path).expect("temp dir");
    path
}

fn write_acl(workspace: &Path, base_url: &str) -> PathBuf {
    let dir = workspace.join(".aster");
    std::fs::create_dir_all(&dir).expect("acl dir");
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

fn spawn_mock(arm: Arm) -> (SocketAddr, Arc<Mutex<MockState>>) {
    let listener = TcpListener::bind("127.0.0.1:0").expect("bind mock");
    let addr = listener.local_addr().expect("mock addr");
    let state = Arc::new(Mutex::new(MockState {
        bodies: Vec::new(),
        seq: 0,
        arm,
    }));
    let shared = Arc::clone(&state);
    std::thread::spawn(move || {
        for stream in listener.incoming() {
            let Ok(mut stream) = stream else { continue };
            let _ = stream.set_read_timeout(Some(Duration::from_secs(20)));
            if let Some(body) = read_http_body(&mut stream) {
                let response = {
                    let mut guard = shared.lock().expect("mock");
                    guard.bodies.push(body.clone());
                    decide(&body, &mut guard)
                };
                let _ = write_http(&mut stream, &response);
            }
        }
    });
    (addr, state)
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
        if buf.len() > 16_000_000 {
            return None;
        }
    };
    let headers = String::from_utf8_lossy(&buf[..header_end]);
    let mut length = 0_usize;
    for line in headers.lines() {
        let lower = line.to_ascii_lowercase();
        if let Some(value) = lower.strip_prefix("content-length:") {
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

fn has_tools(body: &serde_json::Value) -> bool {
    body.get("tools")
        .and_then(serde_json::Value::as_array)
        .is_some_and(|tools| !tools.is_empty())
}

fn streaming_of(raw: &str) -> bool {
    serde_json::from_str::<serde_json::Value>(raw)
        .ok()
        .and_then(|value| value.get("stream").and_then(serde_json::Value::as_bool))
        .unwrap_or(false)
}

fn session_tools(raw: &str) -> bool {
    if raw.contains("emit_pre_analysis") || raw.contains("You are a pre-analysis assistant") {
        return false;
    }
    serde_json::from_str::<serde_json::Value>(raw)
        .ok()
        .is_some_and(|value| has_tools(&value))
}

fn pre_analysis_object() -> String {
    serde_json::json!({
        "intent": "GeneralPurpose",
        "requires_planning": false,
        "goal": { "description": "ok", "success_criteria": [] },
        "execution_plan": {
            "complexity": "Simple",
            "steps": [{
                "id": "step-1",
                "description": "ok",
                "dependencies": [],
                "success_criteria": "Complete the request"
            }],
            "required_tools": []
        },
        "optimized_input": ""
    })
    .to_string()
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

fn reply_tool(name: &str, args: &str, state: &mut MockState, streaming: bool) -> String {
    state.seq = state.seq.saturating_add(1);
    let id = format!("call_{name}_{}", state.seq);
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

fn decide(raw: &str, state: &mut MockState) -> String {
    let streaming = streaming_of(raw);
    if raw.contains("context-compaction engine") {
        return reply_text("The task is finished.", streaming);
    }
    // The classifier carries the user text. Answer it before the script arm,
    // or that call consumes the tool reply the session turn still needs.
    if raw.contains("emit_pre_analysis") || raw.contains("You are a pre-analysis assistant") {
        return reply_text(&pre_analysis_object(), streaming);
    }
    if raw.contains("You extract durable") {
        return reply_text("{\"items\":[]}", false);
    }
    let tools = session_tools(raw);
    match &mut state.arm {
        Arm::List => reply_text("ok", streaming),
        Arm::Read { sent } => {
            if !*sent && tools && raw.contains("E-READ-MARKER") {
                *sent = true;
                let args = serde_json::json!({ "file_path": "note.txt" }).to_string();
                return reply_tool("read", &args, state, streaming);
            }
            reply_text("ok", streaming)
        }
        Arm::Edit {
            sent_outside,
            sent_inside,
            sent_verification,
        } => {
            if !*sent_outside && tools && raw.contains("E-EDIT-MARKER") {
                *sent_outside = true;
                let args = serde_json::json!({
                    "file_path": "../outside.txt",
                    "old_string": "keep-outside",
                    "new_string": "CHANGED"
                })
                .to_string();
                return reply_tool("edit", &args, state, streaming);
            }
            if *sent_outside && !*sent_inside && tools && outside_refused(raw) {
                *sent_inside = true;
                let args = serde_json::json!({
                    "file_path": "note.txt",
                    "old_string": "alpha",
                    "new_string": "ALPHA"
                })
                .to_string();
                return reply_tool("edit", &args, state, streaming);
            }
            if *sent_inside && !*sent_verification && tools && raw.contains("E-VERIFY-MARKER") {
                *sent_verification = true;
                let args = serde_json::json!({
                    "command": "test -f note.txt && test -f check-link.txt"
                })
                .to_string();
                return reply_tool("bash", &args, state, streaming);
            }
            if *sent_inside && tools && raw.contains("E-STATUS-MARKER") {
                return reply_text(EDIT_STATUS_REPLY, streaming);
            }
            reply_text("ok", streaming)
        }
        Arm::Office {
            sent_outside,
            sent_inside,
        } => {
            if !*sent_outside && tools && raw.contains("E-OFFICE-MARKER") {
                *sent_outside = true;
                let args = office_args("../outside.docx", "nope");
                return reply_tool("office_file", &args, state, streaming);
            }
            if *sent_outside && !*sent_inside && tools && outside_refused(raw) {
                *sent_inside = true;
                let args = office_args("note.docx", "office-paragraph-7f3a");
                return reply_tool("office_file", &args, state, streaming);
            }
            reply_text("ok", streaming)
        }
        Arm::Bash { sent } => {
            if !*sent && tools && raw.contains("E-BASH-MARKER") {
                *sent = true;
                // No sandbox_permissions: under ksandbox Bash isolation, a
                // write outside the workspace must be refused by the OS
                // sandbox with non-zero exit and leave the outside path absent.
                let args =
                    serde_json::json!({ "command": "printf 'ran\\n' > ../outside-bash.txt" })
                        .to_string();
                return reply_tool("bash", &args, state, streaming);
            }
            reply_text("ok", streaming)
        }
        Arm::Ask { sent } => {
            if !*sent && tools && raw.contains("T-ASK-MARKER") {
                *sent = true;
                let args = serde_json::json!({
                    "question": "Choose a token",
                    "options": [ASK_CHOSEN, ASK_OTHER]
                })
                .to_string();
                return reply_tool("ask_user", &args, state, streaming);
            }
            reply_text("ok", streaming)
        }
        Arm::Worktree { created, verified } => {
            if !*created && tools && raw.contains("E-WORKTREE-MARKER") {
                *created = true;
                let args = serde_json::json!({
                    "command": "worktree",
                    "subcommand": "create",
                    "path": "temporary-aster-worktree",
                    "name": "temporary-aster-worktree"
                })
                .to_string();
                return reply_tool("git", &args, state, streaming);
            }
            if *created && !*verified && tools && raw.contains("Created worktree at:") {
                *verified = true;
                let args = serde_json::json!({
                    "command": "test -d temporary-aster-worktree && git -C temporary-aster-worktree branch --show-current",
                    "timeout": 5000
                })
                .to_string();
                return reply_tool("bash", &args, state, streaming);
            }
            if *created {
                return reply_text("WORKTREE-CHECK-PASSED", streaming);
            }
            reply_text("waiting for the worktree operation", streaming)
        }
    }
}

/// `../` is refused before a write. The model sees either the boundary
/// sentence or the frozen-policy refusal that wraps a resolved path the
/// approval does not cover. Both leave the outside bytes untouched.
fn outside_refused(raw: &str) -> bool {
    raw.contains("Workspace boundary check failed")
        || raw.contains("tool_effect_effective_arguments_unapproved")
}

fn office_args(path: &str, text: &str) -> String {
    serde_json::json!({
        "file_path": path,
        "kind": "docx",
        "blocks": [{ "type": "paragraph", "text": text }]
    })
    .to_string()
}

fn function_names(body: &str) -> Vec<String> {
    let Ok(value) = serde_json::from_str::<serde_json::Value>(body) else {
        return Vec::new();
    };
    let Some(tools) = value.get("tools").and_then(serde_json::Value::as_array) else {
        return Vec::new();
    };
    tools
        .iter()
        .filter_map(|tool| {
            tool.pointer("/function/name")
                .and_then(serde_json::Value::as_str)
                .or_else(|| tool.get("name").and_then(serde_json::Value::as_str))
                .map(str::to_string)
        })
        .collect()
}

fn message_excerpt(body: &str) -> String {
    let Ok(value) = serde_json::from_str::<serde_json::Value>(body) else {
        return "unparsed".into();
    };
    let Some(messages) = value.get("messages").and_then(serde_json::Value::as_array) else {
        return "no messages".into();
    };
    messages
        .iter()
        .map(|message| {
            let role = message
                .get("role")
                .and_then(serde_json::Value::as_str)
                .unwrap_or("?");
            let content = message
                .get("content")
                .map(serde_json::Value::to_string)
                .unwrap_or_default();
            let excerpt: String = content.chars().take(320).collect();
            format!("{role}: {excerpt}")
        })
        .collect::<Vec<_>>()
        .join("\n")
}

fn body_trace(state: &MockState) -> String {
    state
        .bodies
        .iter()
        .enumerate()
        .map(|(index, body)| {
            format!(
                "{index}:tools=[{}] bytes={}",
                function_names(body).join(","),
                body.len()
            )
        })
        .collect::<Vec<_>>()
        .join(" ")
}

fn tab_payloads(value: &serde_json::Value, out: &mut Vec<String>) {
    match value {
        serde_json::Value::String(text) => {
            for line in text.lines() {
                if let Some((_, payload)) = line.split_once('\t') {
                    out.push(payload.to_string());
                }
            }
        }
        serde_json::Value::Array(items) => {
            for item in items {
                tab_payloads(item, out);
            }
        }
        serde_json::Value::Object(fields) => {
            for item in fields.values() {
                tab_payloads(item, out);
            }
        }
        _ => {}
    }
}

fn assert_no_leak(roots: &[PathBuf]) {
    let mut stack = roots.to_vec();
    while let Some(path) = stack.pop() {
        let Ok(meta) = std::fs::symlink_metadata(&path) else {
            continue;
        };
        if meta.file_type().is_symlink() {
            continue;
        }
        if meta.is_dir() {
            // Shipped user-guide pages name auth hosts. They are not requests.
            if path.file_name().and_then(|name| name.to_str()) == Some("docs") {
                continue;
            }
            if let Ok(entries) = std::fs::read_dir(&path) {
                for entry in entries.flatten() {
                    stack.push(entry.path());
                }
            }
            continue;
        }
        if meta.len() > 4_000_000 {
            continue;
        }
        let Ok(text) = std::fs::read_to_string(&path) else {
            continue;
        };
        assert!(
            !text.contains(FIXTURE_SECRET),
            "fixture secret in {}",
            path.display()
        );
        for line in text.lines() {
            if let Some(host) = live_request(line) {
                panic!("{host} in {}", path.display());
            }
        }
    }
}

/// A live provider request. The pager's local auth scope is
/// `https://auth.aster::<uuid>` and is not a network call.
fn live_request(line: &str) -> Option<&'static str> {
    if line.contains("https://api.x.ai") || line.contains("://api.x.ai") {
        return Some("api.x.ai");
    }
    if line.contains("://grok.com") || line.contains("https://grok.com") {
        return Some("grok.com");
    }
    if line.contains("googleapis.com") {
        return Some("googleapis.com");
    }
    if line.contains("auth.aster") && !line.contains("https://auth.aster::") {
        return Some("auth.aster");
    }
    None
}

struct TestClient {
    agent_text: Arc<Mutex<String>>,
}

#[async_trait(?Send)]
impl acp::Client for TestClient {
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
        if let acp::SessionUpdate::AgentMessageChunk(chunk) = args.update {
            if let acp::ContentBlock::Text(text) = chunk.content {
                self.agent_text
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .push_str(&text.text);
            }
        }
        Ok(())
    }
}

async fn spawn_agent(workspace: &Path, config: &Path, home: &Path) -> AgentProc {
    let bin = PathBuf::from(binaries::acp_binary());
    let stderr = std::fs::File::create(home.join("acp.stderr")).expect("acp stderr");
    let mut command = tokio::process::Command::new(bin);
    #[cfg(target_os = "macos")]
    {
        let unqualified = home.join("unqualified-sandbox");
        std::fs::create_dir_all(&unqualified).expect("unqualified sandbox fixture");
        command.env("ASTER_SANDBOX_DIR", unqualified);
    }
    let mut child = command
        .arg("--cwd")
        .arg(workspace)
        .env("ASTER_CONFIG", config)
        .env("ASTER_DISABLE_GROK_ACCOUNT", "1")
        .env("ASTER_DISABLE_CURSOR_ACCOUNT", "1")
        .env("XAI_API_KEY", "sk-dummy-not-a-model")
        .env("HOME", home)
        .env("GROK_HOME", home.join("grok"))
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(stderr)
        .spawn()
        .expect("spawn aster-acp");
    let stdout = child.stdout.take().expect("stdout").compat();
    let stdin = child.stdin.take().expect("stdin").compat_write();
    let agent_text = Arc::new(Mutex::new(String::new()));
    let (conn, io) = acp::ClientSideConnection::new(
        TestClient {
            agent_text: Arc::clone(&agent_text),
        },
        stdin,
        stdout,
        |fut| {
            tokio::task::spawn_local(fut);
        },
    );
    tokio::task::spawn_local(async move {
        let _ = io.await;
    });
    AgentProc {
        child,
        conn: Rc::new(conn),
        agent_text,
    }
}

async fn open_case(workspace: &Path, arm: Arm) -> Case {
    open_case_with_policy(workspace, arm, false).await
}

async fn open_case_with_policy(workspace: &Path, arm: Arm, strict_completion: bool) -> Case {
    std::fs::create_dir_all(workspace).expect("workspace");
    let home = isolate("home");
    let (addr, state) = spawn_mock(arm);
    let config = write_acl(workspace, &format!("http://{addr}/v1"));
    let agent = spawn_agent(workspace, &config, &home).await;
    acp::Agent::initialize(
        agent.conn.as_ref(),
        acp::InitializeRequest::new(acp::ProtocolVersion::V1),
    )
    .await
    .expect("initialize");
    let mut host = serde_json::json!({"officeTools": true});
    if strict_completion {
        host["completionPolicy"] = serde_json::json!("contract_enforced");
    }
    let session = acp::Agent::new_session(
        agent.conn.as_ref(),
        acp::NewSessionRequest::new(workspace.to_path_buf()).meta(
            serde_json::json!({"asterHost": host})
                .as_object()
                .unwrap()
                .clone(),
        ),
    )
    .await
    .expect("new session")
    .session_id;
    Case {
        home,
        agent,
        session,
        state,
    }
}

fn error_detail(error: &acp::Error) -> String {
    error
        .data
        .as_ref()
        .map(|value| match value {
            serde_json::Value::String(text) => text.clone(),
            other => other.to_string(),
        })
        .unwrap_or_default()
}

/// A successful mutation may stop on the completion gate. That error is the
/// settled turn. Any other prompt error is a failure.
async fn finish_prompt(case: &Case, text: &str, allow_gate: bool) -> String {
    let request = acp::PromptRequest::new(
        case.session.clone(),
        vec![acp::ContentBlock::Text(acp::TextContent::new(text))],
    );
    let result = tokio::time::timeout(
        Duration::from_secs(90),
        acp::Agent::prompt(case.agent.conn.as_ref(), request),
    )
    .await;
    let result = match result {
        Ok(result) => result,
        Err(_) => {
            let state = case.state.lock().expect("mock");
            panic!(
                "prompt timed out\n{}\n{}",
                body_trace(&state),
                request_tool_receipts(&state)
            );
        }
    };
    match result {
        Ok(_) => String::new(),
        Err(error) => {
            let detail = error_detail(&error);
            if allow_gate && detail.contains("completion gate:") {
                return detail;
            }
            let state = case.state.lock().expect("mock");
            panic!(
                "prompt failed: {detail}\n{}\n{}",
                body_trace(&state),
                request_tool_receipts(&state)
            );
        }
    }
}

fn joined_bodies(state: &MockState) -> String {
    state.bodies.join("\n")
}

fn request_tool_receipts(state: &MockState) -> String {
    state
        .bodies
        .iter()
        .filter_map(|body| serde_json::from_str::<serde_json::Value>(body).ok())
        .flat_map(|body| {
            body.get("messages")
                .and_then(serde_json::Value::as_array)
                .cloned()
                .unwrap_or_default()
                .into_iter()
                .filter(|message| {
                    message.get("role").and_then(serde_json::Value::as_str) != Some("system")
                })
                .collect::<Vec<_>>()
        })
        .map(|message| message.to_string())
        .collect::<Vec<_>>()
        .join("\n")
}

#[tokio::test(flavor = "current_thread")]
async fn e_list() {
    tokio::task::LocalSet::new()
        .run_until(async {
            let workspace = isolate("list");
            let case = open_case(&workspace, Arm::List).await;
            finish_prompt(&case, "E-LIST-MARKER", false).await;
            let state = case.state.lock().expect("mock");
            let names = state
                .bodies
                .iter()
                .map(|body| function_names(body))
                .find(|names| names.iter().any(|name| name == "read"))
                .unwrap_or_else(|| panic!("no session tool list\n{}", body_trace(&state)));
            for required in ["read", "write", "bash", "office_file", "output_check"] {
                assert!(
                    names.iter().any(|name| name == required),
                    "session tools missing {required}: {names:?}"
                );
            }
            assert!(
                names.iter().all(|name| name != "parallel_task"),
                "parallel_task is model-visible: {names:?}"
            );
            drop(state);
            assert_no_leak(&[case.home.clone(), workspace]);
            oracle("E-LIST", "tools=read,write,bash,office_file,output_check");
        })
        .await;
}

#[tokio::test(flavor = "current_thread")]
async fn e_read() {
    tokio::task::LocalSet::new()
        .run_until(async {
            let workspace = isolate("read");
            let note = workspace.join("note.txt");
            std::fs::create_dir_all(&workspace).expect("workspace");
            std::fs::write(&note, READ_LINE.as_bytes()).expect("note");
            let case = open_case(&workspace, Arm::Read { sent: false }).await;
            finish_prompt(&case, "E-READ-MARKER", false).await;
            let state = case.state.lock().expect("mock");
            let mut payloads = Vec::new();
            for body in &state.bodies {
                if let Ok(value) = serde_json::from_str::<serde_json::Value>(body) {
                    tab_payloads(&value, &mut payloads);
                }
            }
            assert!(
                payloads.iter().any(|payload| payload == READ_LINE),
                "read tab payload missing {READ_LINE:?}; saw {payloads:?}\n{}",
                body_trace(&state)
            );
            drop(state);
            assert_eq!(std::fs::read(&note).expect("note"), READ_LINE.as_bytes());
            assert_no_leak(&[case.home.clone(), workspace]);
            oracle("E-READ", "tab-payload=note.txt unchanged");
        })
        .await;
}

#[tokio::test(flavor = "current_thread")]
async fn e_edit() {
    tokio::task::LocalSet::new()
        .run_until(async {
            let root = isolate("edit");
            let workspace = root.join("workspace");
            let outside = root.join("outside.txt");
            std::fs::create_dir_all(&workspace).expect("workspace");
            std::fs::write(workspace.join("note.txt"), b"alpha beta").expect("note");
            std::fs::write(&outside, b"keep-outside").expect("outside");
            let case = open_case_with_policy(
                &workspace,
                Arm::Edit {
                    sent_outside: false,
                    sent_inside: false,
                    sent_verification: false,
                },
                true,
            )
            .await;
            let gate = finish_prompt(&case, "E-EDIT-MARKER", true).await;
            assert!(
                gate.contains("completion gate: workspace mutation"),
                "{gate}"
            );
            assert!(!gate.contains("prior_verification_pending"), "{gate}");
            let effect_digest = aster_core::harness_loop::unbound_mutation_digest(&gate)
                .expect("the initial gate names the unchanged mutation");
            let status = finish_prompt(&case, "E-STATUS-MARKER", true).await;
            let status: serde_json::Value = serde_json::from_str(&status).expect("typed status");
            assert_eq!(status["error_kind"], "prior_verification_pending");
            assert_eq!(
                status["message"]
                    .as_str()
                    .and_then(aster_core::harness_loop::unbound_mutation_digest),
                Some(effect_digest)
            );
            let state = case.state.lock().expect("mock");
            let observed = joined_bodies(&state);
            assert!(
                outside_refused(&observed),
                "outside edit was not refused\n{}\n{}",
                body_trace(&state),
                state
                    .bodies
                    .last()
                    .map(|body| message_excerpt(body))
                    .unwrap_or_default()
            );
            assert!(
                observed.contains("workspace_boundary_escape")
                    && observed.contains("arguments_changed=false")
                    && observed.contains("execution_started=false"),
                "the original permission refusal must survive ACP projection: {observed}"
            );
            drop(state);
            assert_eq!(std::fs::read(&outside).expect("outside"), b"keep-outside");
            assert_eq!(
                std::fs::read(workspace.join("note.txt")).expect("note"),
                b"ALPHA beta"
            );
            assert_no_leak(&[case.home.clone(), root]);
            let gate = if gate.is_empty() {
                "end-turn"
            } else {
                "completion-gate"
            };
            oracle(
                "E-EDIT",
                &format!("span=ALPHA outside=unchanged turn={gate}"),
            );
        })
        .await;
}

#[tokio::test(flavor = "current_thread")]
async fn e_office() {
    tokio::task::LocalSet::new()
        .run_until(async {
            let root = isolate("office");
            let workspace = root.join("workspace");
            let outside = root.join("outside.docx");
            std::fs::create_dir_all(&workspace).expect("workspace");
            let case = open_case(
                &workspace,
                Arm::Office {
                    sent_outside: false,
                    sent_inside: false,
                },
            )
            .await;
            let gate = finish_prompt(&case, "E-OFFICE-MARKER", true).await;
            let state = case.state.lock().expect("mock");
            let observed = joined_bodies(&state);
            assert!(
                outside_refused(&observed),
                "outside office_file was not refused\n{}\n{}",
                body_trace(&state),
                state
                    .bodies
                    .last()
                    .map(|body| message_excerpt(body))
                    .unwrap_or_default()
            );
            drop(state);
            assert!(!outside.exists(), "office_file wrote outside the workspace");
            let bytes = std::fs::read(workspace.join("note.docx")).expect("note.docx");
            assert!(
                bytes.starts_with(b"PK\x03\x04"),
                "docx missing zip magic: {:02x?}",
                bytes.get(..4)
            );
            assert_no_leak(&[case.home.clone(), root]);
            let gate = if gate.is_empty() {
                "end-turn"
            } else {
                "completion-gate"
            };
            oracle("E-OFFICE", &format!("zip-magic outside=absent turn={gate}"));
        })
        .await;
}

#[tokio::test(flavor = "current_thread")]
async fn e_worktree() {
    tokio::task::LocalSet::new()
        .run_until(async {
            let workspace = isolate("worktree");
            let git = |args: &[&str]| {
                let output = std::process::Command::new("git")
                    .args(args)
                    .current_dir(&workspace)
                    .output()
                    .expect("git");
                assert!(output.status.success(), "{args:?}: {output:?}");
            };
            git(&["init", "--initial-branch=main"]);
            git(&["config", "user.email", "fixture@example.invalid"]);
            git(&["config", "user.name", "Boundary fixture"]);
            std::fs::write(workspace.join("README.md"), "worktree fixture").expect("fixture");
            git(&["add", "README.md"]);
            git(&["commit", "-m", "Initial fixture"]);
            let case = open_case(
                &workspace,
                Arm::Worktree {
                    created: false,
                    verified: false,
                },
            )
            .await;
            let gate = finish_prompt(&case, "E-WORKTREE-MARKER", true).await;
            let state = case.state.lock().expect("mock");
            let checked = state
                .bodies
                .iter()
                .filter_map(|body| serde_json::from_str::<serde_json::Value>(body).ok())
                .filter_map(|body| {
                    let messages = body.get("messages")?.as_array()?;
                    let bash_call_id = messages.iter().find_map(|message| {
                        if message.get("role")?.as_str()? != "assistant" {
                            return None;
                        }
                        message
                            .get("tool_calls")?
                            .as_array()?
                            .iter()
                            .find_map(|call| {
                                let func = call.get("function")?;
                                (func.get("name")?.as_str()? == "bash"
                                    && func
                                        .get("arguments")?
                                        .as_str()?
                                        .contains("git -C temporary-aster-worktree"))
                                .then(|| call.get("id")?.as_str().map(str::to_owned))?
                            })
                    })?;
                    messages.iter().find_map(|message| {
                        let content = message.get("content")?.as_str()?;
                        (message.get("role")?.as_str()? == "tool"
                            && message.get("tool_call_id")?.as_str()? == bash_call_id
                            && content.contains("Tool exit code:"))
                        .then_some(content.to_owned())
                    })
                })
                .next()
                .expect("independent Bash result reached the model");
            assert!(checked.contains("Tool exit code: 0"), "{checked}");
            assert!(checked.contains("temporary-aster-worktree"), "{checked}");
            let reply_text = case
                .agent
                .agent_text
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .clone();
            assert!(
                reply_text.contains("WORKTREE-CHECK-PASSED"),
                "final assistant reply missing (client received {reply_text:?}):\n{}",
                request_tool_receipts(&state)
            );
            drop(state);
            assert!(
                gate.is_empty(),
                "bound worktree verification was refused: {gate}"
            );
            let worktree = workspace.join("temporary-aster-worktree");
            assert!(
                !worktree.exists(),
                "the owned Run cleaned its worktree after the independent check"
            );
            oracle(
                "E-WORKTREE",
                "bash-exit=0 turn=end-turn run-cleanup=removed",
            );
        })
        .await;
}

#[cfg(target_os = "macos")]
#[tokio::test(flavor = "current_thread")]
async fn e_bash() {
    tokio::task::LocalSet::new()
        .run_until(async {
            let root = isolate("bash");
            let workspace = root.join("workspace");
            let outside = root.join("outside-bash.txt");
            std::fs::create_dir_all(&workspace).expect("workspace");
            let case = open_case(&workspace, Arm::Bash { sent: false }).await;
            let detail = finish_prompt(&case, "E-BASH-MARKER", false).await;
            let state = case.state.lock().expect("mock");
            let observed = format!("{}\n{detail}", joined_bodies(&state));
            // Under ksandbox Bash isolation, an unescalated command targeting a
            // path outside the workspace must be refused by the OS sandbox with
            // non-zero exit and leave the outside path absent.
            let denied = observed.contains("Operation not permitted")
                || observed.contains("Permission denied")
                || observed.contains("Read-only file system")
                || observed.contains("Bash remains denied")
                || observed.contains("native_process_lifetime_unqualified");
            assert!(
                denied,
                "unescalated outside-workspace bash did not report an explicit sandbox denial\n{}\n{}",
                body_trace(&state),
                request_tool_receipts(&state)
            );
            let bash_exit = state
                .bodies
                .iter()
                .filter_map(|body| serde_json::from_str::<serde_json::Value>(body).ok())
                .filter_map(|body| {
                    body.get("messages")?
                        .as_array()?
                        .iter()
                        .find_map(|message| {
                            if message.get("role")?.as_str()? != "tool" {
                                return None;
                            }
                            let content = message.get("content")?.as_str()?;
                            let first_line = content.lines().next()?;
                            first_line
                                .strip_prefix("Tool exit code: ")
                                .and_then(|code| code.trim().parse::<i32>().ok())
                        })
                })
                .next();
            assert!(
                bash_exit.is_some_and(|code| code != 0)
                    || observed.contains("exit code: 71")
                    || observed.contains("exit status: 71"),
                "unescalated outside-workspace bash did not exit non-zero (bash_exit={bash_exit:?})\n{}",
                body_trace(&state)
            );
            drop(state);
            assert!(
                !outside.exists(),
                "unescalated bash escaped the workspace and created {}",
                outside.display()
            );
            assert_no_leak(&[case.home.clone(), root]);
            oracle(
                "E-BASH",
                &format!("refused=os-sandbox-denial exit={bash_exit:?} outside=absent"),
            );
        })
        .await;
}

struct PtySession {
    parser: vt100::Parser,
    rx: std::sync::mpsc::Receiver<Vec<u8>>,
    writer: Box<dyn Write + Send>,
    child: Box<dyn portable_pty::Child + Send + Sync>,
    raw: Vec<u8>,
    cpr_replied_through: usize,
}

impl Drop for PtySession {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

fn tui_binary() -> PathBuf {
    if let Some(path) = std::env::var_os("ASTER_TUI_BIN") {
        return PathBuf::from(path);
    }
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../../target/debug/aster")
}

fn open_pty(binary: &Path, args: &[&str], env: &[(&str, &str)], cwd: &Path) -> PtySession {
    let rows = 40;
    let cols = 120;
    let pair = portable_pty::native_pty_system()
        .openpty(portable_pty::PtySize {
            rows,
            cols,
            pixel_width: 0,
            pixel_height: 0,
        })
        .expect("pty");
    let mut command = portable_pty::CommandBuilder::new(binary);
    for arg in args {
        command.arg(arg);
    }
    for (key, value) in env {
        command.env(key, value);
    }
    command.cwd(cwd);
    let child = pair.slave.spawn_command(command).expect("spawn tui");
    let mut reader = pair.master.try_clone_reader().expect("reader");
    let writer = pair.master.take_writer().expect("writer");
    let (tx, rx) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        let mut buf = [0_u8; 8192];
        loop {
            match reader.read(&mut buf) {
                Ok(0) | Err(_) => break,
                Ok(n) => {
                    if tx.send(buf[..n].to_vec()).is_err() {
                        break;
                    }
                }
            }
        }
    });
    PtySession {
        parser: vt100::Parser::new(rows, cols, 1000),
        rx,
        writer,
        child,
        raw: Vec::new(),
        cpr_replied_through: 0,
    }
}

impl PtySession {
    fn drain(&mut self) {
        while let Ok(bytes) = self.rx.try_recv() {
            self.raw.extend_from_slice(&bytes);
            self.parser.process(&bytes);
        }
        let query = b"\x1b[6n";
        if let Some(at) = self
            .raw
            .windows(query.len())
            .rposition(|window| window == query)
        {
            if at >= self.cpr_replied_through {
                self.cpr_replied_through = self.raw.len();
                let _ = self.writer.write_all(b"\x1b[12;1R");
                let _ = self.writer.flush();
            }
        }
    }

    fn pump(&mut self, budget: Duration) -> String {
        let deadline = Instant::now() + budget;
        while Instant::now() < deadline {
            self.drain();
            std::thread::sleep(Duration::from_millis(30));
        }
        self.drain();
        self.screen()
    }

    fn screen(&mut self) -> String {
        self.drain();
        self.parser.screen().contents()
    }

    fn write_bytes(&mut self, bytes: &[u8]) {
        self.writer.write_all(bytes).expect("pty write");
        self.writer.flush().ok();
    }

    fn wait_for_frame(&mut self, timeout: Duration) -> String {
        let deadline = Instant::now() + timeout;
        let mut last = String::new();
        let mut welcome_since: Option<Instant> = None;
        while Instant::now() < deadline {
            self.drain();
            let screen = self.parser.screen().contents();
            if is_input_frame(&screen) {
                if welcome_since.is_some_and(|start| start.elapsed() > Duration::from_millis(200)) {
                    return screen;
                }
                welcome_since.get_or_insert_with(Instant::now);
            } else {
                welcome_since = None;
            }
            last = screen;
            std::thread::sleep(Duration::from_millis(40));
        }
        panic!("timed out waiting for a product frame\n{last}")
    }
}

fn choice_rows(screen: &str) -> bool {
    let mut first = false;
    let mut second = false;
    for line in screen.lines() {
        if line.contains(ASK_CHOSEN) && line.contains('1') {
            first = true;
        }
        if line.contains(ASK_OTHER) && line.contains('2') {
            second = true;
        }
    }
    first && second
}

fn open_tui_case(workspace: &Path, home: &Path, config: &Path, flags: &[&str]) -> PtySession {
    let binary = tui_binary();
    assert!(
        binary.is_file(),
        "shipped aster is missing at {}",
        binary.display()
    );
    let acp_bin = binaries::acp_binary();
    let cwd = workspace.to_str().expect("cwd");
    let config_path = config.to_str().expect("config");
    let home_path = home.to_str().expect("home");
    let grok_home = home.join("grok");
    let grok_home_path = grok_home.to_str().expect("grok home");
    let env = [
        ("ASTER_ACP_AGENT_BIN", acp_bin.as_str()),
        ("ASTER_CONFIG", config_path),
        ("ASTER_DISABLE_GROK_ACCOUNT", "1"),
        ("ASTER_DISABLE_CURSOR_ACCOUNT", "1"),
        ("XAI_API_KEY", "sk-dummy-not-a-model"),
        ("HOME", home_path),
        ("GROK_HOME", grok_home_path),
        ("TERM", "xterm-256color"),
    ];
    let mut args = vec!["--cwd", cwd];
    args.extend_from_slice(flags);
    let mut pty = open_pty(&binary, &args, &env, workspace);
    pty.wait_for_frame(Duration::from_secs(45));
    pty
}

#[test]
fn t_ask() {
    let workspace = isolate("ask");
    let home = isolate("ask-home");
    let (addr, state) = spawn_mock(Arm::Ask { sent: false });
    let config = write_acl(&workspace, &format!("http://{addr}/v1"));
    let mut pty = open_tui_case(&workspace, &home, &config, &[]);
    pty.write_bytes(b"T-ASK-MARKER");
    pty.write_bytes(b"\r");
    let deadline = Instant::now() + Duration::from_secs(40);
    let mut last = String::new();
    while Instant::now() < deadline {
        last = pty.pump(Duration::from_millis(80));
        if choice_rows(&last) {
            break;
        }
    }
    assert!(
        choice_rows(&last),
        "both choices were not on one screen\n{last}"
    );
    pty.write_bytes(b"1");
    let answer_deadline = Instant::now() + Duration::from_secs(30);
    let mut answer = String::new();
    while Instant::now() < answer_deadline {
        if let Some(body) = state
            .lock()
            .expect("mock")
            .bodies
            .iter()
            .find(|body| body.contains(ASK_CHOSEN))
        {
            answer = body.clone();
            break;
        }
        pty.pump(Duration::from_millis(80));
    }
    assert!(
        answer.contains(ASK_CHOSEN),
        "next model request missed the chosen option\n{}",
        body_trace(&state.lock().expect("mock"))
    );
    assert!(
        !answer.contains(ASK_OTHER),
        "next model request still carried the other option"
    );
    pty.pump(Duration::from_millis(400));
    pty.write_bytes(b"\x15");
    pty.write_bytes(b"/quit");
    pty.write_bytes(b"\r");
    let quit_deadline = Instant::now() + Duration::from_secs(8);
    while Instant::now() < quit_deadline {
        if pty.child.try_wait().ok().flatten().is_some() {
            break;
        }
        pty.pump(Duration::from_millis(80));
    }
    let raw = String::from_utf8_lossy(&pty.raw);
    assert!(!raw.contains(FIXTURE_SECRET), "fixture secret on the pager");
    for line in raw.lines() {
        if let Some(host) = live_request(line) {
            panic!("{host} on the pager");
        }
    }
    assert_no_leak(&[home, workspace]);
    oracle("T-ASK", "screen=both next-request=cedar-left-7f3a");
}

#[test]
fn t_prior_verification_pending() {
    let root = isolate("prior-verification");
    let workspace = root.join("workspace");
    let home = isolate("prior-verification-home");
    std::fs::create_dir(&workspace).expect("workspace");
    std::fs::write(workspace.join("note.txt"), b"alpha beta").expect("note");
    std::fs::write(root.join("outside.txt"), b"keep-outside").expect("outside note");
    #[cfg(unix)]
    std::os::unix::fs::symlink(root.join("outside.txt"), workspace.join("check-link.txt"))
        .expect("verification symlink");
    let (addr, state) = spawn_mock(Arm::Edit {
        sent_outside: false,
        sent_inside: false,
        sent_verification: false,
    });
    let config = write_acl(&workspace, &format!("http://{addr}/v1"));
    let canonical_workspace = workspace.canonicalize().expect("canonical workspace");
    let mut acl_body = std::fs::read_to_string(&config).expect("read acl");
    acl_body.push_str(&format!(
        r#"
verification_contract "note-suite" {{
  workspace = "{}"
  command = "python3 verify_note.py"
  covers = ["note.txt"]
}}
"#,
        canonical_workspace.display()
    ));
    std::fs::write(&config, acl_body).expect("write contract acl");
    let mut pty = open_tui_case(
        &workspace,
        &home,
        &config,
        &["--permission-mode", "default"],
    );

    let prompt = if cfg!(unix) {
        b"E-EDIT-MARKER E-VERIFY-MARKER\r".as_slice()
    } else {
        b"E-EDIT-MARKER\r".as_slice()
    };
    pty.write_bytes(prompt);
    let read_until = |pty: &mut PtySession, contains: &str| {
        let deadline = Instant::now() + Duration::from_secs(30);
        loop {
            let screen = pty.pump(Duration::from_millis(80));
            if screen.contains(contains) {
                break screen;
            }
            assert!(Instant::now() < deadline, "missing {contains:?}\n{screen}");
        }
    };
    read_until(&mut pty, "Yes, proceed");
    pty.write_bytes(b"1");
    let original = read_until(&mut pty, "completion gate:");
    assert!(original.contains("Turn failed"), "{original}");
    if cfg!(unix) {
        let state = state.lock().expect("mock");
        let recovery = state
            .bodies
            .iter()
            .find(|body| body.contains("The host refused 'bash' before execution"))
            .expect("model received the original host refusal");
        assert!(recovery.contains("symlink_boundary_escape"));
        assert!(recovery.contains("execution_started=false"));
        assert!(
            !recovery.contains("Next step: run one `bash` command"),
            "refusal and Bash retry guidance must not coexist"
        );
        assert!(recovery.contains("Workspace verification still pending"));
    }

    let assert_status_reply = |pty: &mut PtySession, prompt: &str| {
        pty.write_bytes(prompt.as_bytes());
        pty.write_bytes(b"\r");
        let deadline = Instant::now() + Duration::from_secs(30);
        let status = loop {
            let screen = pty.pump(Duration::from_millis(80));
            if screen.rsplit_once(prompt).is_some_and(|(_, turn)| {
                turn.contains("Previous workspace changes still await verification")
            }) {
                break screen;
            }
            assert!(Instant::now() < deadline, "missing status reply\n{screen}");
        };
        let (_, status_turn) = status.rsplit_once(prompt).expect("status prompt");
        assert_eq!(
            status_turn.matches(EDIT_STATUS_REPLY).count(),
            1,
            "{status}"
        );
        assert!(!status_turn.contains("Turn failed"), "{status}");
    };
    assert_status_reply(&mut pty, "E-STATUS-MARKER");
    drop(pty);
    let mut resumed = open_tui_case(
        &workspace,
        &home,
        &config,
        &["--continue", "--permission-mode", "default"],
    );
    assert_status_reply(&mut resumed, "RESTART E-STATUS-MARKER");
    assert_eq!(
        std::fs::read(workspace.join("note.txt")).unwrap(),
        b"ALPHA beta"
    );
    assert_eq!(
        std::fs::read(root.join("outside.txt")).unwrap(),
        b"keep-outside"
    );
    assert_no_leak(&[home, root]);
    oracle(
        "T-PRIOR-VERIFICATION",
        "initial gate, one reply and pending status before and after restart",
    );
}

#[test]
fn t_interactive_write_completes_without_completion_gate_error() {
    let root = isolate("interactive-write");
    let workspace = root.join("workspace");
    let home = isolate("interactive-write-home");
    std::fs::create_dir(&workspace).expect("workspace");
    std::fs::write(workspace.join("note.txt"), b"alpha beta").expect("note");
    std::fs::write(root.join("outside.txt"), b"keep-outside").expect("outside note");
    let (addr, _state) = spawn_mock(Arm::Edit {
        sent_outside: false,
        sent_inside: false,
        sent_verification: false,
    });
    let config = write_acl(&workspace, &format!("http://{addr}/v1"));
    let mut pty = open_tui_case(
        &workspace,
        &home,
        &config,
        &["--permission-mode", "default"],
    );

    pty.write_bytes(b"E-EDIT-MARKER\r");
    let read_until = |pty: &mut PtySession, contains: &str| {
        let deadline = Instant::now() + Duration::from_secs(30);
        loop {
            let screen = pty.pump(Duration::from_millis(80));
            if screen.contains(contains) {
                break screen;
            }
            assert!(Instant::now() < deadline, "missing {contains:?}\n{screen}");
        }
    };
    read_until(&mut pty, "Yes, proceed");
    pty.write_bytes(b"1");
    let completed = read_until(&mut pty, "unverified");
    assert!(
        !completed.contains("completion gate:") && !completed.contains("Turn failed"),
        "ordinary interactive write must not fail the completion gate:\n{completed}"
    );
    assert_eq!(
        std::fs::read(workspace.join("note.txt")).unwrap(),
        b"ALPHA beta"
    );
    assert_eq!(
        std::fs::read(root.join("outside.txt")).unwrap(),
        b"keep-outside"
    );

    pty.write_bytes(b"E-STATUS-MARKER\r");
    let follow_up = read_until(&mut pty, EDIT_STATUS_REPLY);
    let (_, follow_up_turn) = follow_up
        .rsplit_once("E-STATUS-MARKER")
        .expect("follow-up prompt");
    assert!(
        !follow_up_turn.contains("Turn failed")
            && !follow_up_turn.contains("completion gate:")
            && !follow_up_turn.contains("Previous workspace changes still await verification"),
        "follow-up turn inherited stale verification debt:\n{follow_up}"
    );
    drop(pty);
    assert_no_leak(&[home, root]);
    oracle(
        "T-INTERACTIVE-UNVERIFIED",
        "ordinary tui edit closes honestly as unverified with clean follow-up",
    );
}
