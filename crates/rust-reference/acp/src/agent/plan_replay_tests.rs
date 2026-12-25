#![cfg(test)]

use super::*;
use aster_core::llm::{
    ContentBlock, LlmClient, LlmResponse, Message, StreamEvent, TokenUsage, ToolDefinition,
};
use aster_core::store::{MemorySessionStore, SessionStore};
use serde_json::{json, Value};
use std::sync::atomic::{AtomicUsize, Ordering};
use tokio::sync::mpsc;
use tokio::time::{timeout, Duration};
use tokio_util::compat::{TokioAsyncReadCompatExt, TokioAsyncWriteCompatExt};

#[derive(Default)]
struct PlanModel {
    calls: AtomicUsize,
}

#[async_trait::async_trait]
impl LlmClient for PlanModel {
    async fn complete(
        &self,
        _messages: &[Message],
        _: Option<&str>,
        tools: &[ToolDefinition],
    ) -> anyhow::Result<LlmResponse> {
        if self.calls.fetch_add(1, Ordering::SeqCst) == 0 {
            assert!(tools.iter().any(|tool| tool.name == "update_plan"));
            return Ok(LlmResponse {
                message: Message {
                    content: vec![ContentBlock::ToolUse {
                        id: "plan-call".into(),
                        name: "update_plan".into(),
                        input: json!({"plan":[
                            {"id":"pending","step":"Pending","status":"pending"},
                            {"id":"active","step":"Active","status":"in_progress"},
                            {"id":"done","step":"Done","status":"completed"},
                            {"id":"failed","step":"Failed","status":"failed"},
                            {"id":"skipped","step":"Skipped","status":"skipped"},
                            {"id":"cancelled","step":"Cancelled","status":"cancelled"}
                        ]}),
                    }],
                    ..Message::assistant("")
                },
                usage: TokenUsage::default(),
                stop_reason: None,
                token_logprobs: vec![],
                meta: None,
            });
        }
        Ok(LlmResponse {
            message: Message::assistant("Plan recorded"),
            usage: TokenUsage::default(),
            stop_reason: None,
            token_logprobs: vec![],
            meta: None,
        })
    }

    async fn complete_streaming(
        &self,
        _: &[Message],
        _: Option<&str>,
        _: &[ToolDefinition],
        _: tokio_util::sync::CancellationToken,
    ) -> anyhow::Result<mpsc::Receiver<StreamEvent>> {
        anyhow::bail!("non-streaming plan fixture")
    }
}

struct Host(mpsc::UnboundedSender<Value>);

#[async_trait::async_trait(?Send)]
impl acp::Client for Host {
    async fn ext_notification(&self, notification: acp::ExtNotification) -> acp::Result<()> {
        if notification.method.as_ref() == "aster/session_notification" {
            self.0
                .send(serde_json::from_str(notification.params.get()).unwrap())
                .unwrap();
        }
        Ok(())
    }

    async fn request_permission(
        &self,
        _: acp::RequestPermissionRequest,
    ) -> acp::Result<acp::RequestPermissionResponse> {
        Err(acp::Error::internal_error())
    }

    async fn session_notification(
        &self,
        notification: acp::SessionNotification,
    ) -> acp::Result<()> {
        self.0
            .send(serde_json::to_value(notification).unwrap())
            .unwrap();
        Ok(())
    }
}

fn accept_replay_goal(session: &AgentSession) {
    use aster_core::goal_control::{GoalCommandKindV1, GoalDefinitionCommandV1, GoalPlanCommandV1};
    use aster_core::planning::{AgentGoal, Complexity, ExecutionPlan, Task};

    let goal = session
        .apply_goal_definition(GoalDefinitionCommandV1 {
            kind: GoalCommandKindV1::Create,
            operation_id: "create".into(),
            goal_id: "ship".into(),
            session_id: session.session_id().into(),
            workspace: aster_core::workspace::WorkspaceServices::local(session.workspace())
                .workspace_ref()
                .clone(),
            goal: AgentGoal::new("Ship").with_criteria(vec!["Verified".into()]),
            non_goals: vec![],
            scope_fact_sequences: session.goal_scope_sequences().unwrap(),
            work_policy_digest: session.work_policy_digest().unwrap(),
            expected_goal_revision: None,
            expected_plan_revision: None,
            expected_goal_sequence: None,
            import_source: None,
        })
        .unwrap();
    let mut plan = ExecutionPlan::new("Ship", Complexity::Simple);
    plan.add_step(Task::new("verify", "Verify release").with_success_criteria("Verified"));
    let proposal = GoalPlanCommandV1 {
        kind: GoalCommandKindV1::ProposePlan,
        operation_id: "propose".into(),
        goal_id: goal.binding.goal_id,
        session_id: goal.binding.session_id,
        workspace: goal.binding.workspace,
        work_policy_digest: goal.binding.work_policy_digest,
        expected_goal_revision: goal.binding.goal_revision,
        expected_plan_revision: None,
        expected_goal_sequence: goal.goal_sequence,
        plan: Some(plan),
        proposal_sequence: None,
    };
    let proposed = session.apply_goal_plan(proposal.clone()).unwrap();
    session
        .apply_goal_plan(GoalPlanCommandV1 {
            kind: GoalCommandKindV1::AcceptPlan,
            operation_id: "accept".into(),
            expected_plan_revision: proposed.plan_revision,
            expected_goal_sequence: proposed.goal_sequence,
            plan: None,
            proposal_sequence: proposed.plan_fact_sequence,
            ..proposal
        })
        .unwrap();
}

#[tokio::test]
async fn load_replay_publishes_the_resumed_typed_plan() {
    exercise_plan_replay(false).await;
}

#[tokio::test]
async fn load_replay_prefers_an_unfinished_accepted_goal_over_the_run_checklist() {
    exercise_plan_replay(true).await;
}

async fn exercise_plan_replay(with_bound_goal: bool) {
    tokio::task::LocalSet::new()
        .run_until(async {
            let root = tempfile::tempdir().unwrap();
            let acp_root = tempfile::tempdir().unwrap();
            let launch = crate::agent::tests::test_launch(Some(root.path().join("sessions")));
            let store = Arc::new(MemorySessionStore::new());
            let core = Agent::from_config(aster_core::CodeConfig::default())
                .await
                .unwrap();
            let session = core
                .session_async(
                    root.path().display().to_string(),
                    Some(
                        SessionOptions::new()
                            .with_session_store(store.clone())
                            .with_auto_save(true)
                            .with_llm_client(Arc::new(PlanModel::default()))
                            .with_planning_mode(aster_core::PlanningMode::Disabled)
                            .with_permission_policy(
                                aster_core::permissions::PermissionPolicy::new()
                                    .allow("update_plan"),
                            ),
                    ),
                )
                .await
                .unwrap();
            let session = Arc::new(session);
            let core_session_id = session.session_id().to_string();
            let agent = Rc::new(AsterCodeAgent::new(launch));
            let (left, right) = tokio::io::duplex(64 * 1024);
            let (agent_read, agent_write) = tokio::io::split(left);
            let (client_read, client_write) = tokio::io::split(right);
            let (connection, agent_io) = acp::AgentSideConnection::new(
                agent.clone(),
                agent_write.compat_write(),
                agent_read.compat(),
                |future| {
                    tokio::task::spawn_local(future);
                },
            );
            agent.set_client(Rc::new(connection));
            let (sender, mut packets) = mpsc::unbounded_channel();
            let (client, client_io) = acp::ClientSideConnection::new(
                Host(sender),
                client_write.compat_write(),
                client_read.compat(),
                |future| {
                    tokio::task::spawn_local(future);
                },
            );
            let io = vec![
                tokio::task::spawn_local(async move {
                    let _ = agent_io.await;
                }),
                tokio::task::spawn_local(async move {
                    let _ = client_io.await;
                }),
            ];
            let client = Rc::new(client);
            let opened = acp::Agent::new_session(
                client.as_ref(),
                acp::NewSessionRequest::new(acp_root.path()),
            )
            .await
            .unwrap();
            let session_id = opened.session_id;
            let original = {
                let mut sessions = agent.sessions.lock().await;
                let live = Arc::get_mut(sessions.get_mut(session_id.0.as_ref()).unwrap()).unwrap();
                std::mem::replace(&mut live.session, session.clone())
            };
            original.close().await;
            while packets.try_recv().is_ok() {}

            agent
                .replay_loaded_transcript(&session_id, &session)
                .await
                .unwrap();
            assert!(packets.try_recv().is_err(), "empty plans stay silent");
            let mut commits = store.watch_commits().await.unwrap();
            acp::Agent::prompt(
                client.as_ref(),
                acp::PromptRequest::new(
                    session_id.clone(),
                    vec![acp::ContentBlock::Text(acp::TextContent::new(
                        "Record the plan",
                    ))],
                ),
            )
            .await
            .unwrap();
            let mut live = Vec::new();
            while let Ok(notification) = packets.try_recv() {
                live.push(notification);
            }
            let live_plan = live
                .iter()
                .find(|notification| notification["update"]["sessionUpdate"] == "plan")
                .expect("the real ACP run publishes its typed plan");
            assert_eq!(live_plan["update"]["entries"].as_array().unwrap().len(), 6);
            let current_session = agent
                .sessions
                .lock()
                .await
                .get(session_id.0.as_ref())
                .unwrap()
                .session
                .clone();
            assert!(Arc::ptr_eq(&current_session, &session));
            assert_eq!(current_session.plan_snapshot().await.unwrap().len(), 6);
            for (index, status) in ["completed", "cancelled", "running"]
                .into_iter()
                .enumerate()
            {
                let task_id = format!("replay-{status}");
                let child = format!("task-run-{task_id}");
                let tracker = current_session.subagent_tracker();
                tracker
                    .record_event(&aster_core::AgentEvent::SubagentStart {
                        task_id: task_id.clone(),
                        session_id: child.clone(),
                        parent_session_id: core_session_id.clone(),
                        agent: "explore".into(),
                        description: status.into(),
                        started_ms: 1000 + index as u64,
                    })
                    .await;
                tracker
                    .record_event(&aster_core::AgentEvent::SubagentProgress {
                        task_id: task_id.clone(),
                        session_id: child.clone(),
                        status: "started".into(),
                        metadata: json!({"background":true}),
                    })
                    .await;
                if status != "running" {
                    if status == "cancelled" {
                        tracker
                            .record_event(&aster_core::AgentEvent::SubagentProgress {
                                task_id: task_id.clone(),
                                session_id: child.clone(),
                                status: "cancelled".into(),
                                metadata: json!({"disposition":"cancelled"}),
                            })
                            .await;
                    }
                    tracker
                        .record_event(&aster_core::AgentEvent::SubagentEnd {
                            task_id,
                            session_id: child,
                            agent: "explore".into(),
                            output: status.into(),
                            success: status == "completed",
                            finished_ms: 2000 + index as u64,
                        })
                        .await;
                }
            }
            if with_bound_goal {
                accept_replay_goal(&current_session);
            }
            current_session.save().await.unwrap();
            let saved = timeout(Duration::from_secs(5), async {
                loop {
                    let saved = store.load(&core_session_id).await.unwrap().unwrap();
                    if saved.tasks.len() == 6 {
                        break saved;
                    }
                    let commit = commits.recv().await.unwrap();
                    assert_eq!(commit.session_id, core_session_id);
                }
            })
            .await
            .expect("the runtime plan reaches a durable generation");
            assert_eq!(saved.tasks.len(), 6);
            assert_eq!(session.plan_snapshot().await.unwrap().len(), 6);
            current_session.close().await;
            drop(current_session);
            drop(session);
            let resume_agent = Agent::from_config(aster_core::CodeConfig::default())
                .await
                .unwrap();
            // Keep resume's nested runtime independent of ACP's LocalSet; the
            // in-LocalSet equivalent overflows the test thread's stack.
            let resumed = tokio::task::spawn_blocking(move || {
                tokio::runtime::Builder::new_current_thread()
                    .enable_all()
                    .build()
                    .unwrap()
                    .block_on(
                        resume_agent.resume_session_async(
                            &core_session_id,
                            SessionOptions::new()
                                .with_session_store(store)
                                .with_llm_client(Arc::new(PlanModel::default())),
                        ),
                    )
            })
            .await
            .unwrap()
            .unwrap();

            let resumed = Arc::new(resumed);
            agent
                .replay_loaded_transcript(&session_id, &resumed)
                .await
                .unwrap();
            let mut replayed = Vec::new();
            loop {
                let notification = timeout(Duration::from_secs(5), packets.recv())
                    .await
                    .expect("the resumed transcript and plan are published")
                    .unwrap();
                let is_plan = notification["update"]["sessionUpdate"] == "plan";
                replayed.push(notification);
                if is_plan {
                    break;
                }
                assert!(replayed.len() <= 8, "unbounded replay fixture");
            }
            assert!(replayed.len() >= 3, "transcript precedes the plan");
            assert!(replayed[..replayed.len() - 1].iter().all(|notification| {
                matches!(
                    notification["update"]["sessionUpdate"].as_str(),
                    Some(
                        "user_message_chunk"
                            | "agent_message_chunk"
                            | "tool_call"
                            | "tool_call_update"
                    )
                )
            }));
            let notification = replayed.last().unwrap();
            assert_eq!(notification["update"]["sessionUpdate"], "plan");
            assert_eq!(notification["_meta"]["isReplay"], true);
            if with_bound_goal {
                assert_eq!(notification["_meta"]["origin"], "core.goal_plan");
                assert_eq!(notification["_meta"]["entryId"], "goal-plan:ship");
                assert_eq!(notification["_meta"]["planRevision"], 1);
                let entries = notification["update"]["entries"].as_array().unwrap();
                assert_eq!(entries.len(), 1);
                assert_eq!(entries[0]["_meta"]["id"], "verify");
                assert_eq!(entries[0]["_meta"]["source"], "goal");
                assert_eq!(entries[0]["status"], "pending");
            } else {
                assert_ordinary_plan(notification);
            }
            // Terminal children plus a checkpoint-running child that resume
            // fail-closes to stopped (no live canceller restored).
            for (task, status) in [
                ("replay-completed", "completed"),
                ("replay-cancelled", "stopped"),
                ("replay-running", "stopped"),
            ] {
                for kind in ["subagent_spawned", "subagent_progress", "subagent_finished"] {
                    let packet = timeout(Duration::from_secs(1), packets.recv())
                        .await
                        .expect("saved child lifecycle is replayed")
                        .unwrap();
                    assert_eq!(packet["update"]["sessionUpdate"], kind);
                    assert_eq!(packet["update"]["subagent_id"], task);
                    assert_eq!(packet["_meta"]["isReplay"], true);
                    assert_eq!(packet["_meta"]["subagentBackground"], true);
                    assert!(packet["_meta"]["entryId"].as_str().is_some());
                    if kind == "subagent_finished" {
                        assert_eq!(packet["update"]["status"], status);
                    }
                }
            }
            assert!(timeout(Duration::from_millis(50), packets.recv())
                .await
                .is_err());

            if with_bound_goal {
                let mut clear = crate::goal::bound_tick_command(&resumed).unwrap().unwrap();
                clear.kind = aster_core::goal_control::GoalCommandKindV1::Cancel;
                clear.operation_id = "clear".into();
                resumed.apply_goal_control(clear).unwrap();
                agent
                    .replay_loaded_plan(&session_id, &resumed)
                    .await
                    .unwrap();
                let cleared = timeout(Duration::from_secs(5), packets.recv())
                    .await
                    .unwrap()
                    .unwrap();
                assert_ordinary_plan(&cleared);
            }
            resumed.close().await;
            for task in io {
                task.abort();
            }
        })
        .await;
}

fn assert_ordinary_plan(notification: &Value) {
    assert_eq!(notification["_meta"]["isReplay"], true);
    assert_eq!(notification["_meta"]["origin"], "core.plan_projection");
    assert!(notification["_meta"]["entryId"]
        .as_str()
        .is_some_and(|id| id.starts_with("plan:")));
    assert!(notification["_meta"]["digest"].as_str().is_some());
    let entries = notification["update"]["entries"].as_array().unwrap();
    assert_eq!(entries.len(), 6);
    for (entry, (id, status)) in entries.iter().zip([
        ("pending", "pending"),
        ("active", "in_progress"),
        ("done", "completed"),
        ("failed", "failed"),
        ("skipped", "skipped"),
        ("cancelled", "cancelled"),
    ]) {
        assert_eq!(entry["_meta"]["id"], id);
        let actual = entry["_meta"]["asterStatus"]
            .as_str()
            .unwrap_or_else(|| entry["status"].as_str().unwrap());
        assert_eq!(actual, status);
    }
}

fn replay_entry(
    payload: aster_core::store::TranscriptEntryPayload,
) -> aster_core::store::TranscriptEntry {
    use aster_core::store::{TranscriptEntryKind, TranscriptEntryPayload as Payload};
    let kind = match payload {
        Payload::User { .. } => TranscriptEntryKind::User,
        Payload::Assistant { .. } => TranscriptEntryKind::Assistant,
        Payload::Tool { .. } => TranscriptEntryKind::Tool,
        Payload::Compaction { .. } => TranscriptEntryKind::Compaction,
        Payload::TurnComplete { .. } => TranscriptEntryKind::TurnComplete,
        Payload::LegacyHistory { .. } => TranscriptEntryKind::LegacyHistory,
    };
    aster_core::store::TranscriptEntry {
        entry_id: "fact:7:digest".into(),
        kind,
        fact_seq: 7,
        source_span: aster_core::store::TranscriptSourceSpan {
            first_seq: 7,
            last_seq: 8,
        },
        digest: "entry-digest".into(),
        payload,
    }
}

fn replay_json(notification: ReplayNotification) -> Value {
    match notification {
        ReplayNotification::Acp(notification) => serde_json::to_value(notification).unwrap(),
        ReplayNotification::Typed(notification) => json!({
            "method": format!("_{}", notification.method),
            "params": serde_json::from_str::<Value>(notification.params.get()).unwrap(),
        }),
    }
}

#[test]
fn replay_hands_off_owned_message_text_to_the_notification() {
    use aster_core::store::TranscriptEntryPayload as Payload;

    for is_user in [true, false] {
        let text = "restored conversation line\n".repeat(128);
        let original_buffer = text.as_ptr();
        let entry = replay_entry(if is_user {
            Payload::User { text }
        } else {
            Payload::Assistant { text }
        });
        let notifications =
            transcript_replay_notifications(&acp::SessionId::new("s"), entry).unwrap();
        let [ReplayNotification::Acp(notification)] = notifications.as_slice() else {
            panic!("expected one transcript message");
        };
        let chunk = match &notification.update {
            acp::SessionUpdate::UserMessageChunk(chunk) if is_user => chunk,
            acp::SessionUpdate::AgentMessageChunk(chunk) if !is_user => chunk,
            _ => panic!("unexpected message role"),
        };
        let acp::ContentBlock::Text(content) = &chunk.content else {
            panic!("expected a text chunk");
        };
        assert_eq!(content.text.as_ptr(), original_buffer);
    }
}

#[test]
fn replay_maps_tool_parts_without_dropping_text_or_entry_identity() {
    let entry = replay_entry(aster_core::store::TranscriptEntryPayload::Tool {
        calls: vec![aster_core::store::TranscriptToolCall {
            id: "call-1".into(),
            name: "read".into(),
            args: json!({"file_path":"lib.rs"}),
            text: Some("Reading".into()),
            reasoning: Some("Need source".into()),
        }],
        results: vec![aster_core::store::TranscriptToolResult {
            tool_call_id: "call-1".into(),
            ok: true,
            output: "contents".into(),
        }],
        complete: true,
    });
    let notifications = transcript_replay_notifications(&acp::SessionId::new("s"), entry)
        .unwrap()
        .into_iter()
        .map(replay_json)
        .collect::<Vec<_>>();
    assert_eq!(notifications.len(), 4);
    assert_eq!(
        notifications[0]["update"]["sessionUpdate"],
        "agent_message_chunk"
    );
    assert_eq!(
        notifications[1]["update"]["sessionUpdate"],
        "agent_thought_chunk"
    );
    assert_eq!(notifications[2]["update"]["sessionUpdate"], "tool_call");
    assert_eq!(notifications[2]["update"]["status"], "in_progress");
    assert_eq!(
        notifications[2]["update"]["rawInput"]["file_path"],
        "lib.rs"
    );
    assert_eq!(
        notifications[3]["update"]["sessionUpdate"],
        "tool_call_update"
    );
    assert_eq!(notifications[3]["update"]["status"], "completed");
    for notification in notifications {
        assert_eq!(notification["_meta"]["entryId"], "fact:7:digest");
        assert_eq!(notification["_meta"]["factSeq"], 7);
        assert_eq!(notification["_meta"]["origin"], "core.transcript_page");
        assert_eq!(notification["_meta"]["digest"], "entry-digest");
    }
}

#[test]
fn replay_keeps_tool_result_order_and_moves_the_last_use_of_each_output() {
    use aster_core::store::{TranscriptEntryPayload, TranscriptToolCall, TranscriptToolResult};

    let repeated = "First result\n".repeat(1024);
    let repeated_buffer = repeated.as_ptr();
    let single = "Other result\n".repeat(1024);
    let single_buffer = single.as_ptr();
    let entry = replay_entry(TranscriptEntryPayload::Tool {
        calls: ["repeated", "single", "repeated", "pending"]
            .into_iter()
            .map(|id| TranscriptToolCall {
                id: id.into(),
                name: "read".into(),
                args: json!({ "file_path": "lib.rs" }),
                text: None,
                reasoning: None,
            })
            .collect(),
        results: vec![
            TranscriptToolResult {
                tool_call_id: "single".into(),
                ok: false,
                output: single,
            },
            TranscriptToolResult {
                tool_call_id: "repeated".into(),
                ok: true,
                output: repeated,
            },
            TranscriptToolResult {
                tool_call_id: "repeated".into(),
                ok: false,
                output: "Later duplicate".into(),
            },
        ],
        complete: false,
    });
    let notifications = transcript_replay_notifications(&acp::SessionId::new("s"), entry).unwrap();
    let [_, first, _, second, _, last, ReplayNotification::Acp(pending)] = notifications.as_slice()
    else {
        panic!("expected four calls and three result updates");
    };
    let acp::SessionUpdate::ToolCall(pending) = &pending.update else {
        panic!("expected the last call to have no result");
    };
    assert_eq!(pending.tool_call_id.0.as_ref(), "pending");
    assert_eq!(pending.status, acp::ToolCallStatus::InProgress);

    for (notification, (id, status, text, owned_buffer)) in [first, second, last].into_iter().zip([
        (
            "repeated",
            acp::ToolCallStatus::Completed,
            "First result\n",
            None,
        ),
        (
            "single",
            acp::ToolCallStatus::Failed,
            "Other result\n",
            Some(single_buffer),
        ),
        (
            "repeated",
            acp::ToolCallStatus::Completed,
            "First result\n",
            Some(repeated_buffer),
        ),
    ]) {
        let ReplayNotification::Acp(notification) = notification else {
            panic!("expected an ACP result update");
        };
        let acp::SessionUpdate::ToolCallUpdate(update) = &notification.update else {
            panic!("expected a tool result update");
        };
        assert_eq!(update.tool_call_id.0.as_ref(), id);
        assert_eq!(update.fields.status, Some(status));
        let value = update
            .fields
            .raw_output
            .as_ref()
            .and_then(Value::as_str)
            .unwrap();
        assert_eq!(value, text.repeat(1024));
        if let Some(buffer) = owned_buffer {
            assert_eq!(value.as_ptr(), buffer);
        }
    }
}

#[test]
fn replay_exposes_compaction_turn_completion_and_legacy_as_typed_updates() {
    for (payload, expected) in [
        (
            aster_core::store::TranscriptEntryPayload::Compaction {
                summary: "summary".into(),
                kept_lines: 2,
            },
            "compaction",
        ),
        (
            aster_core::store::TranscriptEntryPayload::TurnComplete {
                terminal: "narrative".into(),
                effect_digest: None,
                forced_stop: None,
                log_cut: aster_core::store::TranscriptSourceCut {
                    seq: 6,
                    digest: "cut".into(),
                },
            },
            "turn_complete",
        ),
        (
            aster_core::store::TranscriptEntryPayload::LegacyHistory {
                source_kind: "user.message".into(),
                fact_key: "user:rich".into(),
                reason: "rich user parts require legacy_history".into(),
                display: None,
            },
            "legacy_history",
        ),
    ] {
        let entry = replay_entry(payload);
        let notifications = transcript_replay_notifications(&acp::SessionId::new("s"), entry)
            .unwrap()
            .into_iter()
            .map(replay_json)
            .collect::<Vec<_>>();
        assert_eq!(notifications.len(), 1);
        assert_eq!(
            notifications[0]["method"],
            "_aster/session/transcript/update"
        );
        assert_eq!(
            notifications[0]["params"]["schema"],
            TRANSCRIPT_UPDATE_SCHEMA
        );
        assert_eq!(
            notifications[0]["params"]["update"]["sessionUpdate"],
            expected
        );
        assert_eq!(
            notifications[0]["params"]["_meta"]["entryId"],
            "fact:7:digest"
        );
        if expected == "legacy_history" {
            assert_eq!(
                notifications[0]["params"]["update"]["reason"],
                "rich user parts require legacy_history"
            );
        }
    }
}

#[test]
fn replay_preserves_legacy_display_without_creating_an_executable_message() {
    let display = aster_core::store::TranscriptLegacyHistoryDisplay {
        source_entry_id: "historical-entry".into(),
        role: aster_core::store::LegacyStudioRole::User,
        text: "A stored historical message.".into(),
        attachments: vec![],
    };
    let entry = replay_entry(aster_core::store::TranscriptEntryPayload::LegacyHistory {
        source_kind: "legacy.studio.entry".into(),
        fact_key: "historical-fact".into(),
        reason: "Display-only imported history".into(),
        display: Some(display.clone()),
    });
    let notifications = transcript_replay_notifications(&acp::SessionId::new("s"), entry)
        .unwrap()
        .into_iter()
        .map(replay_json)
        .collect::<Vec<_>>();
    assert_eq!(notifications.len(), 1);
    assert_eq!(
        notifications[0]["method"],
        "_aster/session/transcript/update"
    );
    assert_eq!(
        notifications[0]["params"]["update"]["sessionUpdate"],
        "legacy_history"
    );
    assert_eq!(
        notifications[0]["params"]["update"]["display"],
        json!(display)
    );
}

#[test]
fn replay_marks_unexecuted_denied_calls_in_completed_batch_as_failed_without_fake_update() {
    let entry = replay_entry(aster_core::store::TranscriptEntryPayload::Tool {
        calls: vec![
            aster_core::store::TranscriptToolCall {
                id: "call-ls".into(),
                name: "ls".into(),
                args: json!({"path": "."}),
                text: None,
                reasoning: None,
            },
            aster_core::store::TranscriptToolCall {
                id: "call-bash".into(),
                name: "bash".into(),
                args: json!({"command": "echo hi"}),
                text: None,
                reasoning: None,
            },
        ],
        results: vec![aster_core::store::TranscriptToolResult {
            tool_call_id: "call-ls".into(),
            ok: true,
            output: "README.md".into(),
        }],
        complete: true,
    });
    let notifications = transcript_replay_notifications(&acp::SessionId::new("s"), entry)
        .unwrap()
        .into_iter()
        .map(replay_json)
        .collect::<Vec<_>>();
    assert_eq!(notifications.len(), 3);
    assert_eq!(notifications[0]["update"]["toolCallId"], "call-ls");
    assert_eq!(notifications[0]["update"]["status"], "in_progress");
    assert_eq!(
        notifications[1]["update"]["sessionUpdate"],
        "tool_call_update"
    );
    assert_eq!(notifications[1]["update"]["toolCallId"], "call-ls");
    assert_eq!(notifications[1]["update"]["status"], "completed");
    assert_eq!(notifications[2]["update"]["sessionUpdate"], "tool_call");
    assert_eq!(notifications[2]["update"]["toolCallId"], "call-bash");
    assert_eq!(notifications[2]["update"]["status"], "failed");
}
