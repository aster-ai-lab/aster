#![cfg(test)]

use super::*;
use crate::agent::{AgentConfig, AgentLoop};
use crate::llm::{LlmClient, LlmResponse, Message, StreamEvent, TokenUsage, ToolDefinition};
use crate::skills::{Skill, SkillKind, SkillRegistry};
use crate::subagent::AgentRegistry;
use crate::subagent_task_tracker::InMemorySubagentTaskTracker;
use crate::tools::skill::SkillTool;
use crate::tools::task::{TaskExecutor, TaskTool};
use async_trait::async_trait;
use std::sync::Arc;
use tokio::sync::mpsc;

struct AlwaysFailLlm;

#[async_trait]
impl LlmClient for AlwaysFailLlm {
    async fn complete(
        &self,
        _messages: &[Message],
        _system: Option<&str>,
        _tools: &[ToolDefinition],
    ) -> anyhow::Result<LlmResponse> {
        anyhow::bail!("simulated child model failure")
    }

    async fn complete_streaming(
        &self,
        _messages: &[Message],
        _system: Option<&str>,
        _tools: &[ToolDefinition],
        _cancel_token: tokio_util::sync::CancellationToken,
    ) -> anyhow::Result<mpsc::Receiver<StreamEvent>> {
        anyhow::bail!("simulated child stream failure")
    }
}

#[tokio::test]
async fn unknown_agent_task_does_not_brick_subsequent_writes() {
    let root = tempfile::tempdir().unwrap();
    let (tools, _count) = executor_tools(root.path());
    let task_executor = Arc::new(TaskExecutor::new(
        Arc::new(AgentRegistry::new()),
        Arc::new(AlwaysFailLlm),
        root.path().display().to_string(),
    ));
    tools
        .executor
        .register_dynamic_tool(Arc::new(TaskTool::new(task_executor)));

    let mut bad_task = request(
        "bad-task",
        json!({
            "agent": "nonexistent-agent",
            "description": "invalid delegation",
            "prompt": "do something"
        }),
    );
    bad_task.call.name = "task".into();
    let prepared = prepare_tools(Arc::clone(&tools), bad_task, Default::default())
        .await
        .unwrap();
    let result = execute_prepared(Arc::clone(&tools), prepared).await;
    assert_eq!(result.outcome, ToolExecutionOutcome::Failed);
    assert!(result.effects.unresolved_external_operations.is_empty());
    assert!(!tools
        .ledger
        .as_ref()
        .unwrap()
        .lock()
        .unwrap()
        .has_uncertain_tool_invocations());

    // Subsequent mutating write must succeed instead of failing with tool_effect_unresolved.
    let mut later = request("later-write", json!({"write": true}));
    later.identity.turn = 2;
    let prepared = prepare_tools(Arc::clone(&tools), later, Default::default())
        .await
        .unwrap();
    let later_result = execute_prepared(Arc::clone(&tools), prepared).await;
    assert_eq!(later_result.outcome, ToolExecutionOutcome::Succeeded);
    assert_eq!(
        std::fs::read(root.path().join("changed.txt")).unwrap(),
        b"exact bytes"
    );
}

#[tokio::test]
async fn cleanly_failed_skill_does_not_brick_subsequent_writes() {
    let root = tempfile::tempdir().unwrap();
    let (tools, _count) = executor_tools(root.path());
    let registry = Arc::new(SkillRegistry::new());
    registry.register_unchecked(Arc::new(Skill {
        name: "failing-tool-skill".into(),
        description: "Runs a nested child agent whose model call fails".into(),
        allowed_tools: Some("read(*)".into()),
        disable_model_invocation: false,
        kind: SkillKind::Instruction,
        content: "Inspect files.".into(),
        tags: Vec::new(),
        version: None,
    }));
    let skill_tool = SkillTool::new(
        registry,
        Arc::new(AlwaysFailLlm),
        Arc::clone(&tools.executor),
        AgentConfig {
            planning_mode: crate::prompts::PlanningMode::Disabled,
            continuation_enabled: false,
            ..Default::default()
        },
    );
    tools.executor.register_dynamic_tool(Arc::new(skill_tool));

    let mut skill_req = request("failing-skill", json!({"skill_name": "failing-tool-skill"}));
    skill_req.call.name = "Skill".into();
    let prepared = prepare_tools(Arc::clone(&tools), skill_req, Default::default())
        .await
        .unwrap();
    let result = execute_prepared(Arc::clone(&tools), prepared).await;
    assert_eq!(
        result.outcome,
        ToolExecutionOutcome::Failed,
        "a cleanly closed child skill failure must record Failed, never Unknown or Succeeded"
    );
    assert!(result.effects.unresolved_external_operations.is_empty());
    assert!(!tools
        .ledger
        .as_ref()
        .unwrap()
        .lock()
        .unwrap()
        .has_uncertain_tool_invocations());

    let mut later = request("later-write", json!({"write": true}));
    later.identity.turn = 2;
    let prepared = prepare_tools(Arc::clone(&tools), later, Default::default())
        .await
        .unwrap();
    let later_result = execute_prepared(Arc::clone(&tools), prepared).await;
    assert_eq!(later_result.outcome, ToolExecutionOutcome::Succeeded);
    assert_eq!(
        std::fs::read(root.path().join("changed.txt")).unwrap(),
        b"exact bytes"
    );
}

#[tokio::test]
async fn invalid_kill_task_refused_at_admission_without_unresolved_debt() {
    let root = tempfile::tempdir().unwrap();
    let (tools, _count) = executor_tools(root.path());
    let tracker = Arc::new(InMemorySubagentTaskTracker::new());
    crate::tools::builtin::register_task_with_mcp_managers(
        tools.executor.registry(),
        Arc::new(AlwaysFailLlm),
        Arc::new(AgentRegistry::new()),
        root.path().display().to_string(),
        Vec::new(),
        None,
        Some(tracker),
    );

    // No session_id on tools.context: previously `kill_task` returned `Err`
    // after preparation and booked permanent `Unknown` debt because it is
    // non-read-only. `validate_execution_available` now refuses at admission.
    let mut stop_req = request("bad-stop", json!({"task_id": "task-1"}));
    stop_req.call.name = "kill_task".into();
    let prepared = prepare_tools(Arc::clone(&tools), stop_req, Default::default())
        .await
        .unwrap();
    let result = execute_prepared(Arc::clone(&tools), prepared).await;
    assert_eq!(result.outcome, ToolExecutionOutcome::Denied);
    assert!(result.effects.unresolved_external_operations.is_empty());
    assert!(!tools
        .ledger
        .as_ref()
        .unwrap()
        .lock()
        .unwrap()
        .has_uncertain_tool_invocations());

    let mut later = request("later-write", json!({"write": true}));
    later.identity.turn = 2;
    let prepared = prepare_tools(Arc::clone(&tools), later, Default::default())
        .await
        .unwrap();
    let later_result = execute_prepared(Arc::clone(&tools), prepared).await;
    assert_eq!(later_result.outcome, ToolExecutionOutcome::Succeeded);
}

#[tokio::test]
async fn malformed_tool_args_surface_parse_error_and_chunking_hint() {
    let root = tempfile::tempdir().unwrap();
    let (tools, _count) = executor_tools(root.path());
    let mut malformed = request(
        "truncated-write",
        json!({"__parse_error": "Malformed tool arguments: EOF while parsing a string at line 1 column 4096"}),
    );
    malformed.call.name = "write".into();
    let prepared = prepare_tools(Arc::clone(&tools), malformed, Default::default())
        .await
        .unwrap();
    let result = execute_prepared(Arc::clone(&tools), prepared).await;
    assert_eq!(result.outcome, ToolExecutionOutcome::Failed);
    let output = result.output.as_str().unwrap();
    assert!(output.contains("EOF while parsing a string"), "{output}");
    assert!(output.contains("write(mode='append')"), "{output}");
    assert!(result.effects.unresolved_external_operations.is_empty());
    assert!(!tools
        .ledger
        .as_ref()
        .unwrap()
        .lock()
        .unwrap()
        .has_uncertain_tool_invocations());
}

#[tokio::test]
#[cfg(unix)]
async fn queued_bash_cancel_settles_cleanly_within_grace_without_unresolved_debt() {
    use crate::queue::SessionQueueConfig;
    use crate::session_lane_queue::SessionLaneQueue;
    use tokio::sync::broadcast;

    let root = tempfile::tempdir().unwrap();
    let (base, _) = executor_tools(root.path());
    let mut tools = base.as_ref().clone();
    let runner = tools.context.workspace_services.command_runner().unwrap();
    tools.context =
        tools
            .context
            .with_sandbox(Arc::new(crate::sandbox::host_access::HostAccessSandbox {
                runner,
            }));
    let (event_tx, _) = broadcast::channel(64);
    let queue = SessionLaneQueue::new("queued-cancel", SessionQueueConfig::default(), event_tx)
        .await
        .unwrap();
    queue.start().await.unwrap();
    let queue = Arc::new(queue);
    tools.agent = Some(
        AgentLoop::new(
            Arc::new(AlwaysFailLlm),
            Arc::clone(&tools.executor),
            tools.context.clone(),
            AgentConfig::default(),
        )
        .with_queue(Arc::clone(&queue)),
    );
    let tools = Arc::new(tools);

    let mut call = request(
        "queued-bash",
        json!({
            "command": "touch queued-started; sleep 10",
            "timeout": 15000,
        }),
    );
    call.call.name = "bash".into();
    let prepared = prepare_tools(Arc::clone(&tools), call, Default::default())
        .await
        .unwrap();
    let execution = tokio::spawn(execute_prepared(Arc::clone(&tools), prepared));
    tokio::time::timeout(std::time::Duration::from_secs(3), async {
        while !root.path().join("queued-started").exists() {
            tokio::time::sleep(std::time::Duration::from_millis(10)).await;
        }
    })
    .await
    .expect("queued bash command should start");

    tools.context.cancellation_token().cancel();
    let result = tokio::time::timeout(std::time::Duration::from_secs(5), execution)
        .await
        .expect("cancelled queued bash must settle promptly")
        .unwrap();
    assert_eq!(result.outcome, ToolExecutionOutcome::Cancelled);
    assert_eq!(result.exit_code, Some(137));
    assert_eq!(
        result.effects.completeness,
        ToolObservationCompleteness::Complete
    );
    assert!(
        result.effects.unresolved_external_operations.is_empty(),
        "settled queued bash cancel must not leave unresolved debt: {:?}",
        result.effects.unresolved_external_operations
    );
    assert!(!tools
        .ledger
        .as_ref()
        .unwrap()
        .lock()
        .unwrap()
        .has_uncertain_tool_invocations());

    // Subsequent mutating write must still succeed.
    let mut next = tools.as_ref().clone();
    next.context = next.context.with_cancellation(Default::default());
    let next = Arc::new(next);
    let mut later = request("after-cancel-write", json!({"write": true}));
    later.identity.turn = 2;
    let prepared = prepare_tools(Arc::clone(&next), later, Default::default())
        .await
        .unwrap();
    let later_result = execute_prepared(next, prepared).await;
    assert_eq!(later_result.outcome, ToolExecutionOutcome::Succeeded);
    assert_eq!(
        std::fs::read(root.path().join("changed.txt")).unwrap(),
        b"exact bytes"
    );

    let _ = queue.shutdown().await;
}

// Keep unused imports silent if TokenUsage is referenced in future fixtures.
const _: fn() -> TokenUsage = TokenUsage::default;

#[test]
fn resuming_distinguishes_timeout_with_unknown_effects_from_a_settled_failure() {
    use aster_effect::coding::{ModelDecision, ToolCall};

    let root = tempfile::tempdir().unwrap();
    for incomplete in [false, true] {
        let id = if incomplete { "unresolved" } else { "settled" };
        let prepared = preparation("verification");
        let mut receipt = result(&prepared, ToolExecutionOutcome::Failed);
        if incomplete {
            receipt.effects = ToolEffectObservationV1::incomplete("verification timed out");
            receipt.effects.unresolved_external_operations = vec![prepared.identity.key().unwrap()];
        }
        let mut decision = serde_json::to_value(ModelDecision::Tool {
            call: ToolCall {
                id: prepared.identity.tool_call_id.clone(),
                name: prepared.tool_name.clone(),
                args: json!({"command":"write"}),
                needs_confirmation: false,
                text: None,
                reasoning: None,
            },
            also: Vec::new(),
        })
        .unwrap();
        decision["tool_effect_protocol"] = json!(1);
        let log = FileLog::open(crate::session_folder::effect_log_dir(root.path(), id)).unwrap();
        let facts = [
            fact("user.message", "u-1", json!({"text":"Verify the change."})),
            fact("model.turn", "model:1:0", decision),
            prepared_fact(&prepared),
            fact(
                "tool.result",
                "tool-result:1:0:verification",
                json!({
                    "toolCallId":"verification","ok":false,"output":"","receipt":receipt
                }),
            ),
            fact(
                "model.turn",
                "model:1:1",
                json!({"kind":"text","text":"Verification failed."}),
            ),
        ]
        .map(|fact| NewFact {
            kind: fact.kind,
            key: fact.key,
            payload: fact.payload,
        });
        log.append(id, &facts, None).unwrap();
        let probe = aster_effect::inspect_coding_phase(&log.read(id).unwrap()).unwrap();
        assert!(!probe.schema_error, "{probe:?}");
        assert_eq!(
            crate::fact_control::inspect_interrupted_turn(root.path(), id).unwrap(),
            if incomplete {
                InterruptedTurnState::UnresolvedTool
            } else {
                InterruptedTurnState::Idle
            }
        );
    }
}

#[test]
fn resuming_rejects_a_malformed_model_decision() {
    let root = tempfile::tempdir().unwrap();
    let id = "malformed-decision";
    let log = FileLog::open(crate::session_folder::effect_log_dir(root.path(), id)).unwrap();
    let facts = [
        NewFact {
            kind: "user.message".into(),
            key: "u-1".into(),
            payload: json!({"text":"Resume this goal."}),
        },
        NewFact {
            kind: "model.turn".into(),
            key: "model:1:0".into(),
            payload: json!({"kind":"text","text":17}),
        },
    ];
    log.append(id, &facts, None).unwrap();
    assert!(crate::fact_control::inspect_interrupted_turn(root.path(), id).is_err());
}
