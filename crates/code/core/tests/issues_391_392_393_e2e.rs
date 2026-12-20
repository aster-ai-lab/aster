//! End-to-end integration tests for GitHub Issues #391, #392, and #393:
//! - #391: Turn-0 auto-delegation strips host protocol framing and skips implicit
//!   `verification` on an empty ledger; `Bash(@mutating)` blocks workspace writes
//!   under read-only verification policies without polluting the workspace.
//! - #392: Unambiguous tool byproducts (`*.FCBak`, `*.FCBak<n>`, `__pycache__/*.pyc`,
//!   `.DS_Store`, `.*.swp`, `*~`) never reopen the completion gate, while user
//!   `*.bak` files remain tracked; unbound-mutation guidance forbids writing fake
//!   `effect_digest` reports; `CompletionGateContinued` projects on the wire.
//! - #393: Non-Git workspaces capture immutable first-edit `baseline_file` snapshots
//!   across `edit`, `write`, and `patch`, and preserve `## Session file changes`
//!   plus readable original `baseline_file` bytes across repeated manual `/compact`
//!   calls and cold session reload/resume.

use aster_core::config::{CodeConfig, ModelConfig, ModelModalities, ProviderConfig};
use aster_core::harness_loop::CompletionPolicy;
use aster_core::llm::{
    ContentBlock, LlmClient, LlmResponse, Message, StreamEvent, TokenUsage, ToolDefinition,
};
use aster_core::permissions::PermissionPolicy;
use aster_core::store::{FileSessionStore, MemorySessionStore, SessionStore};
use aster_core::{Agent, AgentEvent, CompactionModeV1, PlanningMode, SessionOptions};
use std::collections::{HashMap, VecDeque};
use std::sync::{Arc, Mutex};
use tokio::sync::mpsc;
use tokio_util::sync::CancellationToken;

const DENY_MUTATING_BASH_RULE: &str = "Bash(@mutating)";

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

struct ScriptedLlmClient {
    scripted: Mutex<VecDeque<LlmResponse>>,
    default_reply: String,
}

impl ScriptedLlmClient {
    fn new(scripted: Vec<LlmResponse>, default_reply: &str) -> Self {
        Self {
            scripted: Mutex::new(scripted.into()),
            default_reply: default_reply.to_string(),
        }
    }

    fn text(reply: &str) -> LlmResponse {
        LlmResponse {
            message: Message::assistant(reply),
            usage: TokenUsage {
                prompt_tokens: 120,
                completion_tokens: 16,
                total_tokens: 136,
                cache_read_tokens: None,
                cache_write_tokens: None,
            },
            stop_reason: Some("end_turn".to_string()),
            token_logprobs: Vec::new(),
            meta: None,
        }
    }

    fn tool(id: &str, name: &str, input: serde_json::Value) -> LlmResponse {
        LlmResponse {
            message: Message {
                role: "assistant".to_string(),
                content: vec![ContentBlock::ToolUse {
                    id: id.to_string(),
                    name: name.to_string(),
                    input,
                }],
                reasoning_content: None,
                transcript_text: None,
                transcript_visibility: Default::default(),
            },
            usage: TokenUsage {
                prompt_tokens: 140,
                completion_tokens: 24,
                total_tokens: 164,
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
impl LlmClient for ScriptedLlmClient {
    async fn complete(
        &self,
        _messages: &[Message],
        _system: Option<&str>,
        _tools: &[ToolDefinition],
    ) -> anyhow::Result<LlmResponse> {
        Ok(Self::text(&self.default_reply))
    }

    async fn complete_streaming(
        &self,
        _messages: &[Message],
        _system: Option<&str>,
        _tools: &[ToolDefinition],
        _cancel: CancellationToken,
    ) -> anyhow::Result<mpsc::Receiver<StreamEvent>> {
        let resp = self
            .scripted
            .lock()
            .unwrap()
            .pop_front()
            .unwrap_or_else(|| Self::text(&self.default_reply));
        let (tx, rx) = mpsc::channel(16);
        tokio::spawn(async move {
            for block in &resp.message.content {
                match block {
                    ContentBlock::Text { text } if !text.is_empty() => {
                        let _ = tx.send(StreamEvent::TextDelta(text.clone())).await;
                    }
                    ContentBlock::ToolUse { id, name, input } => {
                        let _ = tx
                            .send(StreamEvent::ToolUseStart {
                                id: id.clone(),
                                name: name.clone(),
                            })
                            .await;
                        let _ = tx
                            .send(StreamEvent::ToolUseInputDelta {
                                id: Some(id.clone()),
                                delta: input.to_string(),
                            })
                            .await;
                    }
                    _ => {}
                }
            }
            let _ = tx.send(StreamEvent::Done(resp)).await;
        });
        Ok(rx)
    }
}

async fn drain_turn(session: &aster_core::AgentSession, prompt: &str) -> Vec<AgentEvent> {
    let (mut rx, handle) = session.stream(prompt, None).await.expect("start stream");
    let mut events = Vec::new();
    while let Some(ev) = rx.recv().await {
        let done = matches!(ev, AgentEvent::End { .. } | AgentEvent::Error { .. });
        events.push(ev);
        if done {
            break;
        }
    }
    let _ = handle.await;
    events
}

#[tokio::test]
async fn e2e_391_turn_zero_host_protocol_skips_verification_and_specialty_policy_blocks_mutating_bash(
) {
    let workspace = tempfile::tempdir().expect("workspace");
    let store: Arc<dyn SessionStore> = Arc::new(MemorySessionStore::new());
    let client = Arc::new(ScriptedLlmClient::new(
        vec![ScriptedLlmClient::text("Ready to inspect audio input.")],
        "Done.",
    ));
    let agent = Agent::from_config(e2e_config()).await.expect("agent");
    let session = agent
        .session_builder(workspace.path().display().to_string())
        .options(
            SessionOptions::new()
                .with_session_id("e2e-391-turn0")
                .with_session_store(Arc::clone(&store))
                .with_llm_client(Arc::clone(&client) as Arc<dyn LlmClient>)
                .with_permission_policy(
                    PermissionPolicy::new().allow_all(&["read", "search", "bash", "task"]),
                )
                .with_allow_process_host_sandbox(true)
                .with_auto_delegation_enabled(true)
                .with_planning_mode(PlanningMode::Disabled)
                .with_continuation(false),
        )
        .build()
        .await
        .expect("build turn-0 session");

    let events = drain_turn(
        &session,
        "Transcribe the SATB chorale in `/app/audio/task.mp3` into `/app/score.musicxml`.\n\n\
         ## Host execution protocol:\n\
         test -f /app/score.musicxml\n\
         @verification verify output",
    )
    .await;
    assert!(
        events.iter().any(|e| matches!(e, AgentEvent::End { .. })),
        "expected End event: {events:?}"
    );
    let facts = aster_core::fact_control::read_workspace_facts(workspace.path(), "e2e-391-turn0")
        .expect("read facts");
    assert!(
        !facts.iter().any(|f| f.kind == "tool.result"),
        "Turn-0 clean workspace must not launch auto-task(verification): {facts:?}"
    );
    session.close().await;

    // Verify Bash(@mutating) blocks file-mutating shell commands on a verification-like policy
    // while keeping read-only checks allowed.
    let verifier_policy = PermissionPolicy::new()
        .allow_all(&["read", "search", "bash"])
        .deny_all(&["write", "edit", "patch", DENY_MUTATING_BASH_RULE]);
    let verifier_session = agent
        .session_builder(workspace.path().display().to_string())
        .options(
            SessionOptions::new()
                .with_session_id("e2e-391-verifier-bash")
                .with_llm_client(Arc::clone(&client) as Arc<dyn LlmClient>)
                .with_permission_policy(verifier_policy)
                .with_allow_process_host_sandbox(true)
                .with_planning_mode(PlanningMode::Disabled)
                .with_continuation(false),
        )
        .build()
        .await
        .expect("build verifier session");

    std::fs::write(workspace.path().join("present.txt"), "ok\n").expect("seed file");
    let ro = verifier_session
        .governed_tool(
            "bash",
            serde_json::json!({"command": "test -f present.txt"}),
        )
        .await
        .expect("read-only bash");
    assert_eq!(
        ro.exit_code, 0,
        "read-only bash must succeed: {}",
        ro.output
    );

    for mutating in [
        "echo polluted > ghost.txt",
        "touch ghost.txt",
        "bash -c 'echo polluted > ghost.txt'",
    ] {
        let denied = verifier_session
            .governed_tool("bash", serde_json::json!({"command": mutating}))
            .await;
        if let Ok(out) = denied {
            assert_ne!(
                out.exit_code, 0,
                "mutating bash '{mutating}' must be denied: {}",
                out.output
            );
        }
    }
    assert!(
        !workspace.path().join("ghost.txt").exists(),
        "denied verification bash must never create workspace files"
    );

    verifier_session.close().await;
    agent.close().await;
}

#[tokio::test]
async fn e2e_392_byproducts_do_not_reopen_completion_gate_and_fake_digest_forbidden() {
    let workspace = tempfile::tempdir().expect("workspace");
    let client = Arc::new(ScriptedLlmClient::new(
        vec![
            ScriptedLlmClient::tool(
                "c1",
                "write",
                serde_json::json!({
                    "file_path": "answer.py",
                    "content": "def solve():\n    return 42\n"
                }),
            ),
            // Verification command proves answer.py while emitting FreeCAD, Python, macOS,
            // and editor backup/swap byproducts that must NOT dirty the completion gate.
            ScriptedLlmClient::tool(
                "c2",
                "bash",
                serde_json::json!({
                    "command": "test -f answer.py && python3 -c \"import pathlib; pathlib.Path('answer_base.FCBak').write_text('b'); pathlib.Path('answer_edit.FCBak1').write_text('b'); pathlib.Path('__pycache__').mkdir(exist_ok=True); pathlib.Path('__pycache__/answer.cpython-312.pyc').write_bytes(b'0'); pathlib.Path('.DS_Store').write_bytes(b'0'); pathlib.Path('.answer.py.swp').write_bytes(b'0'); pathlib.Path('answer.py~').write_text('~')\""
                }),
            ),
            ScriptedLlmClient::text("Implemented and verified answer.py."),
        ],
        "Done.",
    ));
    let agent = Agent::from_config(e2e_config()).await.expect("agent");
    let session = agent
        .session_builder(workspace.path().display().to_string())
        .options(
            SessionOptions::new()
                .with_session_id("e2e-392-byproducts")
                .with_llm_client(Arc::clone(&client) as Arc<dyn LlmClient>)
                .with_permission_policy(
                    PermissionPolicy::new().allow_all(&["read", "write", "edit", "bash"]),
                )
                .with_allow_process_host_sandbox(true)
                .with_completion_policy(CompletionPolicy::ContractEnforced)
                .with_planning_mode(PlanningMode::Disabled)
                .with_auto_delegation_enabled(false)
                .with_manual_delegation_enabled(false)
                .with_continuation(false),
        )
        .build()
        .await
        .expect("build session");

    let events = drain_turn(&session, "Write and verify answer.py.").await;
    assert!(
        events.iter().any(|e| matches!(e, AgentEvent::End { .. })),
        "tool byproducts must not reopen completion gate: {events:?}"
    );
    assert!(
        !events.iter().any(|e| matches!(e, AgentEvent::Error { .. })),
        "unexpected gate failure on byproducts: {events:?}"
    );
    assert!(workspace.path().join("answer_base.FCBak").exists());
    assert!(workspace.path().join("answer_edit.FCBak1").exists());
    session.close().await;

    // Contrast: an unverified user `.bak` file MUST remain tracked and trigger the
    // completion gate with explicit anti-fake-digest guidance.
    let client_bak = Arc::new(ScriptedLlmClient::new(
        vec![
            ScriptedLlmClient::tool(
                "b1",
                "write",
                serde_json::json!({
                    "file_path": "backup.bak",
                    "content": "user backup deliverable\n"
                }),
            ),
            ScriptedLlmClient::text("Done writing backup.bak without running checks."),
        ],
        "Done.",
    ));
    let session_bak = agent
        .session_builder(workspace.path().display().to_string())
        .options(
            SessionOptions::new()
                .with_session_id("e2e-392-user-bak")
                .with_llm_client(Arc::clone(&client_bak) as Arc<dyn LlmClient>)
                .with_permission_policy(PermissionPolicy::new().allow_all(&["write"]))
                .with_completion_policy(CompletionPolicy::ContractEnforced)
                .with_planning_mode(PlanningMode::Disabled)
                .with_auto_delegation_enabled(false)
                .with_manual_delegation_enabled(false)
                .with_continuation(false),
        )
        .build()
        .await
        .expect("build bak session");

    let bak_events = drain_turn(&session_bak, "Create backup.bak.").await;
    let err_msg = bak_events
        .iter()
        .find_map(|e| match e {
            AgentEvent::Error { message } => Some(message.as_str()),
            _ => None,
        })
        .expect("unverified user backup.bak must trigger completion gate");
    assert!(err_msg.contains("backup.bak"), "{err_msg}");
    assert!(
        err_msg.contains("Never write effect_digest or a verification report into the workspace"),
        "gate message must forbid writing fake effect_digest files: {err_msg}"
    );

    // Wire-level check of AgentEvent::CompletionGateContinued telemetry event.
    let gate_event = AgentEvent::CompletionGateContinued {
        turn: 4,
        observation_digests: vec!["sha256:abc".to_string()],
        gate_continuation_count: 2,
    };
    let wire = serde_json::to_value(&gate_event).expect("serialize gate event");
    assert_eq!(wire["type"], "completion_gate_continued");
    assert_eq!(wire["turn"], 4);
    assert_eq!(wire["gate_continuation_count"], 2);
    assert_eq!(
        wire["observation_digests"],
        serde_json::json!(["sha256:abc"])
    );

    session_bak.close().await;
    agent.close().await;
}

fn find_file_change_row(summary: &str, rel_path: &str) -> serde_json::Value {
    summary
        .lines()
        .filter_map(|line| serde_json::from_str::<serde_json::Value>(line).ok())
        .find(|row| row["path"].as_str() == Some(rel_path))
        .unwrap_or_else(|| panic!("missing file change row for {rel_path} in:\n{summary}"))
}

#[tokio::test]
async fn e2e_393_non_git_write_edit_patch_preserve_immutable_baselines_across_manual_compact_and_resume(
) {
    let workspace = tempfile::tempdir().expect("non-git workspace");
    let store_dir = tempfile::tempdir().expect("store dir");
    let store: Arc<dyn SessionStore> = Arc::new(
        FileSessionStore::new(store_dir.path())
            .await
            .expect("file store"),
    );

    std::fs::create_dir_all(workspace.path().join("src")).expect("mkdir src");
    let orig_edit = "def alpha():\n    return 'orig_edit_v0'\n";
    let orig_write = "def beta():\n    return 'orig_write_v0'\n";
    let orig_patch = "line1\norig_patch_v0\nline3\n";
    std::fs::write(workspace.path().join("src/via_edit.py"), orig_edit).expect("seed edit");
    std::fs::write(workspace.path().join("src/via_write.py"), orig_write).expect("seed write");
    std::fs::write(workspace.path().join("src/via_patch.py"), orig_patch).expect("seed patch");

    let client = Arc::new(ScriptedLlmClient::new(
        vec![
            // Edit twice via `edit`
            ScriptedLlmClient::tool(
                "e1",
                "edit",
                serde_json::json!({
                    "file_path": "src/via_edit.py",
                    "old_string": "orig_edit_v0",
                    "new_string": "mid_edit_v1"
                }),
            ),
            ScriptedLlmClient::tool(
                "e2",
                "edit",
                serde_json::json!({
                    "file_path": "src/via_edit.py",
                    "old_string": "mid_edit_v1",
                    "new_string": "final_edit_v2"
                }),
            ),
            // Edit twice via `write`
            ScriptedLlmClient::tool(
                "w1",
                "write",
                serde_json::json!({
                    "file_path": "src/via_write.py",
                    "content": "def beta():\n    return 'mid_write_v1'\n"
                }),
            ),
            ScriptedLlmClient::tool(
                "w2",
                "write",
                serde_json::json!({
                    "file_path": "src/via_write.py",
                    "content": "def beta():\n    return 'final_write_v2'\n"
                }),
            ),
            // Edit twice via `patch`
            ScriptedLlmClient::tool(
                "p1",
                "patch",
                serde_json::json!({
                    "file_path": "src/via_patch.py",
                    "diff": "@@ -1,3 +1,3 @@\n line1\n-orig_patch_v0\n+mid_patch_v1\n line3"
                }),
            ),
            ScriptedLlmClient::tool(
                "p2",
                "patch",
                serde_json::json!({
                    "file_path": "src/via_patch.py",
                    "diff": "@@ -1,3 +1,3 @@\n line1\n-mid_patch_v1\n+final_patch_v2\n line3"
                }),
            ),
            // Create a brand-new file during the session and edit it afterwards:
            // must NEVER fabricate a pre-session baseline_file from the model's draft.
            ScriptedLlmClient::tool(
                "n1",
                "write",
                serde_json::json!({
                    "file_path": "src/brand_new.py",
                    "content": "draft_v1 = True\n"
                }),
            ),
            ScriptedLlmClient::tool(
                "n2",
                "edit",
                serde_json::json!({
                    "file_path": "src/brand_new.py",
                    "old_string": "draft_v1",
                    "new_string": "draft_v2"
                }),
            ),
            ScriptedLlmClient::tool(
                "v1",
                "bash",
                serde_json::json!({
                    "command": "test -f src/via_edit.py && test -f src/via_write.py && test -f src/via_patch.py && test -f src/brand_new.py"
                }),
            ),
            ScriptedLlmClient::text("All three files updated and verified."),
        ],
        "Resumed and acknowledged.",
    ));

    let agent = Agent::from_config(e2e_config()).await.expect("agent");
    let session_id = format!("e2e-393-{}", uuid::Uuid::new_v4());
    let session = agent
        .session_builder(workspace.path().display().to_string())
        .options(
            SessionOptions::new()
                .with_session_id(session_id.clone())
                .with_session_store(Arc::clone(&store))
                .with_llm_client(Arc::clone(&client) as Arc<dyn LlmClient>)
                .with_compaction_mode(CompactionModeV1::DeterministicSnapshot)
                .with_permission_policy(
                    PermissionPolicy::new().allow_all(&["read", "write", "edit", "patch", "bash"]),
                )
                .with_allow_process_host_sandbox(true)
                .with_planning_mode(PlanningMode::Disabled)
                .with_auto_delegation_enabled(false)
                .with_manual_delegation_enabled(false)
                .with_continuation(false),
        )
        .build()
        .await
        .expect("build session");

    let events = drain_turn(&session, "Update via_edit, via_write, and via_patch.").await;
    assert!(
        events.iter().any(|e| matches!(e, AgentEvent::End { .. })),
        "turn failed: {events:?}"
    );

    // 1) First manual /compact MUST project `## Session file changes` + immutable `baseline_file`
    //    for ALL THREE tools (edit, write, patch).
    session
        .compact_conversation(Some("Keep all three baselines"))
        .await
        .expect("first manual compact");

    let verify_compaction_summary = |summary: &str| {
        assert!(summary.contains("## Session file changes"), "{summary}");
        for (rel, expected_orig, expected_final_marker) in [
            ("src/via_edit.py", orig_edit, "final_edit_v2"),
            ("src/via_write.py", orig_write, "final_write_v2"),
            ("src/via_patch.py", orig_patch, "final_patch_v2"),
        ] {
            let row = find_file_change_row(summary, rel);
            let baseline_path = row["baseline_file"]
                .as_str()
                .unwrap_or_else(|| panic!("missing baseline_file for {rel}: {row}"));
            let baseline_bytes = std::fs::read_to_string(baseline_path)
                .unwrap_or_else(|e| panic!("unreadable baseline_file {baseline_path}: {e}"));
            assert_eq!(
                baseline_bytes, expected_orig,
                "baseline for {rel} must hold original v0 bytes, never post-edit bytes"
            );
            let live_bytes = std::fs::read_to_string(workspace.path().join(rel)).unwrap();
            assert!(live_bytes.contains(expected_final_marker), "{live_bytes}");
            assert_ne!(live_bytes, baseline_bytes);
        }
        let brand_new_row = find_file_change_row(summary, "src/brand_new.py");
        assert!(
            brand_new_row.get("baseline_file").is_none(),
            "session-created file edited later must never fabricate a baseline_file: {brand_new_row}"
        );
    };

    let facts_1 = aster_core::fact_control::read_workspace_facts(workspace.path(), &session_id)
        .expect("read facts 1");
    let summary_1 = facts_1
        .iter()
        .rev()
        .find(|f| f.kind == "compaction.done")
        .and_then(|f| f.payload["summary"].as_str())
        .expect("first compaction summary");
    verify_compaction_summary(summary_1);

    // 2) Save, close, reopen fresh Agent (simulating reload/resume), run a follow-up turn
    //    without touching the 3 files, and run a SECOND manual /compact.
    session.save().await.expect("save");
    session.close().await;
    agent.close().await;

    let reopened = Agent::from_config(e2e_config()).await.expect("reopen");
    let resumed = reopened
        .resume_session_async(
            &session_id,
            SessionOptions::new()
                .with_session_id(session_id.clone())
                .with_session_store(Arc::clone(&store))
                .with_llm_client(Arc::clone(&client) as Arc<dyn LlmClient>)
                .with_permission_policy(
                    PermissionPolicy::new().allow_all(&["read", "write", "edit", "patch", "bash"]),
                )
                .with_allow_process_host_sandbox(true)
                .with_planning_mode(PlanningMode::Disabled)
                .with_auto_delegation_enabled(false)
                .with_manual_delegation_enabled(false)
                .with_continuation(false),
        )
        .await
        .expect("resume");
    let _ = drain_turn(&resumed, "Compare against original baselines.").await;
    resumed
        .compact_conversation(Some("Second compaction after resume"))
        .await
        .expect("second manual compact after resume");

    let facts_2 = aster_core::fact_control::read_workspace_facts(workspace.path(), &session_id)
        .expect("read facts 2");
    let summary_2 = facts_2
        .iter()
        .rev()
        .find(|f| f.kind == "compaction.done")
        .and_then(|f| f.payload["summary"].as_str())
        .expect("second compaction summary");
    verify_compaction_summary(summary_2);

    resumed.close().await;
    reopened.close().await;
}
