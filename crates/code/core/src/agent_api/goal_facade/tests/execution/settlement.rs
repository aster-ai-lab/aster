#![cfg(test)]

use super::acceptance::{script, VerifySource};
use super::automatic::ACHIEVED;
use super::*;
use crate::goal_control::GoalTickDecisionV1;
use crate::tools::{Tool, ToolCapabilities, ToolContext, ToolOutput};

/// The fixture's read-only check, counting actual executions.
struct Counted(VerifySource, Arc<AtomicUsize>);

#[async_trait::async_trait]
impl Tool for Counted {
    fn name(&self) -> &str {
        self.0.name()
    }
    fn description(&self) -> &str {
        self.0.description()
    }
    fn parameters(&self) -> serde_json::Value {
        self.0.parameters()
    }
    fn capabilities(&self, args: &serde_json::Value) -> ToolCapabilities {
        let mut capabilities = self.0.capabilities(args);
        // Each invocation changes the tally and needs its original receipt.
        capabilities.idempotent = false;
        capabilities
    }
    async fn execute(
        &self,
        args: &serde_json::Value,
        ctx: &ToolContext,
    ) -> anyhow::Result<ToolOutput> {
        self.1.fetch_add(1, Ordering::SeqCst);
        self.0.execute(args, ctx).await
    }
}

pub(super) const SOURCE: &str = "independent expected source";

pub(super) fn opts() -> crate::SessionOptions {
    options("goal-run").with_permission_policy(
        crate::permissions::PermissionPolicy::new().allow("verify_source(*)"),
    )
}

pub(super) fn facts(root: &std::path::Path) -> Vec<aster_effect::Fact> {
    crate::fact_control::read_workspace_facts(root, "goal-run").unwrap()
}

pub(super) fn seq_of(facts: &[aster_effect::Fact], kind: &str) -> u64 {
    facts.iter().find(|fact| fact.kind == kind).unwrap().seq
}

/// One complete original slice: a counted check, its text answer and the judgment.
pub(super) async fn complete_slice(root: &std::path::Path) -> (crate::agent::AgentResult, usize) {
    std::fs::write(root.join("source.txt"), SOURCE).unwrap();
    let (agent, session, client) = fixture(root, true, opts()).await;
    let executed = Arc::new(AtomicUsize::new(0));
    session
        .register_dynamic_tool(Arc::new(Counted(
            VerifySource(SOURCE.into()),
            executed.clone(),
        )))
        .unwrap();
    script(&client, ACHIEVED);
    let result = session
        .send("Execute the admitted current step.", None)
        .await
        .unwrap();
    session.close().await;
    agent.close().await;
    (result, executed.load(Ordering::SeqCst))
}

/// A host that did not run the slice: no Run cache, a fresh model and tool count.
async fn observer(
    root: &std::path::Path,
) -> (Agent, AgentSession, Arc<GoalClient>, Arc<AtomicUsize>) {
    let agent = Agent::from_config(test_config()).await.unwrap();
    let client = Arc::new(GoalClient::default());
    let session = agent
        .build_session(root.display().to_string(), client.clone(), &opts())
        .unwrap();
    let executed = Arc::new(AtomicUsize::new(0));
    session
        .register_dynamic_tool(Arc::new(Counted(
            VerifySource(SOURCE.into()),
            executed.clone(),
        )))
        .unwrap();
    (agent, session, client, executed)
}

pub(super) fn tick(session: &AgentSession) -> crate::goal_control::GoalControlCommandV1 {
    super::automatic::request(session, "reconcile-wake")
}

#[tokio::test(flavor = "multi_thread")]
async fn the_original_owner_closes_a_completed_slice_and_a_forged_closeout_refuses() {
    let root = tempfile::tempdir().unwrap();
    let (result, executed) = complete_slice(root.path()).await;
    assert_eq!(executed, 1);
    let all = facts(root.path());
    let settled = all.last().unwrap();
    assert_eq!(settled.kind, "aster.goal.slice.settled");
    let body = &settled.payload["body"];
    assert_eq!(body["outcome"], "completed");
    assert_eq!(
        body["run_sequence"],
        seq_of(&all, "aster.goal.slice.admitted")
    );
    assert_eq!(body["completion_sequence"], seq_of(&all, "turn.complete"));
    assert_eq!(
        body["step_sequence"],
        seq_of(&all, "aster.goal.step.accepted")
    );
    assert_eq!(body["usage"]["total_tokens"], result.usage.total_tokens);
    assert!(!crate::goal_control::slice_unsettled(&all));

    let (agent, session, client, executed) = observer(root.path()).await;
    let goal = session.goal_definition().unwrap().unwrap();
    assert_eq!(
        goal.goal_sequence,
        seq_of(&all, "aster.goal.step.accepted"),
        "a closeout changes no goal state"
    );
    assert_eq!(session.reconcile_goal_slices().unwrap(), 0);
    assert_eq!(
        session.preview_goal_tick(&tick(&session)).await.unwrap(),
        GoalTickDecisionV1::BudgetExhausted,
        "the closed slice no longer asks for reconciliation"
    );
    assert_eq!(facts(root.path()), all);
    let workspace = goal.binding.workspace.clone();
    let fold = |facts: &[aster_effect::Fact]| {
        crate::goal_control::definition_from_facts(facts, "goal-run", &workspace, None)
    };
    assert!(fold(&all).is_ok());
    for (field, value) in [
        ("outcome", serde_json::json!("interrupted")),
        ("usage", serde_json::Value::Null),
        ("step_sequence", serde_json::Value::Null),
        ("completion_sequence", serde_json::Value::Null),
        ("run_sequence", serde_json::json!(1)),
        ("run_id", serde_json::json!("foreign")),
    ] {
        let mut forged = all.clone();
        forged.last_mut().unwrap().payload["body"][field] = value;
        assert!(fold(&forged).is_err(), "{field}");
    }
    let mut repeated = all.clone();
    let mut copy = settled.clone();
    copy.seq += 1;
    repeated.push(copy);
    assert!(fold(&repeated).is_err(), "one closeout per Run");
    assert_eq!(client.calls.load(Ordering::SeqCst), 0);
    assert_eq!(executed.load(Ordering::SeqCst), 0);
    session.close().await;
    agent.close().await;
}

/// Stop the original owner after each fact of a complete slice, then reopen in a
/// host without its Run. Prepared-but-not-executed and stopped-after-acceptance
/// slices close once with unknown usage; an unknown tool outcome refuses and
/// stays unknown. No model call, tool execution, acceptance or usage repeats.
#[tokio::test(flavor = "multi_thread")]
async fn a_stopped_owner_at_each_barrier_reconciles_without_replay_or_new_usage() {
    let mut unknown = Vec::new();
    let mut closed = Vec::new();
    let probe = tempfile::tempdir().unwrap();
    complete_slice(probe.path()).await;
    let reference = facts(probe.path());
    let first = seq_of(&reference, "aster.goal.slice.admitted");
    let accepted = seq_of(&reference, "aster.goal.step.accepted");
    let completion = seq_of(&reference, "turn.complete");
    assert_eq!(reference.last().unwrap().seq, accepted + 1);
    for stop in first..=accepted {
        let root = tempfile::tempdir().unwrap();
        let (_, executed) = complete_slice(root.path()).await;
        assert_eq!(executed, 1);
        let log = aster_effect::FileLog::open(crate::session_folder::effect_log_dir(
            root.path(),
            "goal-run",
        ))
        .unwrap();
        log.truncate_after(&crate::fact_control::thread_for_session("goal-run"), stop)
            .unwrap();
        drop(log);

        let (agent, session, client, executed) = observer(root.path()).await;
        let before = facts(root.path());
        assert_eq!(before.last().unwrap().seq, stop);
        assert_eq!(
            session.preview_goal_tick(&tick(&session)).await.unwrap(),
            GoalTickDecisionV1::Reconcile,
            "stop after {}",
            before.last().unwrap().kind
        );
        if crate::fact_control::has_unsettled_effects(&before) {
            let error = session.reconcile_goal_slices().unwrap_err().to_string();
            assert!(error.contains("goal.receipt_unsettled"), "{error}");
            assert_eq!(
                facts(root.path()),
                before,
                "an unknown outcome stays unknown"
            );
            assert_eq!(
                session.preview_goal_tick(&tick(&session)).await.unwrap(),
                GoalTickDecisionV1::Reconcile
            );
            unknown.push(before.last().unwrap().kind.clone());
        } else {
            assert_eq!(session.reconcile_goal_slices().unwrap(), 1);
            assert_eq!(session.reconcile_goal_slices().unwrap(), 0, "closes once");
            let after = facts(root.path());
            assert_eq!(&after[..before.len()], before.as_slice());
            assert_eq!(after.len(), before.len() + 1);
            let body = &after.last().unwrap().payload["body"];
            assert_eq!(after.last().unwrap().kind, "aster.goal.slice.settled");
            assert_eq!(body["outcome"], "interrupted");
            assert!(body["usage"].is_null(), "usage stays unknown");
            assert_eq!(body["run_sequence"], first);
            assert_eq!(
                body["completion_sequence"],
                if stop >= completion {
                    serde_json::json!(completion)
                } else {
                    serde_json::Value::Null
                }
            );
            assert_eq!(
                body["step_sequence"],
                if stop >= accepted {
                    serde_json::json!(accepted)
                } else {
                    serde_json::Value::Null
                }
            );
            assert_eq!(
                after
                    .iter()
                    .filter(|fact| fact.kind == "aster.goal.step.accepted")
                    .count(),
                usize::from(stop >= accepted),
                "acceptance is neither repeated nor invented"
            );
            let goal = session.goal_definition().unwrap().unwrap();
            let ready = goal.ready_steps().first().unwrap().id.clone();
            assert_eq!(
                ready,
                if stop >= accepted {
                    "verify"
                } else {
                    "inspect"
                }
            );
            assert_eq!(
                session.preview_goal_tick(&tick(&session)).await.unwrap(),
                GoalTickDecisionV1::BudgetExhausted,
                "a closed slice leaves only the host bound"
            );
            closed.push(before.last().unwrap().kind.clone());
        }
        assert_eq!(client.calls.load(Ordering::SeqCst), 0, "no model call");
        assert_eq!(executed.load(Ordering::SeqCst), 0, "no tool replay");
        assert_eq!(
            session.recorded_usage_tokens(),
            (0, 0, 0),
            "no usage callback"
        );
        session.close().await;
        agent.close().await;
    }
    assert!(
        unknown.contains(&"tool.prepared".to_string()),
        "{unknown:?}"
    );
    assert_eq!(closed.first().unwrap(), "aster.goal.slice.admitted");
    assert_eq!(closed.last().unwrap(), "aster.goal.step.accepted");
    eprintln!("BARRIERS closed={closed:?} unknown={unknown:?}");
}

#[tokio::test(flavor = "multi_thread")]
async fn mutating_slice_gate_failure_settles_interrupted_and_recovery_slice_verifies_inherited_and_drifted_edits(
) {
    let root = tempfile::tempdir().unwrap();
    std::fs::write(root.path().join("source.txt"), "initial\n").unwrap();
    let contract = crate::verification::VerificationContractV1::new(
        "workspace-suite",
        "echo verified",
        ["source.txt", "extra.txt"],
    )
    .unwrap();
    let mut permission = crate::permissions::PermissionPolicy::new()
        .allow("write(*)")
        .allow("bash(*)");
    permission.default_decision = crate::permissions::PermissionDecision::Deny;
    let limits = super::automatic::policy(true, 8, 4, super::automatic::now_ms() + 600_000);
    let opts = options("goal-run")
        .with_assistant_final_response(true)
        .with_permission_policy(permission)
        .with_verification_contract(contract);
    let (agent, session, client) = fixture_with(root.path(), true, opts, Some(limits)).await;

    let response = |message: Message| LlmResponse {
        message,
        usage: TokenUsage {
            prompt_tokens: 5,
            completion_tokens: 2,
            total_tokens: 7,
            ..Default::default()
        },
        stop_reason: None,
        token_logprobs: vec![],
        meta: None,
    };

    // Slice 1: mutates `source.txt` then finishes without running verification.
    // Must fail with the real completion gate error (NOT spurious `goal.evidence_stale`)
    // AND settle as `Interrupted` so the goal is NOT deadlocked in `Reconcile`.
    {
        let mut queue = client.scripted.lock().unwrap();
        queue.push_back(response(Message {
            role: "assistant".into(),
            content: vec![crate::llm::ContentBlock::ToolUse {
                id: "write-1".into(),
                name: "write".into(),
                input: serde_json::json!({
                    "file_path": "source.txt",
                    "content": "slice-1 edit\n"
                }),
            }],
            reasoning_content: None,
            transcript_text: None,
            transcript_visibility: crate::llm::TranscriptVisibility::Wire,
        }));
        queue.push_back(response(Message::assistant(
            "Edited source.txt without verifying.",
        )));
    }
    let slice1_err = session
        .send("Attempt step 1 without verification.", None)
        .await
        .unwrap_err();
    let slice1_msg = format!("{slice1_err:#}");
    assert!(
        !slice1_msg.contains("goal.evidence_stale"),
        "unjudged slice must not fail with spurious goal.evidence_stale: {slice1_msg}"
    );
    assert!(
        slice1_msg.contains("completion gate"),
        "expected completion gate refusal: {slice1_msg}"
    );

    let after_slice1 = facts(root.path());
    assert!(
        crate::fact_control::has_unsettled_effects(&after_slice1),
        "unverified mutation debt must remain unsettled"
    );
    assert!(
        !crate::fact_control::has_unknown_tool_outcomes(&after_slice1),
        "settled write receipt has a known execution outcome"
    );
    let settled = after_slice1
        .iter()
        .rfind(|fact| fact.kind == "aster.goal.slice.settled")
        .expect("mutating slice with known tool outcomes must settle as Interrupted");
    assert_eq!(settled.payload["body"]["outcome"], "interrupted");
    assert_eq!(
        session
            .preview_goal_tick(&super::automatic::request(&session, "preview-after-fail"))
            .await
            .unwrap(),
        GoalTickDecisionV1::Advance,
        "goal must advance on recovery instead of deadlocking in Reconcile"
    );

    // Simulate an external edit to the previously unsettled file before Slice 2 starts.
    std::fs::write(root.path().join("source.txt"), "external-edit-v2\n").unwrap();

    // Slice 2: writes `extra.txt`, runs the host verification contract `echo verified`,
    // and receives step-judge ACHIEVED. Both inherited drifted `source.txt` and new
    // `extra.txt` must reconcile and verify cleanly without split-brain or stale lock.
    {
        let mut queue = client.scripted.lock().unwrap();
        queue.push_back(response(Message {
            role: "assistant".into(),
            content: vec![crate::llm::ContentBlock::ToolUse {
                id: "write-2".into(),
                name: "write".into(),
                input: serde_json::json!({
                    "file_path": "extra.txt",
                    "content": "slice-2 edit\n"
                }),
            }],
            reasoning_content: None,
            transcript_text: None,
            transcript_visibility: crate::llm::TranscriptVisibility::Wire,
        }));
        queue.push_back(response(Message {
            role: "assistant".into(),
            content: vec![crate::llm::ContentBlock::ToolUse {
                id: "verify-2".into(),
                name: "bash".into(),
                input: serde_json::json!({
                    "command": "echo verified"
                }),
            }],
            reasoning_content: None,
            transcript_text: None,
            transcript_visibility: crate::llm::TranscriptVisibility::Wire,
        }));
        queue.push_back(response(Message::assistant(
            "Verified both source.txt and extra.txt.",
        )));
        queue.push_back(response(Message::assistant(ACHIEVED)));
    }
    let slice2 = session
        .send("Recover, write extra.txt, and verify.", None)
        .await
        .expect("recovery slice must reconcile drifted unsettled debt and pass");
    assert!(
        slice2.text.contains("Verified"),
        "unexpected slice2.text: {:?}",
        slice2.text
    );

    let after_slice2 = facts(root.path());
    assert!(
        !crate::fact_control::has_unsettled_effects(&after_slice2),
        "turn.complete must settle inherited and current mutations"
    );
    assert!(
        after_slice2
            .iter()
            .any(|fact| fact.kind == "aster.goal.step.accepted"),
        "recovery slice must accept the current goal step"
    );
    let goal = session.goal_definition().unwrap().unwrap();
    assert_eq!(
        goal.ready_steps().first().unwrap().id,
        "verify",
        "step 1 must be marked completed and step 2 ready"
    );

    session.close().await;
    agent.close().await;
}

#[tokio::test(flavor = "multi_thread")]
async fn post_verification_drift_still_fails_closed_after_pre_start_drift_recovery() {
    let root = tempfile::tempdir().unwrap();
    std::fs::write(root.path().join("source.txt"), "initial\n").unwrap();
    let contract = crate::verification::VerificationContractV1::new(
        "workspace-suite",
        "echo verified",
        ["source.txt"],
    )
    .unwrap();
    let mut permission = crate::permissions::PermissionPolicy::new()
        .allow("write(*)")
        .allow("bash(*)");
    permission.default_decision = crate::permissions::PermissionDecision::Deny;
    let opts = options("goal-run")
        .with_assistant_final_response(true)
        .with_permission_policy(permission)
        .with_verification_contract(contract);
    let limits = super::automatic::policy(true, 8, 4, super::automatic::now_ms() + 600_000);
    let (agent, session, client) = fixture_with(root.path(), true, opts, Some(limits)).await;
    let response = |message: Message| LlmResponse {
        message,
        usage: TokenUsage {
            prompt_tokens: 5,
            completion_tokens: 2,
            total_tokens: 7,
            ..Default::default()
        },
        stop_reason: None,
        token_logprobs: vec![],
        meta: None,
    };
    {
        let mut queue = client.scripted.lock().unwrap();
        queue.push_back(response(Message {
            role: "assistant".into(),
            content: vec![crate::llm::ContentBlock::ToolUse {
                id: "write-late".into(),
                name: "write".into(),
                input: serde_json::json!({
                    "file_path": "source.txt",
                    "content": "verified-v1\n"
                }),
            }],
            reasoning_content: None,
            transcript_text: None,
            transcript_visibility: crate::llm::TranscriptVisibility::Wire,
        }));
        queue.push_back(response(Message {
            role: "assistant".into(),
            content: vec![crate::llm::ContentBlock::ToolUse {
                id: "verify-late".into(),
                name: "bash".into(),
                input: serde_json::json!({
                    "command": "echo verified"
                }),
            }],
            reasoning_content: None,
            transcript_text: None,
            transcript_visibility: crate::llm::TranscriptVisibility::Wire,
        }));
        queue.push_back(response(Message::assistant("Verified source.txt.")));
        queue.push_back(response(Message::assistant(ACHIEVED)));
    }
    let file = root.path().join("source.txt");
    *client.before_response.lock().unwrap() = Some(Box::new(move |call| {
        if call == 4 {
            // Mutate source.txt AFTER verification finished, during judgment.
            std::fs::write(&file, "tampered-during-judgment\n").unwrap();
        }
    }));
    let err = session
        .send("Write and verify, then tamper during judgment.", None)
        .await
        .unwrap_err();
    assert!(
        format!("{err:#}").contains("goal.evidence_stale"),
        "post-verification drift during judgment must still fail closed: {err:#}"
    );
    let after_drift = facts(root.path());
    assert!(
        !after_drift
            .iter()
            .any(|fact| fact.kind == "aster.goal.step.accepted" || fact.kind == "turn.complete"),
        "post-judgment drift must not accept the step or record turn.complete"
    );
    let settled = after_drift
        .iter()
        .rfind(|fact| fact.kind == "aster.goal.slice.settled")
        .expect("judged drift with known tool outcomes must settle the slice");
    assert_eq!(settled.payload["body"]["outcome"], "interrupted");
    assert!(
        crate::fact_control::has_unsettled_effects(&after_drift),
        "drifted edits stay unsettled mutation debt"
    );
    assert!(
        !crate::fact_control::has_unknown_tool_outcomes(&after_drift),
        "known tool receipts must not block slice closeout"
    );
    assert_eq!(
        session
            .preview_goal_tick(&super::automatic::request(&session, "preview-after-drift"))
            .await
            .unwrap(),
        GoalTickDecisionV1::Advance,
        "judged drift must not leave the goal in Reconcile"
    );

    *client.before_response.lock().unwrap() = None;
    {
        let mut queue = client.scripted.lock().unwrap();
        queue.push_back(response(Message {
            role: "assistant".into(),
            content: vec![crate::llm::ContentBlock::ToolUse {
                id: "write-recover".into(),
                name: "write".into(),
                input: serde_json::json!({
                    "file_path": "source.txt",
                    "content": "recovered-after-drift\n"
                }),
            }],
            reasoning_content: None,
            transcript_text: None,
            transcript_visibility: crate::llm::TranscriptVisibility::Wire,
        }));
        queue.push_back(response(Message {
            role: "assistant".into(),
            content: vec![crate::llm::ContentBlock::ToolUse {
                id: "verify-recover".into(),
                name: "bash".into(),
                input: serde_json::json!({
                    "command": "echo verified"
                }),
            }],
            reasoning_content: None,
            transcript_text: None,
            transcript_visibility: crate::llm::TranscriptVisibility::Wire,
        }));
        queue.push_back(response(Message::assistant(
            "Verified source.txt after the drift.",
        )));
        queue.push_back(response(Message::assistant(ACHIEVED)));
    }
    let recovered = session
        .send("Rewrite source.txt and verify the drifted edit.", None)
        .await
        .expect("follow-up slice must be admitted after interrupted settlement");
    assert!(
        recovered.text.contains("Verified"),
        "unexpected recovered.text: {:?}",
        recovered.text
    );
    let after_recovery = facts(root.path());
    assert!(
        after_recovery
            .iter()
            .any(|fact| fact.kind == "aster.goal.step.accepted"),
        "follow-up slice must accept the current goal step"
    );
    assert!(
        !crate::fact_control::has_unsettled_effects(&after_recovery),
        "turn.complete must settle the drifted edit"
    );
    session.close().await;
    agent.close().await;
}

#[tokio::test(flavor = "multi_thread")]
async fn goal_step_verification_subagent_accepts_despite_concurrent_external_edit() {
    let root = tempfile::tempdir().unwrap();
    std::fs::write(root.path().join("source.txt"), "verified target\n").unwrap();
    let external = root.path().join("unrelated.rs");
    std::fs::write(&external, "fn before() {}\n").unwrap();

    let mut permission = crate::permissions::PermissionPolicy::new()
        .allow("task(*)")
        .allow("read(*)");
    permission.default_decision = crate::permissions::PermissionDecision::Deny;
    let opts = options("goal-run")
        .with_manual_delegation_enabled(true)
        .with_permission_policy(permission);
    let (agent, session, client) = fixture(root.path(), true, opts).await;
    let response = |message: Message| LlmResponse {
        message,
        usage: TokenUsage {
            prompt_tokens: 5,
            completion_tokens: 2,
            total_tokens: 7,
            ..Default::default()
        },
        stop_reason: None,
        token_logprobs: vec![],
        meta: None,
    };
    let schema = serde_json::json!({
        "type": "object",
        "properties": {
            "status": { "type": "string", "enum": ["Passed", "Failed", "Blocked"] }
        },
        "required": ["status"],
        "additionalProperties": false
    });
    {
        let mut queue = client.scripted.lock().unwrap();
        // Call 1 (parent): delegate read-only verification subagent.
        queue.push_back(response(Message {
            role: "assistant".into(),
            content: vec![crate::llm::ContentBlock::ToolUse {
                id: "verify-task-1".into(),
                name: "task".into(),
                input: serde_json::json!({
                    "agent": "verification",
                    "description": "Verify source.txt",
                    "prompt": "Read source.txt and return structured status.",
                    "output_schema": schema,
                }),
            }],
            reasoning_content: None,
            transcript_text: None,
            transcript_visibility: crate::llm::TranscriptVisibility::Wire,
        }));
        // Call 2 (child verification subagent): call read("source.txt").
        queue.push_back(response(Message {
            role: "assistant".into(),
            content: vec![crate::llm::ContentBlock::ToolUse {
                id: "child-read-1".into(),
                name: "read".into(),
                input: serde_json::json!({ "file_path": "source.txt" }),
            }],
            reasoning_content: None,
            transcript_text: None,
            transcript_visibility: crate::llm::TranscriptVisibility::Wire,
        }));
        // Call 3 (child verification subagent): return structured Passed while an
        // external edit mutates `unrelated.rs` concurrently during this LLM call.
        queue.push_back(response(Message::assistant(r#"{"status":"Passed"}"#)));
        // Call 4 (parent): summarize verification.
        queue.push_back(response(Message::assistant(
            "Verification subagent confirmed source.txt.",
        )));
        // Call 5 (step judge): accept step.
        queue.push_back(response(Message::assistant(ACHIEVED)));
    }
    *client.before_response.lock().unwrap() = Some(Box::new(move |call| {
        if call == 3 {
            std::fs::write(
                &external,
                "fn modified_concurrently_outside_verifier() {}\n",
            )
            .unwrap();
        }
    }));

    let result = session
        .send("Verify source.txt with the verification subagent.", None)
        .await
        .expect("read-only verification subagent must not be broken by concurrent external edit");
    assert!(result.text.contains("Verification subagent"));

    let all_facts = facts(root.path());
    assert!(
        all_facts
            .iter()
            .any(|fact| fact.kind == "aster.goal.step.accepted"),
        "goal step must be accepted with verifier report intact"
    );
    let task_receipt = all_facts
        .iter()
        .find_map(|fact| {
            if fact.kind != "tool.result" {
                return None;
            }
            let receipt: aster_effect::ToolExecutionResultV1 =
                serde_json::from_value(fact.payload.get("receipt")?.clone()).ok()?;
            (receipt.identity.tool_call_id == "verify-task-1").then_some(receipt)
        })
        .expect("parent task receipt must be logged");
    assert!(
        task_receipt.effects.changes.is_empty(),
        "concurrent external edit must not leak into parent task receipt effects: {:?}",
        task_receipt.effects.changes
    );
    let goal = session.goal_definition().unwrap().unwrap();
    assert_eq!(goal.ready_steps().first().unwrap().id, "verify");

    session.close().await;
    agent.close().await;
}
