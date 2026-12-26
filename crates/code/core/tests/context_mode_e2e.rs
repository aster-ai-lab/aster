//! End-to-end integration tests for Aster context-mode enhancements:
//! 1. Intent-driven BM25 output filtering (`bash` + `ArtifactStore` + `search(mode=bm25)` + `read`).
//! 2. Unified multi-artifact session search (`aster://tool-output`, `aster://tool-output/<tool>`).
//! 3. Zero-LLM deterministic PreCompact structured state snapshots (manual, auto-compact,
//!    obligation sealing, error resolution, `CompactionSource` recovery, and save/resume).

use aster_core::config::{
    CodeConfig, HeadlessConfig, ModelConfig, ModelModalities, ProviderConfig, SearchConfig,
};
use aster_core::llm::{
    ContentBlock, LlmClient, LlmResponse, Message, StreamEvent, TokenUsage, ToolDefinition,
};
use aster_core::permissions::PermissionPolicy;
use aster_core::store::{FileSessionStore, MemorySessionStore, SessionStore};
use aster_core::tools::ToolExecutor;
use aster_core::{
    Agent, AgentEvent, CodeError, CompactionModeV1, DeterministicSnapshotBudget, PlanningMode,
    SessionOptions,
};
use std::collections::{HashMap, VecDeque};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use tokio::sync::mpsc;
use tokio_util::sync::CancellationToken;

const FULL_OUTPUT_ARTIFACT_MARKER: &str = "[Full output artifact: ";

fn e2e_config() -> CodeConfig {
    CodeConfig {
        default_model: Some("fixture/deterministic".to_string()),
        providers: vec![ProviderConfig {
            protocol: None,
            name: "fixture".to_string(),
            api_key: Some("test-key".to_string()),
            base_url: None,
            headers: HashMap::new(),
            session_id_header: None,
            models: vec![ModelConfig {
                id: "deterministic".to_string(),
                name: "Deterministic".to_string(),
                family: "fixture".to_string(),
                api_key: None,
                base_url: None,
                headers: HashMap::new(),
                session_id_header: None,
                attachment: false,
                reasoning: false,
                reasoning_control: None,
                tool_call: true,
                temperature: true,
                release_date: None,
                modalities: ModelModalities::default(),
                cost: Default::default(),
                limit: Default::default(),
            }],
        }],
        memory: Some(aster_core::memory::MemoryConfig {
            llm_extraction: false,
            prune_policy: None,
            ..Default::default()
        }),
        ..CodeConfig::default()
    }
}

fn extract_artifact_uri(text: &str) -> String {
    let start = text
        .rfind(FULL_OUTPUT_ARTIFACT_MARKER)
        .expect("artifact marker")
        + FULL_OUTPUT_ARTIFACT_MARKER.len();
    text[start..]
        .split(|c: char| c.is_whitespace() || c == ']')
        .next()
        .expect("artifact uri")
        .to_string()
}

struct ScriptedZeroCompactLlmClient {
    complete_calls: AtomicUsize,
    stream_calls: AtomicUsize,
    compaction_prompts_seen: AtomicUsize,
    seen_stream_inputs: Mutex<Vec<String>>,
    scripted: Mutex<VecDeque<LlmResponse>>,
    default_reply: String,
    default_prompt_tokens: usize,
    allow_llm_compaction: bool,
}

impl ScriptedZeroCompactLlmClient {
    fn new(scripted: Vec<LlmResponse>, default_reply: &str, default_prompt_tokens: usize) -> Self {
        Self {
            complete_calls: AtomicUsize::new(0),
            stream_calls: AtomicUsize::new(0),
            compaction_prompts_seen: AtomicUsize::new(0),
            seen_stream_inputs: Mutex::new(Vec::new()),
            scripted: Mutex::new(scripted.into()),
            default_reply: default_reply.to_string(),
            default_prompt_tokens,
            allow_llm_compaction: false,
        }
    }

    fn allowing_llm_compaction(mut self) -> Self {
        self.allow_llm_compaction = true;
        self
    }

    fn text_response(text: &str, prompt_tokens: usize) -> LlmResponse {
        LlmResponse {
            message: Message::assistant(text),
            usage: TokenUsage {
                prompt_tokens,
                completion_tokens: 16,
                total_tokens: prompt_tokens + 16,
                cache_read_tokens: None,
                cache_write_tokens: None,
            },
            stop_reason: Some("end_turn".to_string()),
            token_logprobs: Vec::new(),
            meta: None,
        }
    }

    fn tool_call_response(
        call_id: &str,
        tool_name: &str,
        input: serde_json::Value,
        prompt_tokens: usize,
    ) -> LlmResponse {
        LlmResponse {
            message: Message {
                role: "assistant".to_string(),
                content: vec![ContentBlock::ToolUse {
                    id: call_id.to_string(),
                    name: tool_name.to_string(),
                    input,
                }],
                reasoning_content: None,
                transcript_text: None,
                transcript_visibility: Default::default(),
            },
            usage: TokenUsage {
                prompt_tokens,
                completion_tokens: 20,
                total_tokens: prompt_tokens + 20,
                cache_read_tokens: None,
                cache_write_tokens: None,
            },
            stop_reason: Some("tool_use".to_string()),
            token_logprobs: Vec::new(),
            meta: None,
        }
    }
}

#[async_trait::async_trait]
impl LlmClient for ScriptedZeroCompactLlmClient {
    async fn complete(
        &self,
        messages: &[Message],
        system: Option<&str>,
        _tools: &[ToolDefinition],
    ) -> anyhow::Result<LlmResponse> {
        self.complete_calls.fetch_add(1, Ordering::SeqCst);
        let combined = format!(
            "{}\n{}",
            system.unwrap_or(""),
            messages
                .iter()
                .map(Message::text)
                .collect::<Vec<_>>()
                .join("\n")
        );
        if combined.contains("context-compaction engine") {
            self.compaction_prompts_seen.fetch_add(1, Ordering::SeqCst);
            if !self.allow_llm_compaction {
                anyhow::bail!("LLM compaction must NOT be called in DeterministicSnapshot mode");
            }
            return Ok(Self::text_response(
                "## Summary\nLLM compacted summary.",
                self.default_prompt_tokens,
            ));
        }
        Ok(Self::text_response(
            &self.default_reply,
            self.default_prompt_tokens,
        ))
    }

    async fn complete_streaming(
        &self,
        messages: &[Message],
        system: Option<&str>,
        _tools: &[ToolDefinition],
        _cancel_token: CancellationToken,
    ) -> anyhow::Result<mpsc::Receiver<StreamEvent>> {
        self.stream_calls.fetch_add(1, Ordering::SeqCst);
        let rendered = format!(
            "{}\n{}",
            system.unwrap_or(""),
            messages
                .iter()
                .map(|m| format!("{}: {}", m.role, m.text()))
                .collect::<Vec<_>>()
                .join("\n---\n")
        );
        if rendered.contains("context-compaction engine") {
            self.compaction_prompts_seen.fetch_add(1, Ordering::SeqCst);
            anyhow::bail!("LLM compaction must NOT be called in DeterministicSnapshot mode");
        }
        self.seen_stream_inputs.lock().unwrap().push(rendered);

        let response = self
            .scripted
            .lock()
            .unwrap()
            .pop_front()
            .unwrap_or_else(|| {
                Self::text_response(&self.default_reply, self.default_prompt_tokens)
            });
        let text = response.message.text();
        let (tx, rx) = mpsc::channel(8);
        tokio::spawn(async move {
            if !text.is_empty() {
                let _ = tx.send(StreamEvent::TextDelta(text)).await;
            }
            let _ = tx.send(StreamEvent::Done(response)).await;
        });
        Ok(rx)
    }
}

async fn drain_turn(session: &aster_core::AgentSession, prompt: &str) -> Vec<AgentEvent> {
    let (mut rx, worker) = session.stream(prompt, None).await.expect("stream prompt");
    let mut events = Vec::new();
    while let Some(event) = rx.recv().await {
        events.push(event);
    }
    worker.await.expect("stream worker");
    events
}

const BUILD_OUTPUT: &str = "python3 -c 'for i in range(1, 701):\n    if i == 350:\n        print(\"ERROR[E0425]: undefined symbol auth_verify_token in crates/auth/src/lib.rs\")\n    else:\n        print(f\"build step {i:04d} ok compiling standard module padding-padding-padding\")\n'";

#[tokio::test]
async fn e2e_replaying_a_filtered_observation_keeps_following_writes_available() {
    let workspace = tempfile::tempdir().unwrap();
    let client = Arc::new(ScriptedZeroCompactLlmClient::new(
        vec![
            ScriptedZeroCompactLlmClient::tool_call_response(
                "filtered",
                "bash",
                serde_json::json!({"command": BUILD_OUTPUT, "intent": "undefined symbol auth_verify_token"}),
                500,
            ),
            ScriptedZeroCompactLlmClient::tool_call_response(
                "plain",
                "bash",
                serde_json::json!({"command": BUILD_OUTPUT}),
                600,
            ),
            ScriptedZeroCompactLlmClient::tool_call_response(
                "after-replay",
                "write",
                serde_json::json!({"file_path": "next.txt", "content": "ok\n"}),
                700,
            ),
            ScriptedZeroCompactLlmClient::text_response("Done.", 800),
        ],
        "Done.",
        800,
    ));
    let agent = Agent::from_config(e2e_config()).await.unwrap();
    let options = SessionOptions::new()
        .with_session_id("projection-replay")
        .with_session_store(Arc::new(MemorySessionStore::new()))
        .with_llm_client(client)
        .with_permission_policy(PermissionPolicy::new().allow_all(&["bash", "write"]))
        .with_planning_mode(PlanningMode::Disabled)
        .with_auto_delegation_enabled(false)
        .with_manual_delegation_enabled(false)
        .with_continuation(false)
        .with_allow_process_host_sandbox(true);
    let session = agent
        .session_builder(workspace.path().display().to_string())
        .options(options)
        .build()
        .await
        .unwrap();
    let events = drain_turn(&session, "Observe the build twice and write next.txt.").await;
    let mut completed = vec![];
    for event in &events {
        if let AgentEvent::ToolEnd {
            name,
            exit_code,
            output,
            ..
        } = event
        {
            assert_eq!(*exit_code, 0, "{name}: {output}");
            completed.push(name.as_str());
        }
    }
    assert_eq!(completed, ["bash", "bash", "write"]);
    assert_eq!(
        std::fs::read_to_string(workspace.path().join("next.txt")).unwrap(),
        "ok\n"
    );
}

#[tokio::test]
async fn e2e_bash_intent_filter_retains_artifact_and_supports_bm25_and_read_recovery() {
    let workspace = tempfile::tempdir().expect("workspace");
    let executor = ToolExecutor::new(workspace.path().display().to_string());
    let registry = executor.registry();

    // Generate >32 KB of real shell output with a single buried error needle.
    let cmd = BUILD_OUTPUT;
    let filtered = registry
        .execute(
            "bash",
            &serde_json::json!({
                "command": cmd,
                "intent": "undefined symbol auth_verify_token"
            }),
        )
        .await
        .expect("bash with intent");

    assert_eq!(filtered.exit_code, 0, "{}", filtered.output);
    assert!(
        filtered.output.contains("auth_verify_token"),
        "intent filter should surface buried needle: {}",
        filtered.output
    );
    assert!(
        filtered.output.contains("[intent filter (bm25):"),
        "{}",
        filtered.output
    );

    let metadata = filtered.metadata.as_ref().expect("metadata");
    let intent_meta = &metadata["intent_filter"];
    assert_eq!(intent_meta["was_filtered"], true);
    assert_eq!(intent_meta["tier"], "bm25");
    let original_bytes = intent_meta["original_bytes"].as_u64().unwrap();
    let filtered_bytes = intent_meta["filtered_bytes"].as_u64().unwrap();
    assert!(original_bytes > 30_000, "original={original_bytes}");
    assert!(
        filtered_bytes * 4 < original_bytes,
        "expected >=75% reduction: {original_bytes} -> {filtered_bytes}"
    );

    let uri = extract_artifact_uri(&filtered.output);
    assert!(uri.starts_with("aster://tool-output/bash/"), "{uri}");

    let retained = registry.get_artifact(&uri).expect("retained original");
    assert_eq!(retained.content.len() as u64, original_bytes);
    assert_eq!(metadata["artifact"]["shown_bytes"], filtered_bytes);
    let unfiltered = registry
        .execute("bash", &serde_json::json!({"command": cmd}))
        .await
        .expect("replay identical bytes without intent");
    assert_eq!(unfiltered.exit_code, 0, "{}", unfiltered.output);
    let plain = &unfiltered.metadata.as_ref().unwrap()["artifact"];
    assert_eq!(plain["artifact_uri"], uri);
    assert_eq!(plain["original_bytes"], original_bytes);
    assert_ne!(plain["shown_bytes"].as_u64().unwrap(), filtered_bytes);
    assert_eq!(registry.get_artifact(&uri), Some(retained));

    // Recover via search(mode="bm25") over both the exact URI and session-wide scope.
    for target in [
        uri.as_str(),
        "aster://tool-output",
        "aster://tool-output/bash",
    ] {
        let search_res = registry
            .execute(
                "search",
                &serde_json::json!({
                    "mode": "bm25",
                    "query": "E0425 auth_verify_token",
                    "path": target
                }),
            )
            .await
            .expect("artifact bm25");
        assert_eq!(
            search_res.exit_code, 0,
            "target={target}: {}",
            search_res.output
        );
        assert!(
            search_res.output.contains("auth_verify_token"),
            "target={target}: {}",
            search_res.output
        );
    }

    // Recover exact original line via read(file_path=uri, offset=349, limit=2).
    let read_res = registry
        .execute(
            "read",
            &serde_json::json!({
                "file_path": uri,
                "offset": 349,
                "limit": 2
            }),
        )
        .await
        .expect("artifact read");
    assert_eq!(read_res.exit_code, 0, "{}", read_res.output);
    assert!(
        read_res.output.contains("350\tERROR[E0425]"),
        "{}",
        read_res.output
    );

    // Invalid intent fails closed before spawning shell.
    for bad_intent in [
        serde_json::json!("   "),
        serde_json::json!(999),
        serde_json::json!("x".repeat(600)),
    ] {
        let bad = registry
            .execute(
                "bash",
                &serde_json::json!({"command": "echo should_not_run", "intent": bad_intent}),
            )
            .await
            .expect("bad intent");
        assert_ne!(bad.exit_code, 0);
        assert!(!bad.output.contains("should_not_run"));
    }
}

#[tokio::test]
async fn e2e_deterministic_zero_llm_compaction_seals_obligations_and_persists_across_resume() {
    let workspace = tempfile::tempdir().expect("workspace");
    let storage = tempfile::tempdir().expect("storage");
    let store: Arc<dyn SessionStore> =
        Arc::new(FileSessionStore::new(storage.path()).await.unwrap());

    // Scripted sequence:
    // Turn 1: write demo.txt -> fail bash check1 -> fix check1 (resolves!) -> fail bash check2 (unresolved!) -> finish.
    let client = Arc::new(ScriptedZeroCompactLlmClient::new(
        vec![
            ScriptedZeroCompactLlmClient::tool_call_response(
                "call-write",
                "write",
                serde_json::json!({"file_path": "demo.txt", "content": "v1\n"}),
                500,
            ),
            ScriptedZeroCompactLlmClient::tool_call_response(
                "call-fail-1",
                "bash",
                serde_json::json!({"command": "test -f ready.flag"}),
                600,
            ),
            ScriptedZeroCompactLlmClient::tool_call_response(
                "call-create-flag",
                "write",
                serde_json::json!({"file_path": "ready.flag", "content": "ok\n"}),
                700,
            ),
            ScriptedZeroCompactLlmClient::tool_call_response(
                "call-pass-1",
                "bash",
                serde_json::json!({"command": "test -f ready.flag"}),
                800,
            ),
            ScriptedZeroCompactLlmClient::tool_call_response(
                "call-fail-2",
                "bash",
                serde_json::json!({"command": "test -f still_missing.flag"}),
                900,
            ),
            ScriptedZeroCompactLlmClient::text_response("Recorded unresolved check2.", 1_000),
            ScriptedZeroCompactLlmClient::text_response(
                "Continued after deterministic compact.",
                400,
            ),
        ],
        "Done.",
        400,
    ));

    let agent = Agent::from_config(e2e_config()).await.expect("agent");
    let opts = SessionOptions::new()
        .with_session_id("e2e-det-compact")
        .with_session_store(Arc::clone(&store))
        .with_llm_client(Arc::clone(&client) as Arc<dyn LlmClient>)
        .with_permission_policy(
            PermissionPolicy::new().allow_all(&["read", "write", "edit", "bash", "search"]),
        )
        .with_planning_mode(PlanningMode::Disabled)
        .with_auto_delegation_enabled(false)
        .with_manual_delegation_enabled(false)
        .with_continuation(false)
        .with_allow_process_host_sandbox(true)
        .with_compaction_mode(CompactionModeV1::DeterministicSnapshot)
        .with_deterministic_snapshot_max_bytes(1_536);

    let session = agent
        .session_builder(workspace.path().display().to_string())
        .options(opts.clone())
        .build()
        .await
        .expect("build session");

    let events = drain_turn(
        &session,
        "Deliver deterministic snapshot e2e.\nMust not: call LLM during compact.\nRequired steps:\n- [ ] Resolve still_missing.flag",
    )
    .await;
    assert!(
        events.iter().any(|e| matches!(e, AgentEvent::End { .. })),
        "turn 1 did not finish cleanly: {events:?}"
    );

    let stream_calls_before = client.stream_calls.load(Ordering::SeqCst);
    let complete_calls_before = client.complete_calls.load(Ordering::SeqCst);

    // Compact deterministically — must make ZERO LLM calls!
    session
        .compact_conversation(Some("Keep unresolved check2 visible"))
        .await
        .expect("deterministic compact");

    assert_eq!(
        client.complete_calls.load(Ordering::SeqCst),
        complete_calls_before,
        "deterministic compaction must make zero complete() calls"
    );
    assert_eq!(
        client.stream_calls.load(Ordering::SeqCst),
        stream_calls_before,
        "deterministic compaction must make zero streaming calls"
    );
    assert_eq!(client.compaction_prompts_seen.load(Ordering::SeqCst), 0);

    let facts = aster_core::fact_control::read_workspace_facts(workspace.path(), "e2e-det-compact")
        .expect("read facts");
    let compaction_fact = facts
        .iter()
        .rev()
        .find(|fact| fact.kind == "compaction.done")
        .expect("compaction.done fact");
    let summary = compaction_fact.payload["summary"]
        .as_str()
        .expect("summary text");

    // Sealed obligations + structured snapshot + CompactionSource artifact
    assert!(
        summary.contains("Must not: call LLM during compact."),
        "{summary}"
    );
    assert!(summary.contains("Resolve still_missing.flag"), "{summary}");
    assert!(summary.contains("## Focus"), "{summary}");
    assert!(
        summary.contains("Keep unresolved check2 visible"),
        "{summary}"
    );
    assert!(summary.contains("## Compaction source"), "{summary}");
    let compaction_uri = extract_first_artifact_uri(summary, "aster://tool-output/compaction/")
        .expect("compaction source URI must be embedded in summary");

    // End-to-end CompactionSource recall via both grep and bm25 recovers original details.
    let grep_recall = session
        .governed_tool(
            "search",
            serde_json::json!({
                "mode": "grep",
                "query": "still_missing.flag",
                "path": compaction_uri,
            }),
        )
        .await
        .expect("grep compaction source");
    assert_eq!(grep_recall.exit_code, 0, "{}", grep_recall.output);
    assert!(
        grep_recall.output.contains("still_missing.flag"),
        "grep recall missed original detail: {}",
        grep_recall.output
    );

    let bm25_recall = session
        .governed_tool(
            "search",
            serde_json::json!({
                "mode": "bm25",
                "query": "missing_file.flag still_missing.flag",
                "path": compaction_uri,
            }),
        )
        .await
        .expect("bm25 compaction source");
    assert_eq!(bm25_recall.exit_code, 0, "{}", bm25_recall.output);
    assert!(
        bm25_recall.output.contains(&compaction_uri),
        "bm25 recall must cite compaction artifact URI: {}",
        bm25_recall.output
    );
    assert!(
        bm25_recall.output.contains("missing_file.flag")
            || bm25_recall.output.contains("still_missing.flag"),
        "bm25 recall missed pre-compaction detail: {}",
        bm25_recall.output
    );

    // Save session, close, reopen fresh Agent, and resume.
    session.save().await.expect("save session");
    let persisted = store
        .load("e2e-det-compact")
        .await
        .expect("load")
        .expect("session exists");
    assert_eq!(
        persisted.config.compaction_mode,
        CompactionModeV1::DeterministicSnapshot
    );
    assert_eq!(
        persisted.config.deterministic_snapshot_max_bytes,
        Some(1_536)
    );

    session.close().await;
    agent.close().await;

    let reopened_agent = Agent::from_config(e2e_config())
        .await
        .expect("reopen agent");
    // Resume WITHOUT re-specifying compaction_mode: must inherit DeterministicSnapshot from snapshot!
    let resume_opts = SessionOptions::new()
        .with_session_id("e2e-det-compact")
        .with_session_store(Arc::clone(&store))
        .with_llm_client(Arc::clone(&client) as Arc<dyn LlmClient>)
        .with_permission_policy(
            PermissionPolicy::new().allow_all(&["read", "write", "edit", "bash", "search"]),
        )
        .with_planning_mode(PlanningMode::Disabled)
        .with_auto_delegation_enabled(false)
        .with_manual_delegation_enabled(false)
        .with_continuation(false);
    let resumed = reopened_agent
        .resume_session_async("e2e-det-compact", resume_opts)
        .await
        .expect("resume session");
    let resumed_events = drain_turn(&resumed, "Resume and finish.").await;
    assert!(resumed_events
        .iter()
        .any(|e| matches!(e, AgentEvent::End { .. })));
    // Second compaction after resume must STILL run deterministically with 0 LLM calls!
    resumed
        .compact_conversation(Some("Post-resume deterministic check"))
        .await
        .expect("post-resume inherited deterministic compact");
    assert_eq!(client.complete_calls.load(Ordering::SeqCst), 0);
    assert_eq!(client.compaction_prompts_seen.load(Ordering::SeqCst), 0);

    let last_input = client
        .seen_stream_inputs
        .lock()
        .unwrap()
        .last()
        .cloned()
        .expect("resumed prompt input");
    assert!(
        last_input.contains("Must not: call LLM during compact."),
        "resumed turn lost sealed constraint: {last_input}"
    );

    resumed.close().await;
    reopened_agent.close().await;
}

#[tokio::test]
async fn e2e_deterministic_zero_llm_auto_compaction_triggers_without_llm_calls() {
    let workspace = tempfile::tempdir().expect("workspace");
    let store: Arc<dyn SessionStore> = Arc::new(MemorySessionStore::new());
    for idx in 0..4 {
        let body = format!("PRESSURE-{idx:02} {}\n", "payload ".repeat(20)).repeat(60);
        std::fs::write(workspace.path().join(format!("p{idx}.txt")), body).expect("write pressure");
    }

    // Report high prompt_tokens (13_500 on 16_384 window with 0.40 threshold) across 4 reads
    // so fact-log auto-compaction triggers with an older prefix to compact deterministically.
    let client = Arc::new(ScriptedZeroCompactLlmClient::new(
        vec![
            ScriptedZeroCompactLlmClient::tool_call_response(
                "auto-1",
                "read",
                serde_json::json!({"file_path": "p0.txt"}),
                13_500,
            ),
            ScriptedZeroCompactLlmClient::tool_call_response(
                "auto-2",
                "read",
                serde_json::json!({"file_path": "p1.txt"}),
                13_500,
            ),
            ScriptedZeroCompactLlmClient::tool_call_response(
                "auto-3",
                "read",
                serde_json::json!({"file_path": "p2.txt"}),
                13_500,
            ),
            ScriptedZeroCompactLlmClient::tool_call_response(
                "auto-4",
                "read",
                serde_json::json!({"file_path": "p3.txt"}),
                13_500,
            ),
            ScriptedZeroCompactLlmClient::text_response("Auto-compacted cleanly.", 1_200),
        ],
        "All done.",
        1_000,
    ));

    let agent = Agent::from_config(e2e_config()).await.expect("agent");
    let opts = SessionOptions::new()
        .with_session_id("e2e-det-auto")
        .with_session_store(store)
        .with_llm_client(Arc::clone(&client) as Arc<dyn LlmClient>)
        .with_permission_policy(
            PermissionPolicy::new().allow_all(&["read", "write", "edit", "bash", "search"]),
        )
        .with_planning_mode(PlanningMode::Disabled)
        .with_auto_delegation_enabled(false)
        .with_manual_delegation_enabled(false)
        .with_continuation(false)
        .with_auto_compact(true)
        .with_auto_compact_threshold(0.4)
        .with_max_context_tokens(16_384)
        .with_compaction_mode(CompactionModeV1::DeterministicSnapshot)
        .with_deterministic_snapshot_max_bytes(1_024);

    let session = agent
        .session_builder(workspace.path().display().to_string())
        .options(opts)
        .build()
        .await
        .expect("build session");

    let events = drain_turn(
        &session,
        "Read p0.txt through p3.txt.\nMust not: spend LLM tokens on compaction.\nRequired steps:\n- [ ] Summarize all four pressure files",
    )
    .await;

    assert!(
        events.iter().any(|e| matches!(e, AgentEvent::End { .. })),
        "auto-compact turn did not complete: {events:?}"
    );
    assert!(
        events.iter().any(|e| matches!(
            e,
            AgentEvent::AutoCompact { phase, .. } if phase == "completed"
        )),
        "expected AutoCompact completed event, got: {events:?}"
    );
    assert_eq!(
        client.complete_calls.load(Ordering::SeqCst),
        0,
        "zero-LLM auto-compact must never call complete()"
    );
    assert_eq!(
        client.compaction_prompts_seen.load(Ordering::SeqCst),
        0,
        "zero-LLM auto-compact must never send compaction prompt to LLM"
    );

    let facts = aster_core::fact_control::read_workspace_facts(workspace.path(), "e2e-det-auto")
        .expect("read facts");
    let compact_fact = facts
        .iter()
        .rev()
        .find(|fact| fact.kind == "compaction.done")
        .expect("compaction.done fact must exist");
    let summary = compact_fact.payload["summary"].as_str().expect("summary");
    assert!(
        summary.contains("Must not: spend LLM tokens on compaction."),
        "{summary}"
    );
    assert!(
        summary.contains("aster://tool-output/compaction/"),
        "{summary}"
    );

    session.close().await;
    agent.close().await;
}

fn extract_first_artifact_uri(text: &str, prefix: &str) -> Option<String> {
    let start = text.find(prefix)?;
    let tail = &text[start..];
    let end = tail
        .find(|ch: char| ch.is_whitespace() || matches!(ch, '`' | ')' | ']' | '"' | '\'' | ','))
        .unwrap_or(tail.len());
    Some(tail[..end].to_string())
}

#[tokio::test]
async fn e2e_web_fetch_intent_filter_via_local_proxy_retains_and_searches_artifact() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
        .await
        .expect("bind local proxy");
    let proxy_addr = listener.local_addr().expect("proxy addr");
    let proxy_hits = Arc::new(AtomicUsize::new(0));
    let proxy_hits_server = Arc::clone(&proxy_hits);

    let mut html_body = String::from("<!doctype html><html><body><h1>Platform API Reference</h1>");
    for idx in 0..320 {
        html_body.push_str(&format!(
            "<p>Boilerplate endpoint catalog paragraph {idx:04} describing generic request envelopes and status formatting.</p>\n"
        ));
    }
    html_body.push_str(
        "<h2>Rate Limit Backoff</h2>\n\
         <p>Clients receiving HTTP 429 must honor Retry-After headers using jittered exponential backoff token RL-ALPHA-429.</p>\n",
    );
    for idx in 320..420 {
        html_body.push_str(&format!(
            "<p>Appendix changelog note {idx:04} for archival schemas and legacy pagination tokens.</p>\n"
        ));
    }
    html_body.push_str("</body></html>");

    let server_task = tokio::spawn(async move {
        let body = html_body;
        while let Ok((mut socket, _)) = listener.accept().await {
            proxy_hits_server.fetch_add(1, Ordering::SeqCst);
            let mut req_buf = vec![0u8; 4096];
            let _ = socket.read(&mut req_buf).await;
            let response = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                body.len(),
                body
            );
            let _ = socket.write_all(response.as_bytes()).await;
            let _ = socket.shutdown().await;
        }
    });

    let workspace = tempfile::tempdir().expect("workspace");
    let client = Arc::new(ScriptedZeroCompactLlmClient::new(vec![], "ok", 100));
    let agent = Agent::from_config(e2e_config()).await.expect("agent");
    let search_config = SearchConfig {
        timeout: 15,
        health: None,
        cascade_order: None,
        engines: HashMap::new(),
        headless: Some(HeadlessConfig {
            proxy_url: Some(format!("http://{proxy_addr}")),
            ..Default::default()
        }),
    };
    let opts = SessionOptions::new()
        .with_session_id("e2e-web-fetch-intent")
        .with_llm_client(Arc::clone(&client) as Arc<dyn LlmClient>)
        .with_search_config(search_config)
        .with_permission_policy(PermissionPolicy::new().allow_all(&["web_fetch", "search", "read"]))
        .with_planning_mode(PlanningMode::Disabled)
        .with_auto_delegation_enabled(false)
        .with_manual_delegation_enabled(false)
        .with_continuation(false);
    let session = agent
        .session_builder(workspace.path().display().to_string())
        .options(opts)
        .build()
        .await
        .expect("build session");

    let fetched = session
        .governed_tool(
            "web_fetch",
            serde_json::json!({
                "url": "http://docs.example.test/api-limits",
                "intent": "HTTP 429 Retry-After backoff RL-ALPHA-429",
            }),
        )
        .await
        .expect("governed web_fetch");
    assert_eq!(fetched.exit_code, 0, "{}", fetched.output);
    assert_eq!(proxy_hits.load(Ordering::SeqCst), 1);
    assert!(
        fetched.output.contains("RL-ALPHA-429"),
        "{}",
        fetched.output
    );
    assert!(fetched.output.contains("Retry-After"), "{}", fetched.output);

    let meta = fetched.metadata.as_ref().expect("web_fetch metadata");
    assert_eq!(meta["intent_filter"]["tier"].as_str(), Some("bm25"));
    assert_eq!(meta["intent_filter"]["was_filtered"].as_bool(), Some(true));
    let orig = meta["intent_filter"]["original_bytes"].as_u64().unwrap();
    let filt = meta["intent_filter"]["filtered_bytes"].as_u64().unwrap();
    assert!(orig > 15_000, "expected large converted page, got {orig}");
    assert!(
        filt * 2 < orig,
        "expected >=50% reduction (orig={orig}, filt={filt})"
    );
    let uri = meta["artifact_uri"]
        .as_str()
        .expect("artifact_uri")
        .to_string();
    assert!(uri.starts_with("aster://tool-output/web_fetch/"), "{uri}");

    // First BM25 search populates the bounded artifact chunk cache; second hits it
    // and must return byte-for-byte identical output.
    let bm25_cold = session
        .governed_tool(
            "search",
            serde_json::json!({
                "mode": "bm25",
                "query": "RL-ALPHA-429 Retry-After",
                "path": "aster://tool-output/web_fetch",
                "limit": 3,
                "context": 2,
            }),
        )
        .await
        .expect("bm25 cold");
    assert_eq!(bm25_cold.exit_code, 0, "{}", bm25_cold.output);
    assert!(
        bm25_cold.output.contains("RL-ALPHA-429"),
        "{}",
        bm25_cold.output
    );
    assert!(bm25_cold.output.contains(&uri), "{}", bm25_cold.output);
    assert_eq!(
        bm25_cold.metadata.as_ref().unwrap()["cache_hits"].as_u64(),
        Some(0)
    );

    let bm25_warm = session
        .governed_tool(
            "search",
            serde_json::json!({
                "mode": "bm25",
                "query": "RL-ALPHA-429 Retry-After",
                "path": "aster://tool-output/web_fetch",
                "limit": 3,
                "context": 2,
            }),
        )
        .await
        .expect("bm25 warm");
    assert_eq!(bm25_warm.exit_code, 0, "{}", bm25_warm.output);
    assert_eq!(
        bm25_warm.output, bm25_cold.output,
        "cached artifact BM25 search must match cold search byte-for-byte"
    );
    assert_eq!(
        bm25_warm.metadata.as_ref().unwrap()["cache_hits"].as_u64(),
        Some(1)
    );

    // Session-wide search across aster://tool-output also finds the web_fetch artifact.
    let bm25_all = session
        .governed_tool(
            "search",
            serde_json::json!({
                "mode": "bm25",
                "query": "RL-ALPHA-429",
                "path": "aster://tool-output",
            }),
        )
        .await
        .expect("bm25 all");
    assert_eq!(bm25_all.exit_code, 0, "{}", bm25_all.output);
    assert!(bm25_all.output.contains(&uri), "{}", bm25_all.output);

    // Exact line recovery via read without triggering any second HTTP fetch.
    let read_back = session
        .governed_tool(
            "read",
            serde_json::json!({
                "file_path": uri,
                "offset": 0,
                "limit": 400,
            }),
        )
        .await
        .expect("read retained web_fetch artifact");
    assert_eq!(read_back.exit_code, 0, "{}", read_back.output);
    assert!(
        read_back.output.contains("Platform API Reference"),
        "{}",
        read_back.output
    );
    assert_eq!(
        proxy_hits.load(Ordering::SeqCst),
        1,
        "artifact search and read must never re-fetch over HTTP"
    );

    session.close().await;
    agent.close().await;
    server_task.abort();
}

#[tokio::test]
async fn e2e_acl_compaction_config_drives_sessions_and_respects_precedence_overrides() {
    let workspace = tempfile::tempdir().expect("workspace");
    let store_dir = tempfile::tempdir().expect("store_dir");
    let store: Arc<dyn SessionStore> = Arc::new(
        FileSessionStore::new(store_dir.path())
            .await
            .expect("file store"),
    );

    let mut acl_det_config = CodeConfig::from_acl(
        r#"
        default_model = "fixture/deterministic"
        compaction {
          mode = "deterministic_snapshot"
          deterministic_snapshot_max_bytes = 1024
        }
        "#,
    )
    .expect("parse ACL compaction config");
    acl_det_config.providers = e2e_config().providers;
    acl_det_config.memory = e2e_config().memory;

    // 1) ACL default drives a bare SessionOptions session with 0 LLM compaction calls.
    let agent_det = Agent::from_config(acl_det_config)
        .await
        .expect("agent from ACL");
    let zero_client = Arc::new(ScriptedZeroCompactLlmClient::new(
        vec![ScriptedZeroCompactLlmClient::text_response(
            "Done turn 1.",
            120,
        )],
        "Done follow-up.",
        120,
    ));
    let session_a = agent_det
        .session_builder(workspace.path().display().to_string())
        .options(
            SessionOptions::new()
                .with_session_id("e2e-acl-det-a")
                .with_session_store(Arc::clone(&store))
                .with_llm_client(Arc::clone(&zero_client) as Arc<dyn LlmClient>)
                .with_planning_mode(PlanningMode::Disabled)
                .with_auto_delegation_enabled(false)
                .with_manual_delegation_enabled(false)
                .with_continuation(false),
        )
        .build()
        .await
        .expect("session A");
    let _ = drain_turn(
        &session_a,
        "Goal: keep ACL deterministic compaction active.",
    )
    .await;
    session_a
        .compact_conversation(Some("ACL default check"))
        .await
        .expect("ACL-driven deterministic compact");
    assert_eq!(zero_client.complete_calls.load(Ordering::SeqCst), 0);
    assert_eq!(
        zero_client.compaction_prompts_seen.load(Ordering::SeqCst),
        0
    );
    session_a.save().await.expect("save session A");
    let saved_a = store
        .load("e2e-acl-det-a")
        .await
        .expect("load A")
        .expect("exists");
    assert_eq!(
        saved_a.config.compaction_mode,
        CompactionModeV1::DeterministicSnapshot
    );
    assert_eq!(saved_a.config.deterministic_snapshot_max_bytes, Some(1024));
    session_a.close().await;

    // 2) Explicit SessionOptions(Llm) overrides ACL DeterministicSnapshot (Explicit > ACL).
    let llm_client = Arc::new(
        ScriptedZeroCompactLlmClient::new(
            vec![ScriptedZeroCompactLlmClient::text_response("Turn B.", 120)],
            "Reply B.",
            120,
        )
        .allowing_llm_compaction(),
    );
    let session_b = agent_det
        .session_builder(workspace.path().display().to_string())
        .options(
            SessionOptions::new()
                .with_session_id("e2e-acl-override-b")
                .with_llm_client(Arc::clone(&llm_client) as Arc<dyn LlmClient>)
                .with_compaction_mode(CompactionModeV1::Llm)
                .with_planning_mode(PlanningMode::Disabled)
                .with_auto_delegation_enabled(false)
                .with_manual_delegation_enabled(false)
                .with_continuation(false),
        )
        .build()
        .await
        .expect("session B");
    let _ = drain_turn(&session_b, "Goal: verify explicit LLM override.").await;
    // Per-call snapshot budget on an Llm session without mode override fails closed.
    let cancel = CancellationToken::new();
    let bad = session_b
        .compact_conversation_with_options(
            None,
            None,
            Some(DeterministicSnapshotBudget::new(512).unwrap()),
            &cancel,
        )
        .await
        .expect_err("snapshot budget on Llm session must fail closed");
    assert!(matches!(
        bad,
        CodeError::SessionConfiguration {
            field: "deterministic_snapshot_max_bytes",
            ..
        }
    ));
    // Standard compact uses LLM because Explicit(Llm) overrode ACL(DeterministicSnapshot).
    session_b
        .compact_conversation(Some("LLM override check"))
        .await
        .expect("explicit LLM compact");
    assert_eq!(llm_client.compaction_prompts_seen.load(Ordering::SeqCst), 1);

    // Per-call DeterministicSnapshot override on an Llm session runs with 0 additional LLM calls.
    let _ = drain_turn(
        &session_b,
        "Follow-up before per-call deterministic compact.",
    )
    .await;
    let before = llm_client.compaction_prompts_seen.load(Ordering::SeqCst);
    session_b
        .compact_conversation_with_options(
            Some("Per-call deterministic override"),
            Some(CompactionModeV1::DeterministicSnapshot),
            Some(DeterministicSnapshotBudget::new(512).unwrap()),
            &cancel,
        )
        .await
        .expect("per-call deterministic compact");
    assert_eq!(
        llm_client.compaction_prompts_seen.load(Ordering::SeqCst),
        before
    );
    session_b.close().await;
    agent_det.close().await;

    // 3) Persisted session mode wins over changed ACL on resume (Persisted > ACL).
    let mut acl_llm_config = CodeConfig::from_acl(
        r#"
        default_model = "fixture/deterministic"
        compaction { mode = "llm" }
        "#,
    )
    .expect("parse ACL llm config");
    acl_llm_config.providers = e2e_config().providers;
    acl_llm_config.memory = e2e_config().memory;
    let agent_llm = Agent::from_config(acl_llm_config)
        .await
        .expect("agent llm ACL");
    let resume_zero_client = Arc::new(ScriptedZeroCompactLlmClient::new(vec![], "Resumed.", 120));
    let resumed_a = agent_llm
        .resume_session_async(
            "e2e-acl-det-a",
            SessionOptions::new()
                .with_session_id("e2e-acl-det-a")
                .with_session_store(Arc::clone(&store))
                .with_llm_client(Arc::clone(&resume_zero_client) as Arc<dyn LlmClient>)
                .with_planning_mode(PlanningMode::Disabled)
                .with_auto_delegation_enabled(false)
                .with_manual_delegation_enabled(false)
                .with_continuation(false),
        )
        .await
        .expect("resume session A under LLM ACL");
    let _ = drain_turn(&resumed_a, "Check resumed mode survives ACL change.").await;
    resumed_a
        .compact_conversation(Some("Post-resume persisted check"))
        .await
        .expect("persisted deterministic mode wins over ACL llm");
    assert_eq!(resume_zero_client.complete_calls.load(Ordering::SeqCst), 0);
    assert_eq!(
        resume_zero_client
            .compaction_prompts_seen
            .load(Ordering::SeqCst),
        0
    );
    resumed_a.close().await;
    agent_llm.close().await;
}

#[tokio::test]
async fn e2e_session_options_reject_invalid_deterministic_snapshot_budget_fail_closed() {
    let workspace = tempfile::tempdir().expect("workspace");
    let client = Arc::new(ScriptedZeroCompactLlmClient::new(vec![], "ok", 100));
    let agent = Agent::from_config(e2e_config()).await.expect("agent");

    for bad_bytes in [0usize, 128, 65_536] {
        let opts = SessionOptions::new()
            .with_llm_client(Arc::clone(&client) as Arc<dyn LlmClient>)
            .with_compaction_mode(CompactionModeV1::DeterministicSnapshot)
            .with_deterministic_snapshot_max_bytes(bad_bytes);
        let err = match agent
            .session_builder(workspace.path().display().to_string())
            .options(opts)
            .build()
            .await
        {
            Ok(_) => panic!("expected invalid budget {bad_bytes} to fail closed"),
            Err(err) => err,
        };
        assert!(
            matches!(
                err,
                CodeError::SessionConfiguration {
                    field: "deterministic_snapshot_max_bytes",
                    ..
                }
            ),
            "unexpected error for {bad_bytes}: {err:?}"
        );
    }
    agent.close().await;
}
