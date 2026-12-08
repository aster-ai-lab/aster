use super::*;
use crate::agent_api::tests::test_config;
use crate::store::{MemorySessionStore, SessionStore};
use aster_effect::NewFact;
use std::sync::atomic::{AtomicUsize, Ordering};

#[derive(Default)]
struct CountingClient {
    calls: AtomicUsize,
}

#[async_trait::async_trait]
impl LlmClient for CountingClient {
    async fn complete(
        &self,
        _messages: &[Message],
        _system: Option<&str>,
        _tools: &[crate::llm::ToolDefinition],
    ) -> anyhow::Result<crate::llm::LlmResponse> {
        self.calls.fetch_add(1, Ordering::SeqCst);
        Ok(crate::llm::LlmResponse {
            message: Message::assistant("unexpected model call"),
            usage: Default::default(),
            stop_reason: None,
            token_logprobs: Vec::new(),
            meta: None,
        })
    }

    async fn complete_streaming(
        &self,
        _messages: &[Message],
        _system: Option<&str>,
        _tools: &[crate::llm::ToolDefinition],
        _cancel_token: tokio_util::sync::CancellationToken,
    ) -> anyhow::Result<mpsc::Receiver<crate::llm::StreamEvent>> {
        anyhow::bail!("unused")
    }
}

struct Fixture {
    root: tempfile::TempDir,
    agent: Agent,
    session: AgentSession,
    store: Arc<MemorySessionStore>,
    client: Arc<CountingClient>,
}

fn options(
    id: &str,
    store: Arc<MemorySessionStore>,
    client: Arc<CountingClient>,
) -> SessionOptions {
    SessionOptions::new()
        .with_session_id(id)
        .with_session_store(store)
        .with_llm_client(client)
        .with_planning_mode(crate::PlanningMode::Disabled)
        .with_auto_delegation_enabled(false)
        .with_manual_delegation_enabled(false)
        .with_continuation(false)
}

async fn fixture(id: &str) -> Fixture {
    let root = tempfile::tempdir().unwrap();
    let agent = Agent::from_config(test_config()).await.unwrap();
    let store = Arc::new(MemorySessionStore::new());
    let client = Arc::new(CountingClient::default());
    let session = agent
        .session_async(
            root.path().display().to_string(),
            Some(options(id, store.clone(), client.clone())),
        )
        .await
        .unwrap();
    Fixture {
        root,
        agent,
        session,
        store,
        client,
    }
}

fn log(fixture: &Fixture) -> aster_effect::FileLog {
    aster_effect::FileLog::open(crate::session_folder::effect_log_dir(
        fixture.root.path(),
        fixture.session.session_id(),
    ))
    .unwrap()
}

fn append(fixture: &Fixture, kind: &str, key: &str, payload: serde_json::Value) {
    log(fixture)
        .append(
            &crate::fact_control::thread_for_session(fixture.session.session_id()),
            &[NewFact {
                kind: kind.into(),
                key: key.into(),
                payload,
            }],
            None,
        )
        .unwrap();
}

#[tokio::test]
async fn prompt_count_reuses_the_session_writer_and_refuses_a_foreign_writer() {
    let fixture = fixture("prompt-count-writer").await;
    append(
        &fixture,
        "user.message",
        "first",
        serde_json::json!({"text":"first"}),
    );
    append(
        &fixture,
        "model.turn",
        "reply",
        serde_json::json!({"kind":"text","text":"reply"}),
    );
    append(
        &fixture,
        "question.answered",
        "answer",
        serde_json::json!({"text":"answer"}),
    );
    append(
        &fixture,
        "compaction.done",
        "compact",
        serde_json::json!({"summary":"earlier context","kept":[]}),
    );
    append(
        &fixture,
        "user.message",
        "second",
        serde_json::json!({"text":"second"}),
    );
    assert_eq!(fixture.session.user_prompt_count().unwrap(), 2);
    let owned = fixture
        .session
        .run_admission
        .fact_log_slot()
        .lock()
        .unwrap()
        .clone()
        .unwrap();
    let writer = owned.try_writer_fence().unwrap();
    assert_eq!(fixture.session.user_prompt_count().unwrap(), 2);
    drop(writer);
    let foreign = log(&fixture);
    let foreign_writer = foreign.try_writer_fence().unwrap();
    let error = fixture.session.user_prompt_count().unwrap_err();
    assert!(
        error
            .to_string()
            .contains("fact log is busy in another instance"),
        "{error}"
    );
    drop((foreign_writer, foreign));
    assert_eq!(fixture.session.user_prompt_count().unwrap(), 2);
    assert_eq!(fixture.client.calls.load(Ordering::SeqCst), 0);
    fixture.session.close().await;
    fixture.agent.close().await;
}

fn append_complete(fixture: &Fixture, key: &str) {
    let log = log(fixture);
    let thread = crate::fact_control::thread_for_session(fixture.session.session_id());
    let cut = aster_effect::cut_log(&log.read(&thread).unwrap());
    log.append(
        &thread,
        &[NewFact {
            kind: "turn.complete".into(),
            key: key.into(),
            payload: serde_json::json!({
                "terminal": "narrative",
                "effect_digest": null,
                "forced_stop": null,
                "receipt_keys": [],
                "background_receipt_keys": [],
                "log_cut": {"seq": cut.seq, "digest": cut.digest},
            }),
        }],
        None,
    )
    .unwrap();
}

fn append_text_turn(fixture: &Fixture, turn: usize) {
    append(
        fixture,
        "user.message",
        &format!("user-{turn}"),
        serde_json::json!({"text": format!("question-{turn}")}),
    );
    append(
        fixture,
        "model.turn",
        &format!("model-{turn}"),
        serde_json::json!({"kind":"text", "text": format!("answer-{turn}")}),
    );
    append_complete(fixture, &format!("complete-{turn}"));
}

async fn two_turn_fixture(id: &str) -> Fixture {
    let fixture = fixture(id).await;
    append_text_turn(&fixture, 1);
    append_text_turn(&fixture, 2);
    fixture.session.save().await.unwrap();
    fixture
}

fn page(fixture: &Fixture) -> TranscriptPage {
    fixture
        .session
        .transcript_page(TranscriptPageRequest {
            cursor: None,
            limit: 50,
        })
        .unwrap()
}

fn source_cut(fixture: &Fixture) -> TranscriptSourceCut {
    let facts = crate::fact_control::read_workspace_facts(
        fixture.root.path(),
        &crate::fact_control::thread_for_session(fixture.session.id()),
    )
    .unwrap();
    TranscriptSourceCut::from(aster_effect::cut_log(&facts))
}

fn fork_request(fixture: &Fixture, boundary_entry_id: String, target: &str) -> PrefixForkRequest {
    PrefixForkRequest {
        boundary_entry_id,
        expected_cut: source_cut(fixture),
        target_session_id: target.into(),
        expected_workspace: fixture.root.path().to_path_buf(),
    }
}

async fn close(fixture: Fixture) {
    fixture.session.close().await;
    fixture.agent.close().await;
}

#[tokio::test]
async fn transcript_ids_sequences_and_cursors_are_stable_and_strict() {
    let fixture = two_turn_fixture("transcript-pages").await;
    let first = fixture
        .session
        .transcript_page(TranscriptPageRequest {
            cursor: None,
            limit: 2,
        })
        .unwrap();
    assert_eq!(first.entries.len(), 2);
    assert_eq!(first.entries[0].fact_seq, 1);
    assert_eq!(first.entries[1].fact_seq, 2);
    let ids = first
        .entries
        .iter()
        .map(|entry| entry.entry_id.clone())
        .collect::<Vec<_>>();
    let reread = fixture
        .session
        .transcript_page(TranscriptPageRequest {
            cursor: None,
            limit: 2,
        })
        .unwrap();
    assert_eq!(
        reread
            .entries
            .iter()
            .map(|entry| entry.entry_id.clone())
            .collect::<Vec<_>>(),
        ids
    );
    let second = fixture
        .session
        .transcript_page(TranscriptPageRequest {
            cursor: first.next_cursor.clone(),
            limit: 2,
        })
        .unwrap();
    assert_eq!(second.entries[0].kind, TranscriptEntryKind::TurnComplete);
    assert_eq!(second.entries[1].kind, TranscriptEntryKind::User);
    let third = fixture
        .session
        .transcript_page(TranscriptPageRequest {
            cursor: second.next_cursor,
            limit: 2,
        })
        .unwrap();
    assert_eq!(third.entries.len(), 2);
    assert!(third.next_cursor.is_none());

    let mut foreign = first.next_cursor.clone().unwrap();
    foreign.session_id = "other-session".into();
    let error = fixture
        .session
        .transcript_page(TranscriptPageRequest {
            cursor: Some(foreign),
            limit: 2,
        })
        .unwrap_err();
    assert!(error.to_string().contains("cursor/session mismatch"));
    append(
        &fixture,
        "user.message",
        "later-user",
        serde_json::json!({"text":"later"}),
    );
    let error = fixture
        .session
        .transcript_page(TranscriptPageRequest {
            cursor: first.next_cursor,
            limit: 2,
        })
        .unwrap_err();
    assert!(error.to_string().contains("source changed"));
    let plan = fixture.session.plan_projection().await.unwrap();
    assert!(plan.revision.is_none());
    assert!(!plan.digest.is_empty());
    close(fixture).await;
}

#[tokio::test]
async fn transcript_preserves_pre_compaction_history_and_aggregates_typed_tools() {
    let fixture = fixture("transcript-compaction-tools").await;
    append_text_turn(&fixture, 1);
    append(
        &fixture,
        "compaction.done",
        "compact-1",
        serde_json::json!({"summary":"older history summary", "kept":[]}),
    );
    append(
        &fixture,
        "user.message",
        "user-tool",
        serde_json::json!({"text":"run a tool"}),
    );
    append(
        &fixture,
        "model.turn",
        "model-tool",
        serde_json::json!({"kind":"tool", "call":{
            "id":"call-1", "name":"read", "args":{"path":"a.txt"},
            "needs_confirmation":false, "text":"reading", "reasoning":"check"
        }, "also":[]}),
    );
    append(
        &fixture,
        "confirmation.answered",
        "confirmation-1",
        serde_json::json!({"tool_call_id":"call-1", "approved":true}),
    );
    append(
        &fixture,
        "tool.prepared",
        "prepared-1",
        serde_json::json!({"prepared":{"opaque":"execution metadata"}}),
    );
    append(
        &fixture,
        "tool.result",
        "result-1",
        serde_json::json!({"toolCallId":"call-1", "ok":true, "output":"file text"}),
    );
    append_complete(&fixture, "complete-tool");
    let transcript = page(&fixture);
    assert_eq!(transcript.entries[0].kind, TranscriptEntryKind::User);
    assert!(transcript.entries.iter().any(|entry| matches!(
        &entry.payload,
        TranscriptEntryPayload::Compaction { summary, .. } if summary == "older history summary"
    )));
    let tool = transcript
        .entries
        .iter()
        .find(|entry| entry.kind == TranscriptEntryKind::Tool)
        .unwrap();
    let TranscriptEntryPayload::Tool {
        calls,
        results,
        complete,
    } = &tool.payload
    else {
        panic!("expected tool payload")
    };
    assert!(complete);
    assert_eq!(calls[0].name, "read");
    assert_eq!(results[0].output, "file text");
    assert!(tool.source_span.last_seq > tool.source_span.first_seq + 1);

    append(
        &fixture,
        "user.message",
        "rich-user",
        serde_json::json!({"text":"image", "images":[{"media_type":"image/png","data":"AA=="}]}),
    );
    assert!(page(&fixture).entries.iter().any(|entry| matches!(
        &entry.payload,
        TranscriptEntryPayload::LegacyHistory { source_kind, .. } if source_kind == "user.message"
    )));
    close(fixture).await;
}

#[tokio::test]
async fn transcript_refuses_unknown_corrupt_and_unreadable_sources() {
    let fixture = fixture("transcript-errors").await;
    append(&fixture, "tool.future", "future-1", serde_json::json!({}));
    assert!(fixture
        .session
        .transcript_page(TranscriptPageRequest::default())
        .unwrap_err()
        .to_string()
        .contains("unknown required fact kind"));
    let directory =
        crate::session_folder::effect_log_dir(fixture.root.path(), fixture.session.id());
    let file = directory.join(format!(
        "{}.jsonl",
        crate::fact_control::thread_for_session(fixture.session.id())
    ));
    std::fs::write(&file, "not-json\n").unwrap();
    assert!(fixture
        .session
        .transcript_page(TranscriptPageRequest::default())
        .is_err());
    std::fs::remove_dir_all(&directory).unwrap();
    *crate::error::write_or_recover(&fixture.session.history) = vec![Message::user("not empty")];
    let error = fixture
        .session
        .transcript_page(TranscriptPageRequest::default())
        .unwrap_err();
    assert!(error.to_string().contains("source is missing"));
    close(fixture).await;
}

#[tokio::test]
async fn yielded_turn_keeps_assistant_text_without_a_completion_boundary() {
    let fixture = fixture("yielded-transcript").await;
    append(
        &fixture,
        "user.message",
        "request",
        serde_json::json!({"text":"Start the background work"}),
    );
    append(
        &fixture,
        "model.turn",
        "reply",
        serde_json::json!({"kind":"text","text":"The child is still running"}),
    );
    append(
        &fixture,
        "turn.yielded",
        "yield",
        serde_json::json!({"pending_children":["child-1"],"run_id":"parent-run"}),
    );
    let before = source_cut(&fixture);
    let transcript = page(&fixture);
    assert_eq!(transcript.entries.len(), 2);
    assert!(matches!(
        &transcript.entries[1].payload,
        TranscriptEntryPayload::Assistant { text } if text == "The child is still running"
    ));
    assert!(!transcript
        .entries
        .iter()
        .any(|entry| entry.kind == TranscriptEntryKind::TurnComplete));
    assert_eq!(source_cut(&fixture), before);
    assert_eq!(fixture.client.calls.load(Ordering::SeqCst), 0);
    close(fixture).await;
}

#[tokio::test]
async fn transcript_rejects_corrupt_yield_without_model_repair() {
    let fixture = fixture("corrupt-yield").await;
    append(
        &fixture,
        "turn.yielded",
        "yield",
        serde_json::json!({"pending_children":[42],"run_id":null}),
    );
    assert!(matches!(
        fixture.session.transcript_page(Default::default()),
        Err(CodeError::Session(_))
    ));
    assert_eq!(fixture.client.calls.load(Ordering::SeqCst), 0);
    close(fixture).await;
}

#[tokio::test]
async fn prefix_fork_is_non_destructive_and_reopens_only_the_completed_prefix() {
    let fixture = two_turn_fixture("fork-source").await;
    let page = page(&fixture);
    let assistant = page
        .entries
        .iter()
        .find(|entry| entry.kind == TranscriptEntryKind::Assistant)
        .unwrap();
    let request = fork_request(&fixture, assistant.entry_id.clone(), "fork-child");
    let source_snapshot = SessionPersistenceContext::from_session(&fixture.session)
        .capture_snapshot()
        .await
        .unwrap();
    let source_facts = crate::fact_control::read_workspace_facts(
        fixture.root.path(),
        &crate::fact_control::thread_for_session(fixture.session.id()),
    )
    .unwrap();
    let selected = prepare_prefix_snapshot(&source_snapshot, &source_facts, &request).unwrap();
    assert_eq!(selected.boundary_cut.seq, 3);
    assert_eq!(
        selected.boundary_cut,
        TranscriptSourceCut::from(aster_effect::cut_log(&source_facts[..3]))
    );
    let before = crate::fact_control::read_workspace_facts(
        fixture.root.path(),
        &crate::fact_control::thread_for_session(fixture.session.id()),
    )
    .unwrap();
    let child = fixture
        .agent
        .fork_session_prefix_async(
            &fixture.session,
            request,
            options("fork-child", fixture.store.clone(), fixture.client.clone()),
        )
        .await
        .unwrap();
    assert_eq!(fixture.client.calls.load(Ordering::SeqCst), 0);
    assert_eq!(
        crate::fact_control::read_workspace_facts(
            fixture.root.path(),
            &crate::fact_control::thread_for_session(fixture.session.id()),
        )
        .unwrap(),
        before
    );
    let child_page = child
        .transcript_page(TranscriptPageRequest::default())
        .unwrap();
    assert_eq!(child_page.entries.len(), 2);
    assert!(child_page.entries.iter().all(|entry| !matches!(
        &entry.payload,
        TranscriptEntryPayload::User { text } if text == "question-2"
    )));
    assert!(child.runs().await.is_empty());
    assert!(child.pending_confirmations().await.is_empty());
    assert!(child.plan_snapshot().await.unwrap().is_empty());
    let saved = fixture
        .store
        .load_snapshot("fork-child")
        .await
        .unwrap()
        .unwrap();
    assert!(saved.run_records.is_empty());
    assert!(saved.subagent_tasks.is_empty());
    child.close().await;
    drop(child);
    fixture.session.close().await;
    drop(fixture.session);

    let reopened = fixture
        .agent
        .resume_session_async(
            "fork-child",
            options("fork-child", fixture.store.clone(), fixture.client.clone()),
        )
        .await
        .unwrap();
    let reopened_page = reopened
        .transcript_page(TranscriptPageRequest::default())
        .unwrap();
    assert_eq!(reopened_page.entries.len(), 2);
    assert!(reopened.runs().await.is_empty());
    reopened.close().await;
    fixture.agent.close().await;
}

fn tool_ids(messages: &[Message]) -> (Vec<&str>, Vec<&str>) {
    let mut uses = Vec::new();
    let mut results = Vec::new();
    for block in messages.iter().flat_map(|message| &message.content) {
        match block {
            crate::llm::ContentBlock::ToolUse { id, .. } => uses.push(id.as_str()),
            crate::llm::ContentBlock::ToolResult { tool_use_id, .. } => {
                results.push(tool_use_id.as_str())
            }
            _ => {}
        }
    }
    (uses, results)
}

#[tokio::test]
async fn prefix_fork_allows_denied_tool_history_without_replay() {
    let fixture = fixture("fork-denied-tool").await;
    append(
        &fixture,
        "user.message",
        "user-tools",
        serde_json::json!({"text":"inspect the workspace"}),
    );
    append(
        &fixture,
        "model.turn",
        "model-tools",
        serde_json::json!({"kind":"tool", "call":{
            "id":"done", "name":"ls", "args":{"path":"."}, "needs_confirmation":false
        }, "also":[{
            "id":"denied", "name":"bash", "args":{"command":"printf denied"},
            "needs_confirmation":true
        }]}),
    );
    append(
        &fixture,
        "tool.result",
        "result-done",
        serde_json::json!({"toolCallId":"done", "ok":true, "output":"workspace"}),
    );
    append(
        &fixture,
        "confirmation.answered",
        "confirmation-denied",
        serde_json::json!({"tool_call_id":"denied", "approved":false}),
    );
    append_complete(&fixture, "complete-tools");
    append_text_turn(&fixture, 2);
    fixture.session.save().await.unwrap();
    let before = crate::fact_control::read_workspace_facts(
        fixture.root.path(),
        &crate::fact_control::thread_for_session(fixture.session.id()),
    )
    .unwrap();
    let boundary = page(&fixture)
        .entries
        .into_iter()
        .filter(|entry| entry.kind == TranscriptEntryKind::TurnComplete)
        .last()
        .unwrap()
        .entry_id;
    let child = fixture
        .agent
        .fork_session_prefix_async(
            &fixture.session,
            fork_request(&fixture, boundary, "fork-denied-child"),
            options(
                "fork-denied-child",
                fixture.store.clone(),
                fixture.client.clone(),
            ),
        )
        .await
        .unwrap();

    let child_history = child.history();
    let (uses, results) = tool_ids(&child_history);
    assert_eq!(uses, ["done"]);
    assert_eq!(results, ["done"]);
    assert!(child_history
        .iter()
        .flat_map(|message| &message.content)
        .any(|block| matches!(
            block,
            crate::llm::ContentBlock::ToolResult { content, .. }
                if content.as_text() == "workspace"
        )));
    assert!(child.runs().await.is_empty());
    assert!(child.pending_confirmations().await.is_empty());
    assert_eq!(fixture.client.calls.load(Ordering::SeqCst), 0);
    assert_eq!(
        crate::fact_control::read_workspace_facts(
            fixture.root.path(),
            &crate::fact_control::thread_for_session(fixture.session.id()),
        )
        .unwrap(),
        before
    );
    child.close().await;
    close(fixture).await;
}

#[tokio::test]
async fn tool_projection_distinguishes_denied_from_unfinished_calls() {
    for scenario in ["denied-first", "denied-only", "nonconfirmable-denial"] {
        let fixture = fixture(scenario).await;
        append(
            &fixture,
            "user.message",
            "user-tools",
            serde_json::json!({"text":"inspect the workspace"}),
        );
        let also = if scenario == "denied-first" {
            serde_json::json!([{
                "id":"done", "name":"ls", "args":{"path":"."},
                "needs_confirmation":false
            }])
        } else {
            serde_json::json!([])
        };
        append(
            &fixture,
            "model.turn",
            "model-tools",
            serde_json::json!({"kind":"tool", "call":{
                "id":"denied", "name":"bash", "args":{"command":"printf denied"},
                "needs_confirmation":scenario != "nonconfirmable-denial"
            }, "also":also}),
        );
        append(
            &fixture,
            "confirmation.answered",
            "confirmation-denied",
            serde_json::json!({"tool_call_id":"denied", "approved":false}),
        );
        if scenario == "denied-first" {
            append(
                &fixture,
                "tool.result",
                "result-done",
                serde_json::json!({"toolCallId":"done", "ok":true, "output":"workspace"}),
            );
        }
        append_complete(&fixture, "complete-tools");

        let facts = crate::fact_control::read_workspace_facts(
            fixture.root.path(),
            &crate::fact_control::thread_for_session(fixture.session.id()),
        )
        .unwrap();
        let entries = project_entries(&facts).unwrap();
        let tool = entries
            .iter()
            .find(|entry| entry.kind == TranscriptEntryKind::Tool)
            .unwrap();
        let TranscriptEntryPayload::Tool {
            calls,
            results,
            complete,
        } = &tool.payload
        else {
            panic!("expected tool entry")
        };
        assert_eq!(*complete, scenario != "nonconfirmable-denial");
        assert_eq!(calls.len(), if scenario == "denied-first" { 2 } else { 1 });
        assert_eq!(results.len(), usize::from(scenario == "denied-first"));

        if scenario == "nonconfirmable-denial" {
            close(fixture).await;
            continue;
        }
        let messages = messages_for_prefix(&facts).unwrap();
        let (uses, results) = tool_ids(&messages);
        let expected = if scenario == "denied-first" {
            &["done"][..]
        } else {
            &[][..]
        };
        assert_eq!(uses, expected);
        assert_eq!(results, expected);
        assert!(messages.iter().all(|message| !message.content.is_empty()));
        close(fixture).await;
    }
}

#[tokio::test]
async fn prefix_fork_still_refuses_genuinely_unfinished_tool_history() {
    let fixture = two_turn_fixture("fork-unfinished-control").await;
    append(
        &fixture,
        "model.turn",
        "unfinished-tool",
        serde_json::json!({"kind":"tool", "call":{
            "id":"unfinished", "name":"ls", "args":{"path":"."},
            "needs_confirmation":false
        }, "also":[]}),
    );
    let boundary = page(&fixture)
        .entries
        .into_iter()
        .find(|entry| entry.kind == TranscriptEntryKind::Assistant)
        .unwrap()
        .entry_id;
    let before = crate::fact_control::read_workspace_facts(
        fixture.root.path(),
        &crate::fact_control::thread_for_session(fixture.session.id()),
    )
    .unwrap();
    let error = fixture
        .agent
        .fork_session_prefix_async(
            &fixture.session,
            fork_request(&fixture, boundary, "fork-unfinished-target"),
            options(
                "fork-unfinished-target",
                fixture.store.clone(),
                fixture.client.clone(),
            ),
        )
        .await
        .unwrap_err();
    assert!(
        error
            .to_string()
            .contains("prefix fork refuses unfinished tool history"),
        "{error}"
    );
    assert!(!fixture
        .store
        .exists("fork-unfinished-target")
        .await
        .unwrap());
    assert_eq!(
        crate::fact_control::read_workspace_facts(
            fixture.root.path(),
            &crate::fact_control::thread_for_session(fixture.session.id()),
        )
        .unwrap(),
        before
    );
    assert_eq!(fixture.client.calls.load(Ordering::SeqCst), 0);
    close(fixture).await;
}

#[tokio::test]
async fn prefix_fork_preserves_structured_tool_history_with_and_without_compaction() {
    for (compaction_before, compaction_after) in [(false, false), (true, false), (false, true)] {
        let fixture = fixture(&format!(
            "fork-tools-{compaction_before}-{compaction_after}"
        ))
        .await;
        if compaction_before {
            append(
                &fixture,
                "compaction.done",
                "compact-tools",
                serde_json::json!({"summary":"earlier context", "kept":[]}),
            );
        }
        append(
            &fixture,
            "user.message",
            "tool-request",
            serde_json::json!({"text":"run the two tools"}),
        );
        append(
            &fixture,
            "model.turn",
            "model:1:0",
            serde_json::json!({"kind":"tool", "call":{
                "id":"read-success", "name":"read", "args":{"file_path":"a.txt"},
                "needs_confirmation":false, "text":"reading", "reasoning":null
            }, "also":[{
                "id":"bash-failure", "name":"bash", "args":{"command":"false"},
                "needs_confirmation":false, "text":null, "reasoning":null
            }]}),
        );
        for (offset, (id, ok, output)) in [
            ("read-success", true, "read receipt output"),
            ("bash-failure", false, "bash receipt failure"),
        ]
        .into_iter()
        .enumerate()
        {
            append(
                &fixture,
                "tool.result",
                &format!("tool-result:1:{offset}:{id}"),
                serde_json::json!({"toolCallId":id, "ok":ok, "output":output}),
            );
        }
        append_complete(&fixture, "complete-tools");
        if compaction_after {
            append(
                &fixture,
                "compaction.done",
                "compact-after-tools",
                serde_json::json!({"summary":"prior tool findings", "kept":[]}),
            );
            append(
                &fixture,
                "user.message",
                "continue-without-tools",
                serde_json::json!({"text":"continue from retained context"}),
            );
            append_complete(&fixture, "complete-continuation");
        }
        let boundary = page(&fixture)
            .entries
            .into_iter()
            .rev()
            .find(|entry| entry.kind == TranscriptEntryKind::TurnComplete)
            .unwrap()
            .entry_id;
        let source_facts = crate::fact_control::read_workspace_facts(
            fixture.root.path(),
            &crate::fact_control::thread_for_session(fixture.session.id()),
        )
        .unwrap();
        let child = fixture
            .agent
            .fork_session_prefix_async(
                &fixture.session,
                fork_request(&fixture, boundary, "fork-tools-child"),
                options(
                    "fork-tools-child",
                    fixture.store.clone(),
                    fixture.client.clone(),
                ),
            )
            .await
            .unwrap();

        let assert_tools = |session: &AgentSession| {
            let page = session
                .transcript_page(TranscriptPageRequest::default())
                .unwrap();
            let tools = page
                .entries
                .iter()
                .filter(|entry| entry.kind == TranscriptEntryKind::Tool)
                .collect::<Vec<_>>();
            assert_eq!(tools.len(), 1, "{page:?}");
            assert_eq!(
                page.entries
                    .iter()
                    .filter(|entry| entry.kind == TranscriptEntryKind::Compaction)
                    .count(),
                usize::from(compaction_before || compaction_after),
            );
            let TranscriptEntryPayload::Tool {
                calls,
                results,
                complete,
            } = &tools[0].payload
            else {
                unreachable!()
            };
            assert!(*complete);
            assert_eq!(calls[0].id, "read-success");
            assert_eq!(calls[0].name, "read");
            assert_eq!(calls[0].args, serde_json::json!({"file_path":"a.txt"}));
            assert_eq!(calls[1].id, "bash-failure");
            assert_eq!(calls[1].name, "bash");
            assert_eq!(calls[1].args, serde_json::json!({"command":"false"}));
            assert_eq!(results[0].output, "read receipt output");
            assert!(results[0].ok);
            assert_eq!(results[1].output, "bash receipt failure");
            assert!(!results[1].ok);
        };
        assert_tools(&child);
        let child_facts = crate::fact_control::read_workspace_facts(
            fixture.root.path(),
            &crate::fact_control::thread_for_session(child.id()),
        )
        .unwrap();
        assert!(!crate::fact_control::has_unsettled_effects(&child_facts));
        assert!(!child_facts
            .iter()
            .any(|fact| { fact.kind == "tool.prepared" || fact.payload.get("receipt").is_some() }));
        let (marker, prefix) = child_facts.split_last().unwrap();
        assert_eq!(marker.kind, crate::fact_control::TURN_COMPLETE_FACT_KIND);
        assert_eq!(marker.payload["terminal"], "narrative");
        assert_eq!(marker.payload["receipt_keys"], serde_json::json!([]));
        assert_eq!(
            marker.payload["log_cut"],
            serde_json::to_value(TranscriptSourceCut::from(aster_effect::cut_log(prefix))).unwrap()
        );
        let mut receipt_only = source_facts.clone();
        for fact in receipt_only
            .iter_mut()
            .filter(|fact| fact.kind == "tool.result")
        {
            let output = fact.payload["output"].as_str().unwrap().to_owned();
            fact.payload["output"] = "".into();
            fact.payload["receipt"] = serde_json::json!({"output":output});
        }
        let projected = messages_for_prefix(&receipt_only).unwrap();
        let results = projected
            .iter()
            .flat_map(|message| &message.content)
            .filter_map(|block| match block {
                crate::llm::ContentBlock::ToolResult {
                    tool_use_id,
                    content,
                    is_error,
                    ..
                } => Some((tool_use_id.as_str(), content.as_text(), *is_error)),
                _ => None,
            })
            .collect::<Vec<_>>();
        if compaction_after {
            assert!(
                results.is_empty(),
                "the provider's retained context excluded the old tool cells"
            );
        } else {
            assert_eq!(
                results,
                vec![
                    ("read-success", "read receipt output".into(), Some(false)),
                    ("bash-failure", "bash receipt failure".into(), Some(true)),
                ]
            );
        }
        assert_eq!(fixture.client.calls.load(Ordering::SeqCst), 0);
        assert_eq!(
            crate::fact_control::read_workspace_facts(
                fixture.root.path(),
                &crate::fact_control::thread_for_session(fixture.session.id()),
            )
            .unwrap(),
            source_facts
        );
        child.close().await;
        drop(child);
        fixture.session.close().await;
        drop(fixture.session);
        let reopened = fixture
            .agent
            .resume_session_async(
                "fork-tools-child",
                options(
                    "fork-tools-child",
                    fixture.store.clone(),
                    fixture.client.clone(),
                ),
            )
            .await
            .unwrap();
        assert_tools(&reopened);
        assert!(reopened.runs().await.is_empty());
        assert_eq!(fixture.client.calls.load(Ordering::SeqCst), 0);
        reopened.close().await;
        fixture.agent.close().await;
    }
}

#[tokio::test]
async fn prefix_fork_rejects_the_closed_refusal_set_without_source_changes() {
    let fixture = two_turn_fixture("fork-refusals").await;
    let boundary = page(&fixture)
        .entries
        .into_iter()
        .find(|entry| entry.kind == TranscriptEntryKind::Assistant)
        .unwrap()
        .entry_id;
    let attempt = |request: PrefixForkRequest| {
        let fixture = &fixture;
        let boundary = boundary.clone();
        async move {
            fixture
                .agent
                .fork_session_prefix_async(
                    &fixture.session,
                    PrefixForkRequest {
                        boundary_entry_id: boundary,
                        ..request
                    },
                    options("fork-target", fixture.store.clone(), fixture.client.clone()),
                )
                .await
                .map(|_| ())
        }
    };

    let lease = fixture
        .session
        .run_admission
        .try_acquire(fixture.session.id())
        .unwrap();
    assert!(
        attempt(fork_request(&fixture, boundary.clone(), "fork-target"))
            .await
            .is_err()
    );
    drop(lease);

    fixture
        .session
        .subagent_tasks
        .record_event(&crate::agent::AgentEvent::SubagentStart {
            task_id: "active-child".into(),
            parent_session_id: fixture.session.id().into(),
            session_id: "child".into(),
            agent: "worker".into(),
            description: "active".into(),
            started_ms: 1,
        })
        .await;
    fixture
        .session
        .subagent_tasks
        .register_canceller("active-child", tokio_util::sync::CancellationToken::new())
        .await;
    assert!(
        attempt(fork_request(&fixture, boundary.clone(), "fork-target"))
            .await
            .is_err()
    );
    fixture
        .session
        .subagent_tasks
        .replace_snapshots(Vec::new())
        .await;

    let mut mismatch = fork_request(&fixture, boundary.clone(), "fork-target");
    mismatch.expected_workspace = tempfile::tempdir().unwrap().path().to_path_buf();
    assert!(attempt(mismatch).await.is_err());

    let mut stale = fork_request(&fixture, boundary.clone(), "fork-target");
    stale.expected_cut.digest = "stale".into();
    assert!(attempt(stale).await.is_err());

    let existing = fixture
        .agent
        .session_async(
            fixture.root.path().display().to_string(),
            Some(options(
                "fork-target",
                fixture.store.clone(),
                fixture.client.clone(),
            )),
        )
        .await
        .unwrap();
    assert!(
        attempt(fork_request(&fixture, boundary.clone(), "fork-target"))
            .await
            .is_err()
    );
    existing.close().await;
    drop(existing);

    append(
        &fixture,
        "model.turn",
        "pending-form",
        serde_json::json!({"kind":"question", "question_id":"q", "question":"pending", "allow_free_text":true, "options":[]}),
    );
    let before_pending = crate::fact_control::read_workspace_facts(
        fixture.root.path(),
        &crate::fact_control::thread_for_session(fixture.session.id()),
    )
    .unwrap();
    assert!(
        attempt(fork_request(&fixture, boundary.clone(), "fork-target"))
            .await
            .is_err()
    );
    assert_eq!(
        crate::fact_control::read_workspace_facts(
            fixture.root.path(),
            &crate::fact_control::thread_for_session(fixture.session.id()),
        )
        .unwrap(),
        before_pending
    );
    assert!(!fixture.store.exists("fork-target").await.unwrap());
    assert_eq!(fixture.client.calls.load(Ordering::SeqCst), 0);
    close(fixture).await;
}

#[tokio::test]
async fn prefix_fork_rejects_pending_confirmation_and_unsettled_effects() {
    for scenario in ["confirmation", "effects"] {
        let fixture = two_turn_fixture(&format!("fork-refuse-{scenario}")).await;
        let boundary = page(&fixture)
            .entries
            .into_iter()
            .find(|entry| entry.kind == TranscriptEntryKind::Assistant)
            .unwrap()
            .entry_id;
        match scenario {
            "confirmation" => append(
                &fixture,
                "model.turn",
                "pending-confirmation",
                serde_json::json!({"kind":"tool", "call":{
                    "id":"needs-approval", "name":"write", "args":{},
                    "needs_confirmation":true
                }, "also":[]}),
            ),
            _ => append(
                &fixture,
                "tool.result",
                "orphan-effect",
                serde_json::json!({"toolCallId":"unknown", "ok":false, "output":"unsettled", "unresolvedLegacy":true}),
            ),
        }
        let error = fixture
            .agent
            .fork_session_prefix_async(
                &fixture.session,
                fork_request(&fixture, boundary, "fork-target"),
                options("fork-target", fixture.store.clone(), fixture.client.clone()),
            )
            .await
            .unwrap_err();
        assert!(
            error.to_string().contains("session fork:"),
            "{scenario}: {error}"
        );
        assert!(!fixture.store.exists("fork-target").await.unwrap());
        close(fixture).await;
    }
}

#[tokio::test]
async fn prefix_fork_rejects_unverified_assistant_boundary() {
    let fixture = fixture("fork-unverified").await;
    append(
        &fixture,
        "user.message",
        "user",
        serde_json::json!({"text":"question"}),
    );
    append(
        &fixture,
        "model.turn",
        "model",
        serde_json::json!({"kind":"text", "text":"answer"}),
    );
    append(
        &fixture,
        "turn.complete",
        "unverified",
        serde_json::json!({"terminal":"narrative", "log_cut":{"seq":0,"digest":"wrong"}}),
    );
    let assistant = page(&fixture)
        .entries
        .into_iter()
        .find(|entry| entry.kind == TranscriptEntryKind::Assistant)
        .unwrap()
        .entry_id;
    let error = fixture
        .agent
        .fork_session_prefix_async(
            &fixture.session,
            fork_request(&fixture, assistant, "fork-child"),
            options("fork-child", fixture.store.clone(), fixture.client.clone()),
        )
        .await
        .unwrap_err();
    assert!(error.to_string().contains("not verified"));
    close(fixture).await;
}

struct CorruptStore;

#[async_trait::async_trait]
impl SessionStore for CorruptStore {
    async fn save(&self, _session: &crate::store::SessionData) -> anyhow::Result<()> {
        Ok(())
    }
    async fn load(&self, _id: &str) -> anyhow::Result<Option<crate::store::SessionData>> {
        Ok(None)
    }
    async fn delete(&self, _id: &str) -> anyhow::Result<()> {
        Ok(())
    }
    async fn list(&self) -> anyhow::Result<Vec<String>> {
        Ok(Vec::new())
    }
    async fn exists(&self, _id: &str) -> anyhow::Result<bool> {
        Ok(true)
    }
    async fn load_snapshot(
        &self,
        _id: &str,
    ) -> anyhow::Result<Option<crate::store::SessionSnapshotV1>> {
        anyhow::bail!("corrupt snapshot")
    }
}

#[tokio::test]
async fn strict_resume_refuses_missing_corrupt_and_foreign_workspace_without_replacement() {
    let fixture = fixture("strict-resume").await;
    fixture.session.save().await.unwrap();
    fixture.session.close().await;
    drop(fixture.session);

    let missing = fixture
        .agent
        .resume_session_async(
            "missing",
            SessionOptions::new().with_session_store(fixture.store.clone()),
        )
        .await;
    assert!(missing.is_err());
    let corrupt = fixture
        .agent
        .resume_session_async(
            "corrupt",
            SessionOptions::new().with_session_store(Arc::new(CorruptStore)),
        )
        .await;
    assert!(corrupt
        .unwrap_err()
        .to_string()
        .contains("corrupt snapshot"));
    let foreign = tempfile::tempdir().unwrap();
    let reopened = fixture
        .agent
        .open_protocol_session_async(
            foreign.path().display().to_string(),
            SessionOptions::new()
                .with_session_id("strict-resume")
                .with_session_store(fixture.store.clone())
                .with_llm_client(fixture.client.clone()),
            false,
        )
        .await;
    assert!(reopened
        .unwrap_err()
        .to_string()
        .contains("foreign workspace"));
    assert!(!fixture
        .agent
        .list_sessions()
        .await
        .contains(&"strict-resume".to_string()));
    assert!(!fixture.store.exists("missing").await.unwrap());
    assert!(!fixture.store.exists("corrupt").await.unwrap());
    fixture.agent.close().await;
}
