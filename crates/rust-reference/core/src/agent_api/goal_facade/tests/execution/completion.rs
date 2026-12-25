#![cfg(test)]

use super::acceptance::{script, VerifySource};
use super::automatic::ACHIEVED;
use super::settlement::{complete_slice, facts, opts, seq_of, tick, SOURCE};
use super::*;
use crate::goal_control::GoalTickDecisionV1;

/// A host that runs the next ready step through the original send path.
async fn host(root: &std::path::Path) -> (Agent, AgentSession, Arc<GoalClient>) {
    let agent = Agent::from_config(fixture_config(None)).await.unwrap();
    let client = Arc::new(GoalClient::default());
    let session = agent
        .build_session(
            root.display().to_string(),
            client.clone(),
            &opts()
                .with_planning_mode(crate::PlanningMode::Enabled)
                .with_goal_tracking(true),
        )
        .unwrap();
    session
        .register_dynamic_tool(Arc::new(VerifySource(SOURCE.into())))
        .unwrap();
    (agent, session, client)
}

/// Accept `inspect`, then run `verify`, the plan's last step, with `judgment`.
async fn last_step(root: &std::path::Path, judgment: &str) -> Vec<String> {
    complete_slice(root).await;
    let (agent, session, client) = host(root).await;
    script(&client, judgment);
    session
        .send("Execute the admitted current step.", None)
        .await
        .unwrap();
    let inputs = client.inputs.lock().unwrap().clone();
    session.close().await;
    agent.close().await;
    inputs
}

fn kinds(facts: &[aster_effect::Fact]) -> Vec<&str> {
    facts
        .iter()
        .filter(|fact| fact.kind.starts_with("aster.goal."))
        .map(|fact| fact.kind.as_str())
        .collect()
}

#[tokio::test(flavor = "multi_thread")]
async fn the_last_step_judges_the_goal_and_its_owner_records_completion_once() {
    let root = tempfile::tempdir().unwrap();
    let inputs = last_step(root.path(), ACHIEVED).await;
    let judge = &inputs[2];
    assert!(judge.contains("All original checks pass"));
    assert!(judge.contains("This is the plan's last step"));
    assert!(judge.contains("Repair existing callers"));
    assert!(
        judge.contains(
            "- inspect: Inspect the original source (criteria: Original source is checked)"
        ),
        "{judge}"
    );
    let all = facts(root.path());
    let tail = &kinds(&all)[kinds(&all).len() - 4..];
    assert_eq!(
        tail,
        [
            "aster.goal.slice.admitted",
            "aster.goal.step.accepted",
            "aster.goal.slice.settled",
            "aster.goal.completed"
        ]
    );
    let accepted = all
        .iter()
        .filter(|fact| fact.kind == "aster.goal.step.accepted")
        .collect::<Vec<_>>();
    assert!(accepted[0].payload["body"].get("closes_goal").is_none());
    assert_eq!(accepted[1].payload["body"]["closes_goal"], true);
    let completed = all.last().unwrap();
    assert_eq!(completed.payload["body"]["step_sequence"], accepted[1].seq);
    assert_eq!(
        completed.payload["body"]["settle_sequence"],
        completed.seq - 1
    );

    let (agent, session, client) = host(root.path()).await;
    let goal = session.goal_definition().unwrap().unwrap();
    assert_eq!(goal.state, GoalState::Completed);
    assert_eq!(goal.goal_sequence, completed.seq);
    assert_eq!(
        session.preview_goal_tick(&tick(&session)).await.unwrap(),
        GoalTickDecisionV1::Complete
    );
    assert_eq!(session.reconcile_goal_slices().unwrap(), 0);
    let workspace = goal.binding.workspace.clone();
    let fold = |facts: &[aster_effect::Fact]| {
        crate::goal_control::definition_from_facts(facts, "goal-run", &workspace, None)
    };
    for field in ["step_sequence", "settle_sequence"] {
        let mut forged = all.clone();
        forged.last_mut().unwrap().payload["body"][field] = serde_json::json!(1);
        assert!(fold(&forged).is_err(), "{field}");
    }
    let mut early = all[..all.len() - 2].to_vec();
    let mut copy = completed.clone();
    copy.seq = early.last().unwrap().seq + 1;
    early.push(copy);
    assert!(fold(&early).is_err(), "completion before the last closeout");
    let mut repeated = all.clone();
    let mut copy = completed.clone();
    copy.seq += 1;
    repeated.push(copy);
    assert!(fold(&repeated).is_err(), "one completion per goal");
    assert_eq!(facts(root.path()), all);
    assert_eq!(client.calls.load(Ordering::SeqCst), 0);
    session.close().await;
    agent.close().await;
}

#[tokio::test(flavor = "multi_thread")]
async fn an_unmet_goal_criterion_keeps_the_last_step_open_and_the_goal_active() {
    let root = tempfile::tempdir().unwrap();
    last_step(
        root.path(),
        r#"{"achieved":false,"progress":0.9,"remaining_criteria":["All original checks pass"]}"#,
    )
    .await;
    let all = facts(root.path());
    assert_eq!(
        all.iter()
            .filter(|fact| fact.kind == "aster.goal.step.accepted")
            .count(),
        1
    );
    assert!(!all.iter().any(|fact| fact.kind == "aster.goal.completed"));
    assert_eq!(all.last().unwrap().kind, "aster.goal.slice.settled");
    let (agent, session, _) = host(root.path()).await;
    let goal = session.goal_definition().unwrap().unwrap();
    assert_eq!(goal.state, GoalState::Active);
    assert_eq!(goal.ready_steps().first().unwrap().id, "verify");
    session.close().await;
    agent.close().await;
}

/// Admission reconciles a known earlier outcome before starting the last step.
#[tokio::test(flavor = "multi_thread")]
async fn admission_reconciles_an_earlier_unclosed_slice_before_the_last_step() {
    let root = tempfile::tempdir().unwrap();
    complete_slice(root.path()).await;
    let first = seq_of(&facts(root.path()), "aster.goal.step.accepted");
    let log = aster_effect::FileLog::open(crate::session_folder::effect_log_dir(
        root.path(),
        "goal-run",
    ))
    .unwrap();
    log.truncate_after(&crate::fact_control::thread_for_session("goal-run"), first)
        .unwrap();
    drop(log);
    let (agent, session, client) = host(root.path()).await;
    let before = facts(root.path());
    assert_eq!(before.last().unwrap().seq, first);
    assert_eq!(
        session.preview_goal_tick(&tick(&session)).await.unwrap(),
        GoalTickDecisionV1::Reconcile
    );
    assert_eq!(facts(root.path()), before);

    script(&client, ACHIEVED);
    session
        .send("Execute the admitted current step.", None)
        .await
        .unwrap();
    let all = facts(root.path());
    assert_eq!(&all[..before.len()], before.as_slice());
    let appended = &all[before.len()..];
    assert_eq!(
        kinds(appended),
        [
            "aster.goal.slice.settled",
            "aster.goal.slice.admitted",
            "aster.goal.step.accepted",
            "aster.goal.slice.settled",
            "aster.goal.completed",
        ]
    );
    let reconciled = &appended[0].payload["body"];
    assert_eq!(reconciled["outcome"], "interrupted");
    assert_eq!(reconciled["step_sequence"], first);
    assert!(reconciled["usage"].is_null());

    let calls = client.calls.load(Ordering::SeqCst);
    assert_eq!(session.reconcile_goal_slices().unwrap(), 0);
    assert_eq!(facts(root.path()), all);
    assert_eq!(
        session.goal_definition().unwrap().unwrap().state,
        GoalState::Completed
    );
    assert_eq!(client.calls.load(Ordering::SeqCst), calls, "no model call");
    session.close().await;
    agent.close().await;
}

/// The owner stops after accepting the last step, or after its closeout:
/// another host closes the slice and records completion once, with no model call.
#[tokio::test(flavor = "multi_thread")]
async fn a_stopped_owner_after_the_last_acceptance_completes_on_reconcile() {
    let probe = tempfile::tempdir().unwrap();
    last_step(probe.path(), ACHIEVED).await;
    let reference = facts(probe.path());
    let accepted = reference
        .iter()
        .rfind(|fact| fact.kind == "aster.goal.step.accepted")
        .unwrap()
        .seq;
    for (stop, appended) in [(accepted, 2), (accepted + 1, 1)] {
        let root = tempfile::tempdir().unwrap();
        last_step(root.path(), ACHIEVED).await;
        let log = aster_effect::FileLog::open(crate::session_folder::effect_log_dir(
            root.path(),
            "goal-run",
        ))
        .unwrap();
        log.truncate_after(&crate::fact_control::thread_for_session("goal-run"), stop)
            .unwrap();
        drop(log);
        let (agent, session, client) = host(root.path()).await;
        assert_eq!(
            session.preview_goal_tick(&tick(&session)).await.unwrap(),
            GoalTickDecisionV1::Reconcile
        );
        assert_eq!(session.reconcile_goal_slices().unwrap(), appended);
        assert_eq!(session.reconcile_goal_slices().unwrap(), 0);
        let after = facts(root.path());
        assert_eq!(after.last().unwrap().kind, "aster.goal.completed");
        assert_eq!(
            after.last().unwrap().payload["body"]["step_sequence"],
            accepted
        );
        assert_eq!(
            seq_of(&after, "aster.goal.completed"),
            after.last().unwrap().seq
        );
        assert_eq!(
            session.goal_definition().unwrap().unwrap().state,
            GoalState::Completed
        );
        assert_eq!(
            session.preview_goal_tick(&tick(&session)).await.unwrap(),
            GoalTickDecisionV1::Complete
        );
        assert_eq!(client.calls.load(Ordering::SeqCst), 0);
        assert_eq!(session.recorded_usage_tokens(), (0, 0, 0));
        session.close().await;
        agent.close().await;
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn advisory_session_upgrades_to_contract_enforced_when_goal_is_active() {
    let root = tempfile::tempdir().unwrap();
    complete_slice(root.path()).await;
    let agent = Agent::from_config(fixture_config(None)).await.unwrap();
    let client = Arc::new(GoalClient::default());
    let session = agent
        .build_session(
            root.path().display().to_string(),
            client.clone(),
            &opts()
                .with_completion_policy(crate::harness_loop::CompletionPolicy::Advisory)
                .with_planning_mode(crate::PlanningMode::Enabled)
                .with_goal_tracking(true)
                .with_permission_policy(crate::permissions::PermissionPolicy::new().allow("*")),
        )
        .unwrap();
    {
        let mut responses = client.scripted.lock().unwrap();
        for message in [
            Message {
                role: "assistant".into(),
                content: vec![crate::llm::ContentBlock::ToolUse {
                    id: "write-unverified".into(),
                    name: "write".into(),
                    input: serde_json::json!({
                        "file_path": "goal-output.txt",
                        "content": "unverified"
                    }),
                }],
                reasoning_content: None,
                transcript_text: None,
                transcript_visibility: crate::llm::TranscriptVisibility::Wire,
            },
            Message::assistant("Wrote goal-output.txt without verification."),
            Message::assistant(ACHIEVED),
        ] {
            responses.push_back(LlmResponse {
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
            });
        }
    }

    let error = session
        .send("Execute the active goal step.", None)
        .await
        .expect_err(
            "active goal must upgrade Advisory to ContractEnforced and reject unverified mutation",
        );
    assert!(
        error.to_string().contains("no bound Passed verification"),
        "{error}"
    );
    let after = facts(root.path());
    assert!(
        !after
            .iter()
            .any(|fact| fact.kind == "turn.complete" && fact.payload["terminal"] == "unverified"),
        "goal run must never settle as Unverified"
    );

    session.close().await;
    agent.close().await;
}
