//! Regression and end-to-end tests for Issue #373:
//!
//! 1. Parent `task` / `verification` delegation must not be cut off by leaf
//!    `tool_timeout_ms` while a child `bash` command runs with an explicit
//!    `timeout` larger than `tool_timeout_ms`.
//! 2. Mid-flight cancellation under `ProcessHostBashSandbox` (where descendant
//!    effects are genuinely uncertain) must remain strictly fail-closed with
//!    `AgentEvent::ToolEffectUnresolved`.
//! 3. Cancelling a `task` whose child effects settled completely must NOT
//!    manufacture a spurious `ToolEffectUnresolved` lock on the parent session.

#![cfg(unix)]

use std::collections::HashMap;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};

use anyhow::Result;
use aster_core::config::{CodeConfig, ModelConfig, ModelModalities, ProviderConfig};
use aster_core::llm::{
    ContentBlock, LlmClient, LlmResponse, Message, StreamEvent, TokenUsage, ToolDefinition,
};
use aster_core::permissions::PermissionPolicy;
use aster_core::sandbox::ProcessHostBashSandbox;
use aster_core::{Agent, AgentEvent, PlanningMode, SessionOptions};
use async_trait::async_trait;
use tokio::sync::mpsc;
use tokio_util::sync::CancellationToken;

fn offline_config() -> CodeConfig {
    CodeConfig {
        default_model: Some("fixture/verify".into()),
        providers: vec![ProviderConfig {
            protocol: None,
            name: "fixture".into(),
            api_key: Some("offline".into()),
            base_url: None,
            headers: HashMap::new(),
            session_id_header: None,
            models: vec![ModelConfig {
                id: "verify".into(),
                name: "Verify".into(),
                family: "fixture".into(),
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
        ..Default::default()
    }
}

fn allow_all_test_tools() -> PermissionPolicy {
    PermissionPolicy::new()
        .allow("task(*)")
        .allow("bash(*)")
        .allow("write(*)")
        .allow("read(*)")
}

/// Scripted model that plays both parent and child roles based on the tool
/// catalog offered to each turn:
/// - Parent (sees `task` tool): delegates a `verification` task, then finishes
///   (or runs a follow-up `write` on turn 2 to prove the session is unlocked).
/// - Child (no `task` tool): runs the configured child bash command, then replies.
struct VerificationDelegationClient {
    child_command: String,
    child_timeout_ms: u64,
    parent_turns: AtomicUsize,
    child_turns: AtomicUsize,
}

#[async_trait]
impl LlmClient for VerificationDelegationClient {
    async fn complete(
        &self,
        messages: &[Message],
        _system: Option<&str>,
        tools: &[ToolDefinition],
    ) -> Result<LlmResponse> {
        let is_parent = tools.iter().any(|t| t.name == "task");
        let has_tool_result = messages.iter().any(|m| {
            m.content
                .iter()
                .any(|b| matches!(b, ContentBlock::ToolResult { .. }))
        });
        let latest_user = messages
            .iter()
            .rev()
            .find(|m| m.role == "user")
            .map(Message::text)
            .unwrap_or_default();

        if is_parent {
            let turn = self.parent_turns.fetch_add(1, Ordering::SeqCst);
            if latest_user.contains("FOLLOWUP_WRITE") {
                if messages.iter().rev().take(2).any(|m| {
                    m.content
                        .iter()
                        .any(|b| matches!(b, ContentBlock::ToolResult { .. }))
                }) {
                    return Ok(text_response("FOLLOWUP_WRITE_DONE"));
                }
                return Ok(tool_response(
                    format!("write-{turn}"),
                    "write",
                    serde_json::json!({
                        "file_path": "after_verify.txt",
                        "content": "unlocked\n"
                    }),
                ));
            }
            if !has_tool_result {
                return Ok(tool_response(
                    "auto-task".to_string(),
                    "task",
                    serde_json::json!({
                        "tasks": [{
                            "agent": "verification",
                            "description": "run verification test suite",
                            "prompt": "Run the verification command and report the result."
                        }]
                    }),
                ));
            }
            return Ok(text_response("PARENT_VERIFIED_DONE"));
        }

        let child_turn = self.child_turns.fetch_add(1, Ordering::SeqCst);
        if !has_tool_result {
            return Ok(tool_response(
                format!("child-bash-{child_turn}"),
                "bash",
                serde_json::json!({
                    "command": self.child_command,
                    "timeout": self.child_timeout_ms,
                }),
            ));
        }
        Ok(text_response("CHILD_VERIFICATION_COMPLETE"))
    }

    async fn complete_streaming(
        &self,
        messages: &[Message],
        system: Option<&str>,
        tools: &[ToolDefinition],
        _cancel_token: CancellationToken,
    ) -> Result<mpsc::Receiver<StreamEvent>> {
        let response = self.complete(messages, system, tools).await?;
        Ok(response_to_stream(response))
    }
}

fn text_response(text: &str) -> LlmResponse {
    LlmResponse {
        message: Message {
            role: "assistant".into(),
            content: vec![ContentBlock::Text {
                text: text.to_string(),
            }],
            reasoning_content: None,
            transcript_text: None,
            transcript_visibility: Default::default(),
        },
        usage: TokenUsage::default(),
        stop_reason: Some("end_turn".into()),
        meta: None,
        token_logprobs: Vec::new(),
    }
}

fn tool_response(id: String, name: &str, input: serde_json::Value) -> LlmResponse {
    LlmResponse {
        message: Message {
            role: "assistant".into(),
            content: vec![ContentBlock::ToolUse {
                id,
                name: name.to_string(),
                input,
            }],
            reasoning_content: None,
            transcript_text: None,
            transcript_visibility: Default::default(),
        },
        usage: TokenUsage::default(),
        stop_reason: Some("tool_use".into()),
        meta: None,
        token_logprobs: Vec::new(),
    }
}

fn response_to_stream(response: LlmResponse) -> mpsc::Receiver<StreamEvent> {
    let (tx, rx) = mpsc::channel(8);
    tokio::spawn(async move {
        let _ = tx.send(StreamEvent::Done(response)).await;
    });
    rx
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn verification_child_bash_exceeding_parent_tool_timeout_settles_cleanly_without_locking_session(
) {
    let workspace = tempfile::tempdir().expect("temp workspace");
    let client = Arc::new(VerificationDelegationClient {
        // Takes 350ms (> 150ms session tool_timeout_ms) with explicit 5000ms bash timeout.
        child_command: "sleep 0.35 && echo VERIFY_OK".to_string(),
        child_timeout_ms: 5_000,
        parent_turns: AtomicUsize::new(0),
        child_turns: AtomicUsize::new(0),
    });
    let agent = Agent::from_config(offline_config()).await.expect("agent");

    let sandbox = Arc::new(ProcessHostBashSandbox::new(
        workspace.path().to_path_buf(),
        None,
    ));
    let mut opts = SessionOptions::new()
        .with_llm_client(client)
        .with_tool_timeout(150)
        .with_planning_mode(PlanningMode::Disabled)
        .with_continuation(false)
        .with_completion_policy(aster_core::harness_loop::CompletionPolicy::Advisory)
        .with_permission_policy(allow_all_test_tools())
        .with_sandbox_handle(sandbox)
        .with_manual_delegation_enabled(true);
    opts.max_execution_time_ms = Some(30_000);

    let session = agent
        .session_async(workspace.path().to_str().unwrap(), Some(opts))
        .await
        .expect("session");

    let (mut rx, handle) = session
        .stream("Run verification", None)
        .await
        .expect("stream start");
    let mut saw_end = false;
    let mut task_output = String::new();
    let mut end_text = String::new();
    while let Some(event) = rx.recv().await {
        match event {
            AgentEvent::ToolEnd { name, output, .. } if name == "task" => {
                task_output = output;
            }
            AgentEvent::ToolEffectUnresolved { error } => {
                panic!("unexpected ToolEffectUnresolved: {error}");
            }
            AgentEvent::End { text, .. } => {
                saw_end = true;
                end_text = text;
            }
            _ => {}
        }
    }
    handle.await.expect("join");
    assert!(saw_end, "turn must complete with AgentEvent::End");
    assert!(
        !task_output.contains("timed out"),
        "parent task must not time out at 150ms: {task_output}"
    );
    assert!(
        end_text.contains("PARENT_VERIFIED_DONE"),
        "unexpected final text: {end_text}"
    );

    // Prove the session is NOT locked: a follow-up mutating `write` succeeds.
    let (mut rx2, handle2) = session
        .stream("FOLLOWUP_WRITE", None)
        .await
        .expect("follow-up stream");
    let mut followup_end = false;
    while let Some(event) = rx2.recv().await {
        match event {
            AgentEvent::ToolEffectUnresolved { error } => {
                panic!("follow-up turn must not be locked: {error}");
            }
            AgentEvent::End { .. } => followup_end = true,
            _ => {}
        }
    }
    handle2.await.expect("join 2");
    assert!(followup_end, "follow-up turn must complete cleanly");
    assert_eq!(
        std::fs::read_to_string(workspace.path().join("after_verify.txt"))
            .expect("after_verify.txt must be written"),
        "unlocked\n"
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn verification_child_bash_cancelled_mid_flight_under_process_host_stays_fail_closed() {
    let workspace = tempfile::tempdir().expect("temp workspace");
    let marker = workspace.path().join("started.txt");
    let client = Arc::new(VerificationDelegationClient {
        child_command: "printf started > started.txt && sleep 30".to_string(),
        child_timeout_ms: 30_000,
        parent_turns: AtomicUsize::new(0),
        child_turns: AtomicUsize::new(0),
    });
    let agent = Agent::from_config(offline_config()).await.expect("agent");

    let sandbox = Arc::new(ProcessHostBashSandbox::new(
        workspace.path().to_path_buf(),
        None,
    ));
    let mut opts = SessionOptions::new()
        .with_llm_client(client)
        .with_tool_timeout(120_000)
        .with_planning_mode(PlanningMode::Disabled)
        .with_continuation(false)
        .with_permission_policy(allow_all_test_tools())
        .with_sandbox_handle(sandbox)
        .with_manual_delegation_enabled(true);
    opts.max_execution_time_ms = Some(60_000);

    let session = agent
        .session_async(workspace.path().to_str().unwrap(), Some(opts))
        .await
        .expect("session");

    let run = session
        .stream_with_run("Run long verification", None)
        .await
        .expect("stream_with_run");
    let cancel_handle = run.run.clone();
    let marker_watch = marker.clone();
    let canceller = tokio::spawn(async move {
        let deadline = Instant::now() + Duration::from_secs(10);
        while !marker_watch.exists() && Instant::now() < deadline {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        assert!(marker_watch.exists(), "child bash must start before cancel");
        if let Some(handle) = cancel_handle {
            assert!(handle.cancel().await, "cancel request must be acknowledged");
        }
    });

    let mut rx = run.events;
    let mut saw_unresolved_or_cancelled = false;
    while let Some(event) = rx.recv().await {
        if matches!(
            event,
            AgentEvent::ToolEffectUnresolved { .. } | AgentEvent::Error { .. }
        ) {
            saw_unresolved_or_cancelled = true;
        }
    }
    let _ = canceller.await;
    let _ = run.worker.await;

    // Next turn attempting a mutating write MUST fail closed because the
    // process-host child bash was killed mid-flight with uncertain effects.
    let (mut rx2, handle2) = session
        .stream("FOLLOWUP_WRITE", None)
        .await
        .expect("follow-up stream");
    let mut followup_unresolved = false;
    let mut followup_write_locked = false;
    while let Some(event) = rx2.recv().await {
        match event {
            AgentEvent::ToolEffectUnresolved { .. } => followup_unresolved = true,
            AgentEvent::ToolEnd { name, output, .. }
                if name == "write" && output.contains("tool_effect_unresolved") =>
            {
                followup_write_locked = true;
            }
            _ => {}
        }
    }
    let _ = handle2.await;
    assert!(
        followup_unresolved || followup_write_locked || saw_unresolved_or_cancelled,
        "mid-flight process-host cancellation must stay fail-closed"
    );
    assert!(
        !workspace.path().join("after_verify.txt").exists(),
        "locked session must refuse mutating writes until reconciled"
    );
}

struct CleanCancelReadOnlyClient {
    entered: Arc<tokio::sync::Notify>,
    child_cancelled: Arc<AtomicBool>,
}

#[async_trait]
impl LlmClient for CleanCancelReadOnlyClient {
    async fn complete(
        &self,
        messages: &[Message],
        _system: Option<&str>,
        tools: &[ToolDefinition],
    ) -> Result<LlmResponse> {
        let is_parent = tools.iter().any(|t| t.name == "task");
        let is_followup = messages
            .iter()
            .any(|m| m.role == "user" && m.text().contains("FOLLOWUP_WRITE"));
        if is_parent {
            if is_followup {
                let has_write_result = messages.iter().rev().take(2).any(|m| {
                    m.content
                        .iter()
                        .any(|b| matches!(b, ContentBlock::ToolResult { .. }))
                });
                if has_write_result {
                    return Ok(text_response("FOLLOWUP_CLEAN_OK"));
                }
                return Ok(tool_response(
                    "followup-write".to_string(),
                    "write",
                    serde_json::json!({
                        "file_path": "clean_after_cancel.txt",
                        "content": "clean\n"
                    }),
                ));
            }
            return Ok(tool_response(
                "delegate-explore".to_string(),
                "task",
                serde_json::json!({
                    "agent": "explore",
                    "description": "read-only exploration",
                    "prompt": "Explore the workspace."
                }),
            ));
        }
        Ok(text_response("CHILD_SHOULD_HAVE_BEEN_CANCELLED"))
    }

    async fn complete_cancellable(
        &self,
        messages: &[Message],
        system: Option<&str>,
        tools: &[ToolDefinition],
        cancellation: CancellationToken,
    ) -> Result<LlmResponse> {
        let is_parent = tools.iter().any(|t| t.name == "task");
        if !is_parent {
            struct CancelGuard(Arc<AtomicBool>);
            impl Drop for CancelGuard {
                fn drop(&mut self) {
                    self.0.store(true, Ordering::SeqCst);
                }
            }
            let _guard = CancelGuard(Arc::clone(&self.child_cancelled));
            self.entered.notify_one();
            cancellation.cancelled().await;
            anyhow::bail!("child model call cancelled cleanly");
        }
        self.complete(messages, system, tools).await
    }

    async fn complete_streaming(
        &self,
        messages: &[Message],
        system: Option<&str>,
        tools: &[ToolDefinition],
        cancellation: CancellationToken,
    ) -> Result<mpsc::Receiver<StreamEvent>> {
        let response = self
            .complete_cancellable(messages, system, tools, cancellation)
            .await?;
        Ok(response_to_stream(response))
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn cancelled_task_with_cleanly_settled_child_effects_does_not_lock_session() {
    let workspace = tempfile::tempdir().expect("temp workspace");
    let entered = Arc::new(tokio::sync::Notify::new());
    let child_cancelled = Arc::new(AtomicBool::new(false));
    let client = Arc::new(CleanCancelReadOnlyClient {
        entered: Arc::clone(&entered),
        child_cancelled: Arc::clone(&child_cancelled),
    });
    let agent = Agent::from_config(offline_config()).await.expect("agent");

    let opts = SessionOptions::new()
        .with_llm_client(client)
        .with_planning_mode(PlanningMode::Disabled)
        .with_continuation(false)
        .with_completion_policy(aster_core::harness_loop::CompletionPolicy::Advisory)
        .with_permission_policy(allow_all_test_tools())
        .with_manual_delegation_enabled(true);
    let session = agent
        .session_async(workspace.path().to_str().unwrap(), Some(opts))
        .await
        .expect("session");

    let run = session
        .stream_with_run("Start explore task", None)
        .await
        .expect("stream_with_run");
    let cancel_handle = run.run.clone();
    let canceller = tokio::spawn(async move {
        tokio::time::timeout(Duration::from_secs(5), entered.notified())
            .await
            .expect("child model call must start");
        if let Some(handle) = cancel_handle {
            assert!(handle.cancel().await, "cancel request must be acknowledged");
        }
    });

    let mut rx = run.events;
    tokio::time::timeout(Duration::from_secs(15), async {
        while let Some(event) = rx.recv().await {
            if let AgentEvent::ToolEffectUnresolved { error } = event {
                panic!(
                    "cleanly settled cancelled task must not emit ToolEffectUnresolved: {error}"
                );
            }
        }
    })
    .await
    .expect("test3 turn1 must not hang");
    let _ = canceller.await;
    let _ = run.worker.await;
    assert!(
        child_cancelled.load(Ordering::SeqCst),
        "child must have observed cancellation"
    );

    // Follow-up mutating write must succeed without any spurious lock.
    let (mut rx2, handle2) = session
        .stream("FOLLOWUP_WRITE", None)
        .await
        .expect("follow-up stream");
    let mut followup_end = false;
    tokio::time::timeout(Duration::from_secs(15), async {
        while let Some(event) = rx2.recv().await {
            match event {
                AgentEvent::ToolEffectUnresolved { error } => {
                    panic!("follow-up turn must not be locked after clean task cancel: {error}");
                }
                AgentEvent::End { .. } => followup_end = true,
                _ => {}
            }
        }
    })
    .await
    .expect("test3 turn2 must not hang");
    handle2.await.expect("join 2");
    assert!(followup_end, "follow-up turn must complete cleanly");
    assert_eq!(
        std::fs::read_to_string(workspace.path().join("clean_after_cancel.txt"))
            .expect("clean_after_cancel.txt must be written"),
        "clean\n"
    );
}
