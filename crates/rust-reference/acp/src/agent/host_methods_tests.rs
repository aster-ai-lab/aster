use super::*;
use agent_client_protocol::{self as acp, Agent as _};
use aster_core::llm::{LlmClient, LlmResponse, Message, StreamEvent, TokenUsage, ToolDefinition};
use aster_core::store::{MemorySessionStore, TranscriptEntryKind};
use serde_json::{json, Value};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use tokio::sync::{broadcast, mpsc, Notify};

#[test]
fn every_host_method_parses_back_from_its_name() {
    for method in HostMethod::ALL {
        let wire = match method {
            HostMethod::GoalCommand => "aster/goal/state",
            HostMethod::Review => "aster/review/target",
            other => other.as_str(),
        };
        assert_eq!(HostMethod::parse(wire), Some(method), "{wire}");
    }
}

#[test]
fn protocol_and_unknown_methods_are_outside_the_host_set() {
    for wire in [
        "session/prompt",
        "aster/goal",
        "aster/goal/unknown",
        "aster/review",
        "aster/session/transcript/page",
        "aster/session/fork/prefix",
        "aster/session/tooling",
        "aster/session",
        "aster/session/infos",
        "aster/permission_posture/set",
        "_meta/unknown",
        "",
    ] {
        assert_eq!(HostMethod::parse(wire), None, "{wire}");
    }
    assert_eq!(
        HostMethod::parse("aster/compact_conversation/start"),
        Some(HostMethod::CompactConversation)
    );
    assert_eq!(
        HostMethod::parse("aster/interject/cancel"),
        Some(HostMethod::Interject)
    );
}

const WIRE_SURFACE_GOLDEN: &str =
    include_str!("../../../../code/acp/tests/fixtures/acp_wire_surface_v1.json");

fn golden_strings(golden: &Value, key: &str) -> Vec<String> {
    golden["hostMethods"][key]
        .as_array()
        .unwrap_or_else(|| panic!("golden hostMethods.{key}"))
        .iter()
        .map(|name| name.as_str().expect("golden name").to_owned())
        .collect()
}

/// A rename, removal or unlisted addition of a host method changes the wire
/// that Studio and the pager already speak; the golden must change with it.
#[test]
fn host_method_wire_names_match_the_golden_surface() {
    let golden: Value = serde_json::from_str(WIRE_SURFACE_GOLDEN).unwrap();
    let names = golden_strings(&golden, "names");
    let unique: std::collections::BTreeSet<_> = names.iter().collect();
    assert_eq!(unique.len(), names.len(), "duplicate golden host method");
    let mut listed = Vec::new();
    for name in &names {
        let method = HostMethod::parse(name)
            .unwrap_or_else(|| panic!("golden host method {name} no longer parses"));
        listed.push(method);
    }
    for family in golden_strings(&golden, "prefixFamilies") {
        let method = HostMethod::parse(&format!("{family}/probe"))
            .unwrap_or_else(|| panic!("golden family {family} no longer parses"));
        assert_eq!(method.as_str(), family, "family prefix drifted");
        listed.push(method);
    }
    for method in HostMethod::ALL {
        assert!(
            listed.contains(&method),
            "{method:?} is on the wire but not in acp_wire_surface_v1.json"
        );
    }
}

#[test]
fn execution_observe_const_matches_the_golden_surface() {
    let golden: Value = serde_json::from_str(WIRE_SURFACE_GOLDEN).unwrap();
    assert_eq!(
        golden["executionObserve"]["codeConst"],
        crate::run_observation::METHOD
    );
}

struct WireModel {
    calls: AtomicUsize,
    prompt_tokens: AtomicUsize,
    block_third: AtomicBool,
    started: Notify,
    release: broadcast::Sender<()>,
}

impl Default for WireModel {
    fn default() -> Self {
        Self {
            calls: AtomicUsize::new(0),
            prompt_tokens: AtomicUsize::new(0),
            block_third: AtomicBool::new(false),
            started: Notify::new(),
            release: broadcast::channel(1).0,
        }
    }
}

impl WireModel {
    fn usage(&self) -> TokenUsage {
        let prompt_tokens = self.prompt_tokens.load(Ordering::SeqCst);
        TokenUsage {
            prompt_tokens,
            total_tokens: prompt_tokens,
            ..TokenUsage::default()
        }
    }
}

#[async_trait::async_trait]
impl LlmClient for WireModel {
    async fn complete(
        &self,
        _messages: &[Message],
        _system: Option<&str>,
        _tools: &[ToolDefinition],
    ) -> anyhow::Result<LlmResponse> {
        let call = self.calls.fetch_add(1, Ordering::SeqCst);
        if call >= 2 && self.block_third.load(Ordering::SeqCst) {
            self.started.notify_one();
            let _ = self.release.subscribe().recv().await;
        }
        Ok(LlmResponse {
            message: Message::assistant(format!("answer-{}", call + 1).as_str()),
            usage: self.usage(),
            stop_reason: None,
            token_logprobs: Vec::new(),
            meta: None,
        })
    }

    async fn complete_streaming(
        &self,
        _messages: &[Message],
        _system: Option<&str>,
        _tools: &[ToolDefinition],
        _cancel: tokio_util::sync::CancellationToken,
    ) -> anyhow::Result<mpsc::Receiver<StreamEvent>> {
        let call = self.calls.fetch_add(1, Ordering::SeqCst);
        let (sender, receiver) = mpsc::channel(2);
        let blocking = call >= 2 && self.block_third.load(Ordering::SeqCst);
        let usage = self.usage();
        let mut release = self.release.subscribe();
        tokio::spawn(async move {
            if blocking {
                let _ = release.recv().await;
            }
            let _ = sender
                .send(StreamEvent::Done(LlmResponse {
                    message: Message::assistant(format!("answer-{}", call + 1).as_str()),
                    usage,
                    stop_reason: None,
                    token_logprobs: Vec::new(),
                    meta: None,
                }))
                .await;
        });
        if blocking {
            self.started.notify_one();
        }
        Ok(receiver)
    }
}

struct WireFixture {
    root: tempfile::TempDir,
    host: AsterCodeAgent,
    session_id: String,
    source: Arc<AgentSession>,
    model: Arc<WireModel>,
}

async fn wire_fixture() -> WireFixture {
    Box::pin(wire_fixture_with(None, None)).await
}

async fn wire_fixture_with(
    work_policy: Option<aster_core::WorkPolicyV1>,
    hook: Option<Arc<dyn aster_core::hooks::HookExecutor>>,
) -> WireFixture {
    let root = tempfile::tempdir().unwrap();
    let mut launch = test_launch(Some(root.path().join("sessions")));
    launch.workspace = root.path().to_path_buf();
    let host = AsterCodeAgent::new(launch.clone());
    let opened = host
        .new_session(
            acp::NewSessionRequest::new(root.path()).meta(
                json!({"asterEngineering":{"policy":"none"}})
                    .as_object()
                    .unwrap()
                    .clone(),
            ),
        )
        .await
        .unwrap();
    let session_id = opened.session_id.0.to_string();
    let core = Agent::from_config(launch.config).await.unwrap();
    let model = Arc::new(WireModel::default());
    let mut options = SessionOptions::new()
        .with_session_id(session_id.clone())
        .with_session_store(Arc::new(MemorySessionStore::new()))
        .with_llm_client(model.clone())
        .with_auto_save(true)
        .with_planning_mode(aster_core::PlanningMode::Disabled)
        .with_continuation(false);
    if let Some(policy) = work_policy {
        options = options.with_work_policy(policy);
    }
    if let Some(hook) = hook {
        options = options.with_hook_executor(hook);
    }
    let source = core
        .session_async(root.path().display().to_string(), Some(options))
        .await
        .unwrap();
    let source = Arc::new(source);
    let original = {
        let mut sessions = host.sessions.lock().await;
        std::mem::replace(
            &mut Arc::get_mut(sessions.get_mut(&session_id).unwrap())
                .unwrap()
                .session,
            Arc::clone(&source),
        )
    };
    original.close().await;
    *host.core_agent.lock().await = Some(Arc::new(core));
    source.send("question-1", None).await.unwrap();
    source.send("question-2", None).await.unwrap();
    source.save().await.unwrap();
    WireFixture {
        root,
        host,
        session_id,
        source,
        model,
    }
}

async fn ext(host: &AsterCodeAgent, method: &str, params: Value) -> acp::Result<Value> {
    let raw = serde_json::value::to_raw_value(&params).unwrap();
    let response = host
        .ext_method(acp::ExtRequest::new(method, raw.into()))
        .await?;
    Ok(serde_json::from_str(response.0.get()).unwrap())
}

#[tokio::test]
async fn context_uses_the_latest_report() {
    let fixture = wire_fixture().await;
    fixture.model.prompt_tokens.store(73, Ordering::SeqCst);
    fixture.source.send("measured-one", None).await.unwrap();
    fixture.model.prompt_tokens.store(131, Ordering::SeqCst);
    fixture.source.send("measured-two", None).await.unwrap();
    assert!(fixture.source.recorded_usage_tokens().0 > 131);
    let response = ext(
        &fixture.host,
        "aster/session/info",
        json!({"sessionId":fixture.session_id}),
    )
    .await
    .unwrap();
    assert_eq!(response["result"]["context"]["used"], 131);
    assert_eq!(response["result"]["turns"], 4);
    assert_eq!(response["result"]["context"]["breakdownAvailable"], false);
    assert_eq!(response["result"]["context"]["usageAvailable"], true);

    fixture.model.prompt_tokens.store(0, Ordering::SeqCst);
    fixture.source.send("reported-zero", None).await.unwrap();
    let response = ext(
        &fixture.host,
        "aster/session/info",
        json!({"sessionId":fixture.session_id}),
    )
    .await
    .unwrap();
    assert_eq!(response["result"]["context"]["used"], 0);
    assert_eq!(response["result"]["context"]["usageAvailable"], true);
    fixture.source.close().await;
}

#[tokio::test]
async fn queued_plain_prompt_announces_start_before_the_first_model_output() {
    use std::future::Future;
    use tokio::io::AsyncBufReadExt;
    use tokio_util::compat::{TokioAsyncReadCompatExt, TokioAsyncWriteCompatExt};

    tokio::task::LocalSet::new().run_until(async {
        let fixture = wire_fixture().await;
        let calls_before = fixture.model.calls.load(Ordering::SeqCst);
        fixture.model.block_third.store(true, Ordering::SeqCst);
        let (client_end, agent_end) = tokio::io::duplex(64 * 1024);
        let (read, write) = tokio::io::split(agent_end);
        let (connection, io) = acp::AgentSideConnection::new(
            AsterCodeAgent::new(test_launch(None)), write.compat_write(), read.compat(),
            |future| { tokio::task::spawn_local(future); },
        );
        let transport = tokio::task::spawn_local(io);
        fixture.host.set_client(Rc::new(connection));
        let queue = fixture.host.sessions.lock().await[&fixture.session_id].turn_queue.clone();
        let previous = queue.acquire_owned().await.unwrap();
        let request = acp::PromptRequest::new(acp::SessionId::new(fixture.session_id.clone()),
            vec![acp::ContentBlock::Text(acp::TextContent::new("follow-up"))])
            .meta(json!({"promptId":"queued-plain","aster/turnBoundary":true}).as_object().cloned());
        let mut prompt = Box::pin(fixture.host.prompt(request));
        assert!(std::future::poll_fn(|cx| std::task::Poll::Ready(prompt.as_mut().poll(cx).is_pending())).await);
        assert_eq!(fixture.model.calls.load(Ordering::SeqCst), calls_before);
        let mut reader = tokio::io::BufReader::new(client_end);
        // Immediate enqueue ack arrives while the previous turn still owns `turn_queue`.
        let enqueued = async {
            loop {
                let mut line = String::new();
                assert_ne!(reader.read_line(&mut line).await.unwrap(), 0);
                let message: Value = serde_json::from_str(&line).unwrap();
                if message["method"] == "_aster/queue/changed" || message["method"] == "aster/queue/changed" {
                    assert_eq!(message["params"]["entries"][0]["id"], "queued-plain");
                    assert!(message["params"].get("runningPromptId").is_none());
                    break;
                }
            }
        };
        tokio::select! {
            result = &mut prompt => panic!("the previous permit has not been released: {result:?}"),
            result = tokio::time::timeout(std::time::Duration::from_secs(2), enqueued) => result.expect("queued enqueue ack must arrive while waiting for turn_queue"),
        }
        drop(previous);
        let started = async {
            loop {
                let mut line = String::new();
                assert_ne!(reader.read_line(&mut line).await.unwrap(), 0);
                let message: Value = serde_json::from_str(&line).unwrap();
                if message["method"] == "_aster/queue/changed" || message["method"] == "aster/queue/changed" {
                    assert_eq!(message["params"]["runningPromptId"], "queued-plain");
                    break;
                }
            }
        };
        tokio::select! {
            result = &mut prompt => panic!("the model has not been released: {result:?}"),
            result = tokio::time::timeout(std::time::Duration::from_secs(2), started) => result.expect("queued start must reach the client before model output"),
        }
        tokio::select! {
            result = &mut prompt => panic!("the model has not been released: {result:?}"),
            _ = fixture.model.started.notified() => {},
        }
        fixture.model.block_third.store(false, Ordering::SeqCst);
        fixture.model.release.send(()).unwrap();
        let response = tokio::time::timeout(std::time::Duration::from_secs(3), prompt).await.unwrap().unwrap();
        assert_eq!(response.meta.as_ref().unwrap()["promptId"], "queued-plain");
        let boundary = fixture.source.transcript_entries().unwrap().pop().unwrap();
        assert_eq!(boundary.kind, aster_core::store::TranscriptEntryKind::TurnComplete);
        assert_eq!(response.meta.as_ref().unwrap()["aster/turnBoundary"], boundary.entry_id);
        fixture.source.close().await;
        transport.abort();
    }).await;
}

fn page_params(fixture: &WireFixture, limit: usize, cursor: Value) -> Value {
    json!({
        "schema": TRANSCRIPT_PAGE_SCHEMA,
        "sessionId": fixture.session_id,
        "operationId": "page-operation",
        "cwd": fixture.root.path(),
        "limit": limit,
        "cursor": cursor,
    })
}

#[tokio::test]
async fn workspace_search_uses_current_session_sources_and_governed_permissions_without_a_model() {
    let fixture = wire_fixture().await;
    let foreign = tempfile::tempdir().unwrap();
    let source = fixture.root.path().join("evidence.rs");
    std::fs::write(&source, "pub fn workspace_evidence_marker() {}\n").unwrap();
    std::fs::write(
        fixture.root.path().join(".env"),
        "secret_qxv_marker=private\n",
    )
    .unwrap();
    let calls = fixture.model.calls.load(Ordering::SeqCst);
    let params = json!({
        "schema":WORKSPACE_SEARCH_SCHEMA,"sessionId":fixture.session_id,
        "operationId":"workspace-search","cwd":fixture.root.path(),
        "query":"workspace_evidence_marker",
    });
    assert!(ext(
        &fixture.host,
        HostMethod::WorkspaceSearch.as_str(),
        params.clone()
    )
    .await
    .is_err());
    fixture
        .source
        .set_permission_policy(aster_core::permissions::PermissionPolicy::new().allow("search"))
        .unwrap();
    let result = tokio::time::timeout(std::time::Duration::from_secs(10), async {
        loop {
            let result = ext(
                &fixture.host,
                HostMethod::WorkspaceSearch.as_str(),
                params.clone(),
            )
            .await
            .unwrap();
            if result["output"]
                .as_str()
                .unwrap()
                .contains("workspace_evidence_marker")
            {
                break result;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
    })
    .await
    .unwrap();
    assert_eq!(result["schema"], WORKSPACE_SEARCH_SCHEMA);
    assert_eq!(result["sessionId"], fixture.session_id);
    assert_eq!(result["operationId"], "workspace-search");
    assert_eq!(result["cwd"], fixture.root.path().to_str().unwrap());
    assert!(result["metadata"]["results"]
        .as_array()
        .unwrap()
        .iter()
        .all(|hit| hit["digest_verified"] == true));
    std::fs::write(&source, "pub fn changed_evidence_marker() {}\n").unwrap();
    let changed = ext(
        &fixture.host,
        HostMethod::WorkspaceSearch.as_str(),
        params.clone(),
    )
    .await
    .unwrap();
    assert!(!changed["output"]
        .as_str()
        .unwrap()
        .contains("workspace_evidence_marker"));
    let mut secret_params = params.clone();
    secret_params["query"] = json!("secret_qxv_marker");
    let secret = ext(
        &fixture.host,
        HostMethod::WorkspaceSearch.as_str(),
        secret_params,
    )
    .await;
    assert!(!secret.unwrap()["output"]
        .as_str()
        .unwrap()
        .contains("secret_qxv_marker"));
    for (key, value) in [
        ("cwd", json!(foreign.path())),
        ("sessionId", json!("unknown-session")),
        ("schema", json!("unknown-schema")),
        ("query", json!("")),
        ("query", json!("invalid\u{0000}query")),
        ("query", json!(42)),
        ("query", json!("x".repeat(2049))),
        ("operationId", json!("")),
        ("path", json!("../outside")),
    ] {
        let mut invalid = params.clone();
        invalid[key] = value;
        assert!(
            ext(&fixture.host, HostMethod::WorkspaceSearch.as_str(), invalid)
                .await
                .is_err()
        );
    }
    fixture
        .source
        .set_permission_policy(aster_core::permissions::PermissionPolicy::new().deny("search"))
        .unwrap();
    assert!(ext(
        &fixture.host,
        HostMethod::WorkspaceSearch.as_str(),
        params.clone()
    )
    .await
    .is_err());
    assert_eq!(fixture.model.calls.load(Ordering::SeqCst), calls);
    assert_eq!(
        std::fs::read_to_string(&source).unwrap(),
        "pub fn changed_evidence_marker() {}\n"
    );
    assert_eq!(
        std::fs::read_to_string(fixture.root.path().join(".env")).unwrap(),
        "secret_qxv_marker=private\n"
    );
    fixture.source.close().await;
    assert!(
        ext(&fixture.host, HostMethod::WorkspaceSearch.as_str(), params)
            .await
            .is_err()
    );
}

fn fork_params(fixture: &WireFixture, target: &str, page: &Value, boundary: &str) -> Value {
    json!({
        "schema": PREFIX_FORK_SCHEMA,
        "sessionId": fixture.session_id,
        "operationId": format!("fork-{target}"),
        "request": {
            "boundary_entry_id": boundary,
            "expected_cut": page["page"]["source_cut"],
            "target_session_id": target,
            "expected_workspace": fixture.root.path(),
        }
    })
}

#[tokio::test]
async fn transcript_page_and_tooling_use_core_identity_and_actual_definitions() {
    let fixture = wire_fixture().await;
    let first = ext(
        &fixture.host,
        HostMethod::SessionTranscriptPage.as_str(),
        page_params(&fixture, 2, Value::Null),
    )
    .await
    .unwrap();
    assert_eq!(first["schema"], TRANSCRIPT_PAGE_SCHEMA);
    assert_eq!(first["operationId"], "page-operation");
    assert_eq!(first["page"]["entries"].as_array().unwrap().len(), 2);
    let cursor = first["page"]["next_cursor"].clone();
    assert!(cursor.is_object());
    let second = ext(
        &fixture.host,
        HostMethod::SessionTranscriptPage.as_str(),
        page_params(&fixture, 2, cursor.clone()),
    )
    .await
    .unwrap();
    let entries = second["page"]["entries"].as_array().unwrap();
    assert_eq!(entries[0]["kind"], "turn_complete");
    assert_eq!(entries[1]["kind"], "user");

    let tooling = ext(
        &fixture.host,
        HostMethod::SessionTooling.as_str(),
        json!({
            "schema": TOOLING_SCHEMA,
            "sessionId": fixture.session_id,
            "operationId": "tooling-operation",
            "cwd": fixture.root.path(),
        }),
    )
    .await
    .unwrap();
    assert_eq!(tooling["schema"], TOOLING_SCHEMA);
    assert_eq!(
        tooling["tools"],
        serde_json::to_value(fixture.source.tool_definitions()).unwrap()
    );
    assert!(tooling["tools"].as_array().unwrap().len() > 5);
    assert!(tooling["capabilityStamp"]["generation"].is_u64());
    assert!(tooling["capabilityStamp"]["digest"]
        .as_str()
        .is_some_and(|digest| digest.starts_with("sha256:")));
    for retired_duplicate in ["models", "modes", "commands"] {
        assert!(tooling.get(retired_duplicate).is_none());
    }

    fixture.source.send("question-3", None).await.unwrap();
    let error = ext(
        &fixture.host,
        HostMethod::SessionTranscriptPage.as_str(),
        page_params(&fixture, 2, cursor),
    )
    .await
    .unwrap_err();
    assert!(error
        .data
        .and_then(|data| data.as_str().map(str::to_string))
        .is_some_and(|data| data.contains("source changed since cursor")));
}

#[tokio::test]
async fn prefix_fork_preserves_source_and_returns_only_the_verified_child_prefix() {
    let policy = crate::engineering::named_policy("engineering-v1").unwrap();
    let fixture = wire_fixture_with(Some(policy.clone()), None).await;
    let page = ext(
        &fixture.host,
        HostMethod::SessionTranscriptPage.as_str(),
        page_params(&fixture, 50, Value::Null),
    )
    .await
    .unwrap();
    let boundary = page["page"]["entries"][1]["entry_id"].as_str().unwrap();
    assert_eq!(page["page"]["entries"][1]["kind"], "assistant");
    let fork = ext(
        &fixture.host,
        HostMethod::SessionPrefixFork.as_str(),
        fork_params(&fixture, "wire-child", &page, boundary),
    )
    .await
    .unwrap();
    assert_eq!(fork["schema"], PREFIX_FORK_SCHEMA);
    assert_eq!(fork["childId"], "wire-child");
    assert_eq!(
        fork["lineage"]["sourceSessionId"],
        json!(fixture.session_id)
    );
    assert_eq!(fork["lineage"]["childSessionId"], "wire-child");
    assert_eq!(fork["lineage"]["boundaryEntryId"], boundary);
    assert_eq!(fork["sourceCut"], page["page"]["source_cut"]);
    let sessions = fixture.host.sessions.lock().await;
    let child = &sessions["wire-child"];
    assert!(child.host.work_policy.is_none());
    assert_eq!(child.session.work_policy().as_ref(), Some(&policy));
    drop(sessions);
    assert!(
        fork["prefixCut"]["seq"].as_u64().unwrap() < fork["sourceCut"]["seq"].as_u64().unwrap()
    );

    let source_after = fixture
        .source
        .transcript_page(aster_core::store::TranscriptPageRequest {
            cursor: None,
            limit: 50,
        })
        .unwrap();
    assert_eq!(
        serde_json::to_value(source_after.source_cut).unwrap(),
        page["page"]["source_cut"]
    );
    assert_eq!(source_after.entries.len(), 6);
    let child_page = ext(
        &fixture.host,
        HostMethod::SessionTranscriptPage.as_str(),
        json!({
            "schema": TRANSCRIPT_PAGE_SCHEMA,
            "sessionId": "wire-child",
            "operationId": "child-page",
            "cwd": fixture.root.path(),
            "limit": 50,
            "cursor": null,
        }),
    )
    .await
    .unwrap();
    let child_entries = child_page["page"]["entries"].as_array().unwrap();
    assert_eq!(child_entries.len(), 2);
    assert_eq!(child_entries[0]["payload"]["text"], "question-1");
    assert_eq!(child_entries[1]["kind"], "assistant");
    assert_eq!(child_entries[1]["payload"]["text"], "answer-1");
}

#[tokio::test]
async fn prefix_fork_child_load_replaces_the_registered_owner_and_preserves_history() {
    let fixture = wire_fixture().await;
    let page = ext(
        &fixture.host,
        HostMethod::SessionTranscriptPage.as_str(),
        page_params(&fixture, 50, Value::Null),
    )
    .await
    .unwrap();
    let boundary = page["page"]["entries"].as_array().unwrap().last().unwrap()["entry_id"]
        .as_str()
        .unwrap();
    ext(
        &fixture.host,
        HostMethod::SessionPrefixFork.as_str(),
        fork_params(&fixture, "reload-child", &page, boundary),
    )
    .await
    .unwrap();
    let (child, model, queue) = {
        let sessions = fixture.host.sessions.lock().await;
        let live = &sessions["reload-child"];
        (
            Arc::clone(&live.session),
            live.model_id.clone(),
            Arc::clone(&live.turn_queue),
        )
    };
    let before = child.transcript_page(Default::default()).unwrap();
    *fixture.host.model_id.lock().await = "missing/unrelated-selection".into();
    let permit = queue.acquire_owned().await.unwrap();
    let mut load = Box::pin(fixture.host.load_session(acp::LoadSessionRequest::new(
        "reload-child",
        fixture.root.path(),
    )));
    assert!(
        tokio::time::timeout(std::time::Duration::from_millis(50), &mut load)
            .await
            .is_err()
    );
    drop(permit);
    let loaded = tokio::time::timeout(std::time::Duration::from_secs(10), load)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(loaded.models.unwrap().current_model_id.0.as_ref(), model);
    let sessions = fixture.host.sessions.lock().await;
    let live = &sessions["reload-child"];
    assert!(!Arc::ptr_eq(&live.session, &child));
    assert!(Arc::ptr_eq(&live.turn_queue, &queue));
    assert_eq!(
        live.session.transcript_page(Default::default()).unwrap(),
        before
    );
    assert_eq!(
        fixture
            .source
            .transcript_page(Default::default())
            .unwrap()
            .source_cut,
        serde_json::from_value(page["page"]["source_cut"].clone()).unwrap()
    );
}

#[derive(Debug, Default)]
struct ReplacementCloseBarrier {
    entered: Notify,
    release: Notify,
}

#[async_trait::async_trait]
impl aster_core::hooks::HookExecutor for ReplacementCloseBarrier {
    async fn fire(&self, event: &aster_core::hooks::HookEvent) -> aster_core::hooks::HookResult {
        if matches!(event, aster_core::hooks::HookEvent::SessionEnd(_)) {
            self.entered.notify_one();
            self.release.notified().await;
        }
        aster_core::hooks::HookResult::continue_()
    }
}

#[tokio::test]
async fn live_replacement_keeps_siblings_responsive_and_rejects_conflicting_mutation() {
    use std::time::Duration;

    for reload in [true, false] {
        let barrier = Arc::new(ReplacementCloseBarrier::default());
        let fixture = Box::pin(wire_fixture_with(None, Some(barrier.clone()))).await;
        let sibling = fixture
            .host
            .new_session(acp::NewSessionRequest::new(fixture.root.path()))
            .await
            .unwrap()
            .session_id;
        let model = fixture.host.sessions.lock().await[&fixture.session_id]
            .model_id
            .clone();
        let mut replacement = std::pin::pin!(async {
            if reload {
                fixture
                    .host
                    .load_session(acp::LoadSessionRequest::new(
                        fixture.session_id.clone(),
                        fixture.root.path(),
                    ))
                    .await?;
            } else {
                fixture
                    .host
                    .set_session_model(acp::SetSessionModelRequest::new(
                        fixture.session_id.clone(),
                        model,
                    ))
                    .await?;
            }
            Ok::<_, acp::Error>(())
        });
        tokio::select! {
            entered = tokio::time::timeout(Duration::from_secs(5), barrier.entered.notified()) => {
                entered.expect("the original close must enter the hook");
            }
            result = &mut replacement => panic!("replacement returned before old close: {result:?}"),
        }

        let mode = || acp::SetSessionModeRequest::new(fixture.session_id.clone(), "plan");
        let controls = tokio::time::timeout(Duration::from_secs(2), async {
            let info = ext(
                &fixture.host,
                HostMethod::SessionInfo.as_str(),
                json!({"sessionId": sibling.0.as_ref()}),
            )
            .await;
            let mode_result = fixture.host.set_session_mode(mode()).await;
            let delete = ext(
                &fixture.host,
                HostMethod::SessionDelete.as_str(),
                json!({"sessionId": fixture.session_id}),
            )
            .await;
            (info, mode_result, delete)
        })
        .await;
        barrier.release.notify_one();
        tokio::time::timeout(Duration::from_secs(5), replacement)
            .await
            .unwrap()
            .unwrap();
        let (info, mode_result, delete) = controls.expect("sibling info must not wait for close");
        assert!(info.is_ok(), "{info:?}");
        for error in [mode_result.unwrap_err(), delete.unwrap_err()] {
            assert_eq!(
                error.data,
                Some(json!("session replacement is in progress"))
            );
        }
        fixture.host.set_session_mode(mode()).await.unwrap();
    }
}

#[tokio::test]
async fn prefix_fork_leaves_active_source_admission_to_core_and_refuses() {
    let fixture = wire_fixture().await;
    let page = ext(
        &fixture.host,
        HostMethod::SessionTranscriptPage.as_str(),
        page_params(&fixture, 50, Value::Null),
    )
    .await
    .unwrap();
    let boundary = page["page"]["entries"][1]["entry_id"].as_str().unwrap();
    fixture.model.block_third.store(true, Ordering::SeqCst);
    let stream = fixture
        .source
        .stream_with_run("question-3", None)
        .await
        .unwrap();
    let mut events = stream.events;
    let running = stream.worker;
    tokio::time::timeout(
        std::time::Duration::from_secs(10),
        fixture.model.started.notified(),
    )
    .await
    .expect("the third Core run reached the blocking model");
    let attempted = tokio::time::timeout(
        std::time::Duration::from_secs(10),
        ext(
            &fixture.host,
            HostMethod::SessionPrefixFork.as_str(),
            fork_params(&fixture, "active-child", &page, boundary),
        ),
    )
    .await;
    fixture.model.release.send(()).unwrap();
    let error = attempted
        .expect("prefix fork refused the active source before the deadline")
        .unwrap_err();
    assert!(error
        .data
        .and_then(|data| data.as_str().map(str::to_string))
        .is_some_and(|data| data.contains("source has unfinished execution")));
    assert!(!fixture
        .host
        .sessions
        .lock()
        .await
        .contains_key("active-child"));
    while events.recv().await.is_some() {}
    running.await.unwrap();
    assert_eq!(
        fixture
            .source
            .transcript_page(aster_core::store::TranscriptPageRequest {
                cursor: None,
                limit: 50,
            })
            .unwrap()
            .entries
            .last()
            .unwrap()
            .kind,
        TranscriptEntryKind::TurnComplete
    );
}

#[tokio::test]
async fn background_task_snapshot_and_stop_use_owner_lifecycle() {
    let fixture = wire_fixture().await;
    let tracker = fixture.source.subagent_tracker();
    for event in [
        AgentEvent::SubagentStart {
            task_id: "background-1".to_string(),
            session_id: "background-1".to_string(),
            parent_session_id: fixture.session_id.clone(),
            agent: "local_bash".to_string(),
            description: "Watch build".to_string(),
            started_ms: 100,
        },
        AgentEvent::SubagentProgress {
            task_id: "background-1".to_string(),
            session_id: "background-1".to_string(),
            status: "started".to_string(),
            metadata: json!({"command":"sleep 30","disposition":"in_progress"}),
        },
        AgentEvent::SubagentStart {
            task_id: "background-2".to_string(),
            session_id: "background-2".to_string(),
            parent_session_id: fixture.session_id.clone(),
            agent: "local_bash".to_string(),
            description: "Failing command".to_string(),
            started_ms: 200,
        },
        AgentEvent::SubagentProgress {
            task_id: "background-2".to_string(),
            session_id: "background-2".to_string(),
            status: "finished".to_string(),
            metadata: json!({"command":"exit 7","disposition":"failed","exitCode":7}),
        },
        AgentEvent::SubagentEnd {
            task_id: "background-2".to_string(),
            session_id: "background-2".to_string(),
            agent: "local_bash".to_string(),
            output: "exit status 7".to_string(),
            success: false,
            finished_ms: 400,
        },
    ] {
        tracker.record_event(&event).await;
    }
    let cancellation = tokio_util::sync::CancellationToken::new();
    tracker
        .register_canceller("background-1", cancellation.clone())
        .await;

    let snapshot = ext(
        &fixture.host,
        HostMethod::SessionBackgroundTasks.as_str(),
        json!({"schema":BACKGROUND_TASKS_SCHEMA,"sessionId":fixture.session_id}),
    )
    .await
    .unwrap();
    let shell_tasks: Vec<_> = snapshot["tasks"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|task| task["type"] == "local_bash")
        .collect();
    assert_eq!(shell_tasks.len(), 2);
    assert_eq!(snapshot["tasks"][0]["status"], "in_progress");
    assert_eq!(snapshot["tasks"][0]["command"], "sleep 30");
    assert_eq!(snapshot["tasks"][0]["startedAt"], 100);
    assert_eq!(snapshot["tasks"][1]["status"], "error");
    assert_eq!(snapshot["tasks"][1]["exitCode"], 7);
    assert_eq!(snapshot["tasks"][1]["completedAt"], 400);
    assert_eq!(snapshot["tasks"][1]["durationMs"], 200);

    let stopped = ext(
        &fixture.host,
        HostMethod::SessionBackgroundTaskStop.as_str(),
        json!({"schema":BACKGROUND_TASKS_SCHEMA,"sessionId":fixture.session_id,"taskId":"background-1"}),
    )
    .await
    .unwrap();
    assert_eq!(stopped, Value::Bool(true));
    assert!(cancellation.is_cancelled());
    let after = ext(
        &fixture.host,
        HostMethod::SessionBackgroundTasks.as_str(),
        json!({"schema":BACKGROUND_TASKS_SCHEMA,"sessionId":fixture.session_id}),
    )
    .await
    .unwrap();
    assert_eq!(after["tasks"][0]["status"], "stopped");

    let missing = ext(
        &fixture.host,
        HostMethod::SessionBackgroundTaskStop.as_str(),
        json!({"schema":BACKGROUND_TASKS_SCHEMA,"sessionId":fixture.session_id,"taskId":"missing"}),
    )
    .await
    .unwrap();
    assert_eq!(missing, Value::Bool(false));
    assert!(ext(
        &fixture.host,
        HostMethod::SessionBackgroundTaskStop.as_str(),
        json!({"schema":BACKGROUND_TASKS_SCHEMA,"sessionId":"other","taskId":"background-1"}),
    )
    .await
    .is_err());
}

#[test]
fn memory_extraction_snapshots_keep_terminal_outcomes_and_scope_private() {
    use aster_core::memory::{MemoryExtractionStatus as Status, MemoryExtractionTask};
    for (state, expected) in [
        (Status::Pending, "pending"),
        (Status::Running, "in_progress"),
        (Status::Completed, "completed"),
        (Status::Failed, "error"),
        (Status::Cancelled, "stopped"),
    ] {
        let value = memory_task_snapshot(MemoryExtractionTask {
            id: "original-ticket".into(),
            session_id: "private-core-session".into(),
            status: state,
            created_ms: 100,
            updated_ms: 300,
            completed_ms: Some(300),
            summary: Some("no_items".into()),
        });
        assert_eq!(value["id"], "original-ticket");
        assert_eq!(value["type"], "memory_extraction");
        assert_eq!(value["status"], expected);
        assert_eq!(value["durationMs"], 200);
        assert_eq!(value["summary"], "no_items");
        assert_eq!(value["error"].is_string(), expected == "error");
        assert!(!value.to_string().contains("private-core-session"));
    }
}

#[tokio::test]
async fn session_cancel_honors_the_subagent_scope() {
    let fixture = wire_fixture().await;
    let tracker = fixture.source.subagent_tracker();
    let token = tokio_util::sync::CancellationToken::new();
    tracker
        .record_event(&AgentEvent::SubagentStart {
            task_id: "scoped-child".into(),
            session_id: "scoped-child".into(),
            parent_session_id: fixture.session_id.clone(),
            agent: "general".into(),
            description: "Cancellation scope".into(),
            started_ms: 1,
        })
        .await;
    tracker
        .register_canceller("scoped-child", token.clone())
        .await;
    fixture
        .host
        .cancel(acp::CancelNotification::new(acp::SessionId::new("other")))
        .await
        .unwrap();
    assert!(!token.is_cancelled());
    fixture
        .host
        .cancel(
            acp::CancelNotification::new(acp::SessionId::new(fixture.session_id.clone())).meta(
                json!({"cancelSubagents": false})
                    .as_object()
                    .unwrap()
                    .clone(),
            ),
        )
        .await
        .unwrap();
    assert!(!token.is_cancelled());
    fixture
        .host
        .cancel(
            acp::CancelNotification::new(acp::SessionId::new(fixture.session_id.clone())).meta(
                json!({"cancelSubagents": true})
                    .as_object()
                    .unwrap()
                    .clone(),
            ),
        )
        .await
        .unwrap();
    assert!(token.is_cancelled());
    assert!(
        tracker
            .get("scoped-child")
            .await
            .unwrap()
            .finished_ms
            .is_none(),
        "a cancellation request must not claim the worker has finished"
    );
}

#[tokio::test]
async fn pager_subagent_cancel_is_session_scoped_and_reports_observed_outcomes() {
    let fixture = wire_fixture().await;
    let calls_before = fixture.model.calls.load(Ordering::SeqCst);
    let tracker = fixture.source.subagent_tracker();
    let token = tokio_util::sync::CancellationToken::new();
    tracker
        .record_event(&AgentEvent::SubagentStart {
            task_id: "child-stop".into(),
            session_id: "child-stop".into(),
            parent_session_id: fixture.session_id.clone(),
            agent: "general".into(),
            description: "Stop child".into(),
            started_ms: 1,
        })
        .await;
    tracker
        .register_canceller("child-stop", token.clone())
        .await;
    let method = HostMethod::SubagentCancel.as_str();
    assert!(ext(
        &fixture.host,
        method,
        json!({"sessionId":"foreign","subagentId":"child-stop"})
    )
    .await
    .is_err());
    assert!(!token.is_cancelled());
    let result = ext(
        &fixture.host,
        method,
        json!({"sessionId":fixture.session_id,"subagentId":"child-stop"}),
    )
    .await
    .unwrap();
    assert_eq!(result["result"]["outcome"]["kind"], "cancelled");
    assert_eq!(result["result"]["cancelled"], true);
    assert!(token.is_cancelled());
    let again = ext(
        &fixture.host,
        method,
        json!({"sessionId":fixture.session_id,"subagentId":"child-stop"}),
    )
    .await
    .unwrap();
    assert_eq!(
        again["result"]["outcome"],
        json!({"kind":"already_finished","status":"cancelled"})
    );
    let missing = ext(
        &fixture.host,
        method,
        json!({"sessionId":fixture.session_id,"subagentId":"unknown"}),
    )
    .await
    .unwrap();
    assert_eq!(missing["result"]["outcome"]["kind"], "not_found");
    tracker
        .record_event(&AgentEvent::SubagentStart {
            task_id: "orphan".into(),
            session_id: "orphan".into(),
            parent_session_id: fixture.session_id.clone(),
            agent: "general".into(),
            description: "Orphan".into(),
            started_ms: 2,
        })
        .await;
    assert!(ext(
        &fixture.host,
        method,
        json!({"sessionId":fixture.session_id,"subagentId":"orphan"})
    )
    .await
    .is_err());
    assert_eq!(fixture.model.calls.load(Ordering::SeqCst), calls_before);
}

#[tokio::test]
async fn text_only_model_refuses_images_before_a_model_or_run_is_admitted() {
    let mut fixture = wire_fixture().await;
    let calls_before = fixture.model.calls.load(Ordering::SeqCst);
    let id = fixture.host.sessions.lock().await[&fixture.session_id]
        .model_id
        .clone();
    let mut configured = false;
    for provider in &mut fixture.host.launch.config.providers {
        for model in &mut provider.models {
            if format!("{}/{}", provider.name, model.id) == id {
                model.modalities.input = vec!["text".into()];
                configured = true;
            }
        }
    }
    assert!(configured);
    let error = fixture
        .host
        .prompt(acp::PromptRequest::new(
            acp::SessionId::new(fixture.session_id.clone()),
            vec![acp::ContentBlock::Image(acp::ImageContent::new(
                "AQID",
                "image/png",
            ))],
        ))
        .await
        .unwrap_err();
    assert!(error
        .data
        .unwrap()
        .to_string()
        .contains("does not support image input"));
    assert_eq!(fixture.model.calls.load(Ordering::SeqCst), calls_before);
}

#[tokio::test]
async fn session_recover_run_and_reconcile_effects_host_methods() {
    let fixture = wire_fixture().await;
    // Unknown session fails closed.
    assert!(ext(
        &fixture.host,
        "aster/session/recover_run/v1",
        json!({"sessionId": "missing-session"}),
    )
    .await
    .is_err());
    assert!(ext(
        &fixture.host,
        "aster/session/reconcile_effects/v1",
        json!({"sessionId": "missing-session", "recoverRun": true}),
    )
    .await
    .is_err());

    // Idle clean session reports recovered=true (no active run) and alreadyClear=true.
    let recover = ext(
        &fixture.host,
        "aster/session/recover_run/v1",
        json!({"sessionId": fixture.session_id}),
    )
    .await
    .unwrap();
    assert_eq!(recover["schema"], SESSION_RECOVER_RUN_SCHEMA);
    assert_eq!(recover["sessionId"], fixture.session_id);
    assert_eq!(recover["recovered"], true);

    let reconcile = ext(
        &fixture.host,
        "aster/session/reconcile_effects/v1",
        json!({"sessionId": fixture.session_id, "recoverRun": true}),
    )
    .await
    .unwrap();
    assert_eq!(reconcile["schema"], SESSION_RECONCILE_EFFECTS_SCHEMA);
    assert_eq!(reconcile["sessionId"], fixture.session_id);
    assert_eq!(reconcile["recoveredRun"], false);
    assert_eq!(reconcile["alreadyClear"], true);
    assert_eq!(reconcile["reconciledObligations"], json!([]));
    fixture.source.close().await;
}

#[tokio::test]
async fn confirmation_timeout_host_method_updates_acp_and_core_policy_and_emits_expiry_update() {
    use tokio::io::AsyncBufReadExt;
    use tokio_util::compat::{TokioAsyncReadCompatExt, TokioAsyncWriteCompatExt};

    let local = tokio::task::LocalSet::new();
    local
        .run_until(async {
            let root = tempfile::tempdir().unwrap();
            let mut launch = test_launch(Some(root.path().join("sessions")));
            launch.workspace = root.path().to_path_buf();
            let host = AsterCodeAgent::new(launch);

            // 0. Invalid _meta["aster/confirmationTimeoutSecs"] on session/new fails closed.
            assert!(host
                .new_session(
                    acp::NewSessionRequest::new(root.path()).meta(
                        json!({"aster/confirmationTimeoutSecs": -1})
                            .as_object()
                            .unwrap()
                            .clone(),
                    ),
                )
                .await
                .is_err());

            // 1. session/new with _meta["aster/confirmationTimeoutSecs"] = 3600 initializes
            //    BOTH ACP session timeout and Core ConfirmationPolicy to 1 hour.
            let opened = host
                .new_session(
                    acp::NewSessionRequest::new(root.path()).meta(
                        json!({
                            "asterEngineering": {"policy": "none"},
                            "aster/confirmationTimeoutSecs": 3600
                        })
                        .as_object()
                        .unwrap()
                        .clone(),
                    ),
                )
                .await
                .unwrap();
            let session_id = opened.session_id;
            let session_key = session_id.0.to_string();
            let core_session = {
                let sessions = host.sessions.lock().await;
                Arc::clone(&sessions.get(&session_key).unwrap().session)
            };
            assert_eq!(
                host.session_confirmation_timeout(&session_id).await,
                permission_ask::ConfirmationTimeout::Seconds(3600)
            );
            assert_eq!(
                core_session
                    .confirmation_policy()
                    .await
                    .expect("real host session confirmation policy")
                    .default_timeout_ms,
                3_600_000
            );

            // 2. Fail closed on missing/invalid parameters and unknown session.
            for bad in [
                json!({"sessionId": "missing-session", "timeoutSecs": 3600}),
                json!({"sessionId": session_key}),
                json!({"sessionId": session_key, "timeoutSecs": -5}),
                json!({"sessionId": session_key, "timeoutSecs": "4h"}),
                json!({"sessionId": session_key, "timeoutSecs": 1.5}),
            ] {
                assert!(
                    ext(&host, "aster/session/confirmation_timeout", bad.clone())
                        .await
                        .is_err(),
                    "must reject invalid payload {bad}"
                );
            }

            // 3. Extend timeout to 4 hours (14400s) and verify Core policy stays in sync.
            let four_hours = ext(
                &host,
                "aster/session/confirmation_timeout",
                json!({"sessionId": session_key, "timeoutSecs": 14_400}),
            )
            .await
            .unwrap();
            assert_eq!(four_hours["result"]["timeoutSecs"], 14_400);
            assert_eq!(four_hours["result"]["neverExpires"], false);
            assert_eq!(
                host.session_confirmation_timeout(&session_id).await,
                permission_ask::ConfirmationTimeout::Seconds(14_400)
            );
            assert_eq!(
                core_session
                    .confirmation_policy()
                    .await
                    .expect("core confirmation policy")
                    .default_timeout_ms,
                14_400_000
            );

            // 4. Posture change must preserve the configured confirmation timeout.
            ext(
                &host,
                "aster/permission_posture",
                json!({"sessionId": session_key, "posture": "auto"}),
            )
            .await
            .unwrap();
            assert_eq!(
                host.session_confirmation_timeout(&session_id).await,
                permission_ask::ConfirmationTimeout::Seconds(14_400)
            );

            // 5. Disable timeout ("never expire") via 0; Core receives u64::MAX sentinel.
            let never = ext(
                &host,
                "aster/session/confirmation_timeout",
                json!({"sessionId": session_key, "timeoutSecs": 0}),
            )
            .await
            .unwrap();
            assert_eq!(never["result"]["timeoutSecs"], Value::Null);
            assert_eq!(never["result"]["neverExpires"], true);
            assert_eq!(
                core_session
                    .confirmation_policy()
                    .await
                    .expect("core confirmation policy")
                    .default_timeout_ms,
                aster_core::ask_user::NO_INTERACTIVE_WAIT_TIMEOUT_MS
            );

            // 6. Shorten to 1 second over a live JSON-RPC client that never answers:
            //    request_permission carries authoritative timeout metadata, and expiry
            //    emits ToolCallUpdate(Failed) with _meta["aster/confirmationTimedOut"].
            let short = ext(
                &host,
                "aster/session/confirmation_timeout",
                json!({"sessionId": session_key, "timeoutSecs": 1}),
            )
            .await
            .unwrap();
            assert_eq!(short["result"]["timeoutSecs"], 1);
            assert_eq!(short["result"]["neverExpires"], false);

            let (client_end, agent_end) = tokio::io::duplex(64 * 1024);
            let (agent_read, agent_write) = tokio::io::split(agent_end);
            let dummy_handler = AsterCodeAgent::new(tests::test_launch(None));
            let (conn, io) = acp::AgentSideConnection::new(
                dummy_handler,
                agent_write.compat_write(),
                agent_read.compat(),
                |fut| {
                    tokio::task::spawn_local(fut);
                },
            );
            let io_task = tokio::task::spawn_local(io);
            host.set_client(std::rc::Rc::new(conn));

            let frames_task = tokio::task::spawn_local(async move {
                let (client_read, _client_write) = tokio::io::split(client_end);
                let mut reader = tokio::io::BufReader::new(client_read);
                let mut frames = Vec::new();
                for _ in 0..2 {
                    let mut line = String::new();
                    let read = tokio::time::timeout(
                        std::time::Duration::from_secs(4),
                        reader.read_line(&mut line),
                    )
                    .await
                    .expect("wire frame arrives")
                    .expect("read line");
                    assert!(read > 0);
                    frames.push(serde_json::from_str::<Value>(line.trim()).expect("json frame"));
                }
                frames
            });

            let answer = host
                .request_tool_permission(
                    &session_id,
                    "call-timeout-e2e",
                    "bash",
                    &json!({"command": "echo hi"}),
                    core_session.workspace(),
                )
                .await;
            assert_eq!(answer, permission_ask::ToolPermissionAnswer::TimedOut);

            let frames = frames_task.await.unwrap();
            let ask_frame = frames
                .iter()
                .find(|frame| frame["method"] == "session/request_permission")
                .expect("request_permission frame");
            assert_eq!(
                ask_frame["params"]["_meta"]["aster/confirmationTimeout"],
                json!({"timeoutSecs": 1, "neverExpires": false})
            );
            let timeout_update = frames
                .iter()
                .find(|frame| {
                    frame["method"] == "session/update"
                        && frame["params"]["_meta"]["aster/confirmationTimedOut"].is_object()
                })
                .expect("confirmationTimedOut ToolCallUpdate notification");
            assert_eq!(timeout_update["params"]["update"]["status"], "failed");
            assert_eq!(
                timeout_update["params"]["_meta"]["aster/confirmationTimedOut"]["toolCallId"],
                "call-timeout-e2e"
            );
            assert_eq!(
                timeout_update["params"]["_meta"]["aster/confirmationTimedOut"]["timeoutSecs"],
                1
            );
            assert_eq!(
                timeout_update["params"]["_meta"]["aster/confirmationTimedOut"]["reason"],
                "permission_timeout"
            );

            io_task.abort();
            let _ = io_task.await;
            core_session.close().await;
        })
        .await;
}
