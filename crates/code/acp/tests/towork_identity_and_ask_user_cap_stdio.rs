//! Real `aster-acp` stdio E2E verification for:
//! 1. ToWork host identity override (`_meta.asterHost.role`) replacing the default Aster identity.
//! 2. Exceeding the 3-question `ask_user` per-run budget recovering via tool error instead of
//!    aborting the ACP prompt turn with JSON-RPC `-32603 (ask_user question cap exceeded)`.

use std::collections::HashMap;
use std::path::Path;
use std::process::Stdio;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use serde_json::{json, Value};
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader, Lines};
use tokio::net::TcpListener;
use tokio::process::{Child, ChildStdin, ChildStdout};

const MODEL: &str = "openai-responses/model-a";
const TOWORK_ROLE: &str = "You are ToWork, an expert AI assistant in the workspace. Use exposed tools to inspect, edit, and verify until complete.";
const FINAL_ANSWER: &str = "已按合理假设完成通友科技介绍材料。";

#[tokio::test]
async fn real_acp_preserves_towork_identity_and_recovers_on_fourth_ask_user() {
    verify_questions(false).await;
}

#[tokio::test]
async fn malformed_options_do_not_prompt_or_consume_a_question_slot() {
    verify_questions(true).await;
}

async fn verify_questions(malformed_first: bool) {
    let root = tempfile::tempdir().unwrap();
    let workspace = root.path().join("workspace");
    std::fs::create_dir(&workspace).unwrap();

    let gateway = Gateway::start(malformed_first).await;
    let config = root.path().join("config.acl");
    std::fs::write(
        &config,
        format!(
            r#"
default_model = "{MODEL}"
import_accounts = []
sessions_dir = {sessions}
project_doc_max_bytes = 0
providers "openai-responses" {{
  api_key = "synthetic-proxy-token"
  base_url = "http://{}/v1"
  models "model-a" {{}}
}}
"#,
            gateway.address,
            sessions = json!(root.path().join("sessions")),
        ),
    )
    .unwrap();

    let mut agent = Agent::launch(root.path(), &workspace, &config);
    let initialized = agent
        .rpc(json!({
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": {
                "protocolVersion": 1,
                "clientCapabilities": {},
                "clientInfo": {"name": "towork", "title": "ToWork", "version": "0.7.9"}
            }
        }))
        .await;
    assert!(initialized.get("result").is_some(), "{initialized}");

    let opened = agent
        .rpc(json!({
            "jsonrpc": "2.0",
            "id": 2,
            "method": "session/new",
            "params": {
                "cwd": workspace,
                "mcpServers": [],
                "_meta": {
                    "asterHost": {
                        "role": TOWORK_ROLE
                    }
                }
            }
        }))
        .await;
    assert!(opened.get("result").is_some(), "{opened}");
    let session = opened["result"]["sessionId"].as_str().unwrap().to_owned();

    let prompt_result = agent
        .rpc(json!({
            "jsonrpc": "2.0",
            "id": 3,
            "method": "session/prompt",
            "params": {
                "sessionId": session,
                "prompt": [{"type": "text", "text": "帮我做一个通友科技的介绍材料"}]
            }
        }))
        .await;

    assert!(
        prompt_result.get("error").is_none(),
        "4th ask_user must recover cleanly instead of returning JSON-RPC error: {prompt_result}"
    );
    assert_eq!(
        prompt_result["result"]["stopReason"], "end_turn",
        "{prompt_result}"
    );
    assert_eq!(
        agent.questions_answered.len(),
        3,
        "exactly 3 ask_user prompts should reach the ACP client: {:?}",
        agent.questions_answered
    );

    let streamed_text: String = agent
        .seen
        .iter()
        .filter(|event| event["params"]["update"]["sessionUpdate"] == "agent_message_chunk")
        .filter_map(|event| event["params"]["update"]["content"]["text"].as_str())
        .collect();
    assert!(
        streamed_text.contains(FINAL_ANSWER),
        "expected final answer in ACP stream, got `{streamed_text}`"
    );

    agent.child.kill().await.unwrap();
    agent.child.wait().await.unwrap();

    let requests = gateway.requests.lock().unwrap();
    let main_requests: Vec<_> = requests
        .iter()
        .filter(|req| req.has_ask_user_tool())
        .collect();
    let main_requests = if malformed_first {
        assert_eq!(main_requests.len(), 6);
        let inputs = main_requests[1].body["input"].as_array().unwrap();
        let call = inputs
            .iter()
            .find(|item| item["type"] == "function_call" && item["name"] == "ask_user")
            .unwrap();
        let call_id = call["call_id"].as_str().unwrap();
        assert!(
            inputs.iter().any(|item| {
                item["type"] == "function_call_output"
                    && item["call_id"] == call_id
                    && item["output"]
                        .as_str()
                        .is_some_and(|out| out.contains("/options/1"))
            }),
            "invalid choices must go back to the model before prompting"
        );
        &main_requests[1..]
    } else {
        &main_requests[..]
    };
    assert_eq!(
        main_requests.len(),
        5,
        "expected 5 model turns (3 answered questions + 1 cap-exceeded tool error + 1 final answer), got {}",
        main_requests.len()
    );

    // 1. Verify ToWork system identity replaced default Aster identity in the real wire payload.
    let instructions = main_requests[0].body["instructions"]
        .as_str()
        .expect("instructions present on Responses API request");
    assert!(
        instructions.contains("You are ToWork"),
        "system prompt must carry ToWork role: {instructions}"
    );
    assert!(
        !instructions.contains("You are Aster"),
        "default Aster identity leaked into ToWork system prompt: {instructions}"
    );
    assert!(
        !instructions.contains("Aster Code"),
        "Aster Code identity leaked into ToWork system prompt: {instructions}"
    );

    // 2. Verify the 5th model turn received the recoverable cap-exceeded tool output for Q4.
    let final_inputs = main_requests[4].body["input"]
        .as_array()
        .expect("input array on final turn");
    let cap_error_output = final_inputs.iter().find(|item| {
        item["type"] == "function_call_output"
            && item["output"]
                .as_str()
                .is_some_and(|out| out.contains("ask_user question cap exceeded"))
    });
    assert!(
        cap_error_output.is_some(),
        "final model turn must see recoverable cap-exceeded tool error: {final_inputs:?}"
    );
}

struct Agent {
    child: Child,
    input: ChildStdin,
    output: Lines<BufReader<ChildStdout>>,
    questions_answered: Vec<String>,
    seen: Vec<Value>,
}

impl Agent {
    fn launch(root: &Path, workspace: &Path, config: &Path) -> Self {
        let mut child = tokio::process::Command::new(env!("CARGO_BIN_EXE_aster-acp"))
            .current_dir(workspace)
            .arg("--cwd")
            .arg(workspace)
            .arg("--config")
            .arg(config)
            .env_clear()
            .env("PATH", std::env::var_os("PATH").unwrap_or_default())
            .env("ASTER_HOME", root.join("product"))
            .env("ASTER_STATE_HOME", root.join("state"))
            .env("ASTER_LOG_DIR", root.join("logs"))
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::inherit())
            .kill_on_drop(true)
            .spawn()
            .unwrap();
        Self {
            input: child.stdin.take().unwrap(),
            output: BufReader::new(child.stdout.take().unwrap()).lines(),
            child,
            questions_answered: Vec::new(),
            seen: Vec::new(),
        }
    }

    async fn send(&mut self, message: Value) {
        self.input
            .write_all(format!("{message}\n").as_bytes())
            .await
            .unwrap();
        self.input.flush().await.unwrap();
    }

    async fn rpc(&mut self, request: Value) -> Value {
        let id = request["id"].clone();
        self.send(request).await;
        tokio::time::timeout(Duration::from_secs(30), async {
            loop {
                let line = self
                    .output
                    .next_line()
                    .await
                    .unwrap()
                    .expect("ACP stdout ended");
                let value: Value = serde_json::from_str(&line).unwrap();
                self.seen.push(value.clone());
                if value.get("method").is_none() && value["id"] == id {
                    return value;
                }
                if value.get("id").is_none() || value.get("method").is_none() {
                    continue;
                }
                let result = match value["method"].as_str().unwrap() {
                    "session/request_permission" => {
                        let title = value["params"]["toolCall"]["title"]
                            .as_str()
                            .unwrap_or("")
                            .to_owned();
                        assert!(
                            value["params"]["_meta"]["question"].is_object(),
                            "expected question permission request, got {value}"
                        );
                        self.questions_answered.push(title);
                        let option_id = value["params"]["options"][0]["optionId"]
                            .as_str()
                            .unwrap()
                            .to_owned();
                        json!({
                            "outcome": {
                                "outcome": "selected",
                                "optionId": option_id
                            }
                        })
                    }
                    other => panic!("unexpected ACP client request {other}: {value}"),
                };
                self.send(json!({"jsonrpc": "2.0", "id": value["id"], "result": result}))
                    .await;
            }
        })
        .await
        .unwrap_or_else(|_| panic!("ACP response timed out; saw {:?}", self.seen))
    }
}

#[derive(Debug)]
struct Request {
    body: Value,
}

impl Request {
    fn has_ask_user_tool(&self) -> bool {
        self.body["tools"]
            .as_array()
            .into_iter()
            .flatten()
            .any(|tool| tool["name"] == "ask_user")
    }
}

struct Gateway {
    address: std::net::SocketAddr,
    requests: Arc<Mutex<Vec<Request>>>,
    task: tokio::task::JoinHandle<()>,
}

impl Gateway {
    async fn start(malformed_first: bool) -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let requests = Arc::new(Mutex::new(Vec::new()));
        let received = Arc::clone(&requests);
        let task = tokio::spawn(async move {
            let mut main_calls = 0usize;
            loop {
                let (mut stream, _) = listener.accept().await.unwrap();
                tokio::time::timeout(Duration::from_secs(30), async {
                    let mut reader = BufReader::new(&mut stream);
                    let mut first = String::new();
                    reader.read_line(&mut first).await.unwrap();
                    let mut headers = HashMap::new();
                    loop {
                        let mut line = String::new();
                        assert!(reader.read_line(&mut line).await.unwrap() > 0);
                        if line == "\r\n" {
                            break;
                        }
                        let (key, value) = line.split_once(':').unwrap();
                        headers.insert(key.to_ascii_lowercase(), value.trim().to_owned());
                    }
                    let length: usize = headers["content-length"].parse().unwrap();
                    let mut bytes = vec![0; length];
                    reader.read_exact(&mut bytes).await.unwrap();
                    let request = Request {
                        body: serde_json::from_slice(&bytes).unwrap(),
                    };

                    let mut events = Vec::new();
                    if request.has_ask_user_tool() {
                        main_calls += 1;
                        if main_calls <= 4 + usize::from(malformed_first) {
                            let call_id = format!("call-ask-{main_calls}");
                            let item_id = format!("item-ask-{main_calls}");
                            let mut args = json!({
                                "question": format!("确认问题 {main_calls}？"),
                                "options": ["标准方案", "精简方案"],
                                "allow_free_text": true
                            });
                            if malformed_first && main_calls == 1 {
                                args["options"][1] = json!(42);
                            }
                            let args = args.to_string();
                            events.extend([
                                json!({
                                    "type": "response.output_item.added",
                                    "item": {
                                        "type": "function_call",
                                        "id": item_id,
                                        "call_id": call_id,
                                        "name": "ask_user",
                                        "arguments": ""
                                    }
                                }),
                                json!({
                                    "type": "response.function_call_arguments.delta",
                                    "item_id": item_id,
                                    "delta": args
                                }),
                            ]);
                        } else {
                            events.push(json!({
                                "type": "response.output_text.delta",
                                "delta": FINAL_ANSWER
                            }));
                        }
                    } else {
                        events.push(json!({
                            "type": "response.output_text.delta",
                            "delta": FINAL_ANSWER
                        }));
                    }
                    events.push(json!({
                        "type": "response.completed",
                        "response": {
                            "id": format!("response-{main_calls}"),
                            "usage": {"input_tokens": 10, "output_tokens": 6, "total_tokens": 16},
                            "output": []
                        }
                    }));
                    received.lock().unwrap().push(request);
                    let body: String = events
                        .iter()
                        .map(|event| format!("data: {event}\n\n"))
                        .collect();
                    let response_headers = format!(
                        "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                        body.len()
                    );
                    stream.write_all(response_headers.as_bytes()).await.unwrap();
                    stream.write_all(body.as_bytes()).await.unwrap();
                })
                .await
                .expect("bounded gateway request");
            }
        });
        Self {
            address,
            requests,
            task,
        }
    }
}

impl Drop for Gateway {
    fn drop(&mut self) {
        self.task.abort();
    }
}
