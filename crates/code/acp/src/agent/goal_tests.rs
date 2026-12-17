#![cfg(test)]

use super::{test_launch, AsterCodeAgent};
use agent_client_protocol::{self as acp, Agent as _};
use aster_core::goal_control::{
    GoalCommandKindV1, GoalDefinitionCommandV1, GoalImportSourceV1, GoalState,
};
use aster_core::workspace::WorkspaceServices;

mod planning;
mod presentation;

#[tokio::test]
async fn goal_state_snapshot_previews_tick_without_queueing_or_appending_facts() {
    let root = tempfile::tempdir().unwrap();
    let (mut launch, provider) =
        planning::launch(root.path().join("sessions"), planning::SIMPLE_PLAN).await;
    launch.workspace = root.path().into();
    let host = AsterCodeAgent::new(launch);
    let id = host
        .new_session(acp::NewSessionRequest::new(root.path()))
        .await
        .unwrap()
        .session_id;
    let (session, queue) = {
        let sessions = host.sessions.lock().await;
        let live = &sessions[id.0.as_ref()];
        (live.session.clone(), live.turn_queue.clone())
    };
    crate::goal::bind_task_goal(&session, "Read this synthetic workspace.", async |_| {})
        .await
        .unwrap();
    provider.await.unwrap();
    let thread = aster_core::fact_control::thread_for_session(session.session_id());
    let before = aster_core::fact_control::read_workspace_facts(root.path(), &thread).unwrap();
    let permit = queue.acquire_owned().await.unwrap();
    let value = tokio::time::timeout(
        std::time::Duration::from_millis(500),
        ext(
            &host,
            "aster/goal/state",
            serde_json::json!({"session_id":id.0}),
        ),
    )
    .await
    .expect("read-only state must not wait behind a running prompt")
    .unwrap();
    drop(permit);
    assert_eq!(value["definition"]["state"], "active");
    assert_eq!(
        aster_core::fact_control::read_workspace_facts(root.path(), &thread).unwrap(),
        before
    );
    assert_eq!(
        value["tick"], "advance",
        "the host needs an authoritative typed next decision"
    );
    crate::goal::apply_bound_goal(
        &session,
        &crate::goal::GoalOp::Pause,
        crate::goal::GoalLanguage::English,
        async |_| {},
    )
    .await
    .unwrap();
    let paused = ext(
        &host,
        "aster/goal/state",
        serde_json::json!({"session_id":id.0}),
    )
    .await
    .unwrap();
    assert_eq!(paused["definition"]["state"], "paused");
    assert_eq!(paused["tick"], "paused");
    crate::goal::apply_bound_goal(
        &session,
        &crate::goal::GoalOp::Clear,
        crate::goal::GoalLanguage::English,
        async |_| {},
    )
    .await
    .unwrap();
    let cancelled = ext(
        &host,
        "aster/goal/state",
        serde_json::json!({"session_id":id.0}),
    )
    .await
    .unwrap();
    assert_eq!(cancelled["definition"]["state"], "cancelled");
    assert_eq!(cancelled.get("tick"), Some(&serde_json::Value::Null));
    session.close().await;
}

#[tokio::test]
async fn explicit_new_goals_use_default_bounds_and_trusted_disable_wins() {
    for disabled in [false, true] {
        let root = tempfile::tempdir().unwrap();
        let (mut launch, provider) =
            planning::launch(root.path().join("store"), planning::SIMPLE_PLAN).await;
        launch.workspace = root.path().into();
        if disabled {
            let mut policy =
                crate::goal::default_continuation_policy(crate::goal::host_clock_ms().unwrap())
                    .unwrap();
            policy.automatic_enabled = false;
            launch.config.goal_control = Some(policy);
        }
        let host = AsterCodeAgent::new(launch);
        let id = host
            .new_session(acp::NewSessionRequest::new(root.path()))
            .await
            .unwrap()
            .session_id;
        let session = host
            .sessions
            .lock()
            .await
            .get(id.0.as_ref())
            .unwrap()
            .session
            .clone();
        assert!(session.goal_definition().unwrap().is_none());
        let reply = crate::goal::apply_bound_goal(
            &session,
            &crate::goal::GoalOp::Set("Explicit user outcome".into()),
            crate::goal::GoalLanguage::English,
            async |_| {},
        )
        .await
        .unwrap()
        .unwrap();
        assert!(reply.tick);
        assert_eq!(reply.can_advance, !disabled);
        provider.await.unwrap();
        let view = session.goal_definition().unwrap().unwrap();
        assert_eq!(view.goal.description, "Explicit user outcome");
        assert!(view.plan_accepted);
        assert_eq!(
            view.binding.work_policy_digest,
            session.work_policy_digest().unwrap()
        );
        match crate::goal::bound_goal_step(&session).await.unwrap() {
            crate::goal::BoundGoalStep::Advance(_) => assert!(!disabled),
            crate::goal::BoundGoalStep::Stopped(
                aster_core::goal_control::GoalTickDecisionV1::BudgetExhausted,
            ) => assert!(disabled),
            _ => panic!("unexpected default goal decision"),
        }
        let thread = aster_core::fact_control::thread_for_session(session.session_id());
        let facts = aster_core::fact_control::read_workspace_facts(root.path(), &thread).unwrap();
        assert!(!facts.iter().any(|fact| fact.kind == "model.turn"));
        session.close().await;
    }
}

#[tokio::test]
async fn chinese_goal_status_is_concise_and_does_not_claim_completion_when_paused() {
    use crate::goal::{apply_bound_goal, GoalLanguage, GoalOp};

    let root = tempfile::tempdir().unwrap();
    let (launch, provider) =
        planning::launch(root.path().join("store"), planning::SIMPLE_PLAN).await;
    let host = AsterCodeAgent::new(launch);
    let id = host
        .new_session(acp::NewSessionRequest::new(root.path()))
        .await
        .unwrap()
        .session_id;
    let session = host.sessions.lock().await[&id.0.to_string()]
        .session
        .clone();
    let objective = "完成 instruction.md 中的全部要求";
    let language = GoalLanguage::from_host(Some("zh-CN"));
    let created = apply_bound_goal(
        &session,
        &GoalOp::Set(objective.into()),
        language,
        async |_| {},
    )
    .await
    .unwrap()
    .unwrap();
    provider.await.unwrap();
    let planning_usage = session.recorded_usage_tokens();
    assert_eq!(planning_usage, (11, 7, 18));
    assert_eq!(
        created.reply,
        "目标进行中\n已完成 0/1 项。\n下一步：Complete the explicit task"
    );
    assert!(!created.reply.contains(objective));
    assert_eq!(
        session.goal_definition().unwrap().unwrap().goal.description,
        objective
    );

    let retry = GoalOp::Set(objective.into());
    let active = apply_bound_goal(&session, &retry, language, async |_| {})
        .await
        .unwrap()
        .unwrap();
    assert!(active.tick);
    assert_eq!(active.reply, created.reply);

    let conflict = prompt(&host, &id, "/goal 完成其他任务")
        .await
        .unwrap_err()
        .data
        .unwrap();
    let message = conflict["message"].as_str().unwrap();
    assert!(
        message.contains("原目标") && message.contains("/goal resume"),
        "{message}"
    );
    assert_eq!(
        conflict["recovery"]["actions"],
        serde_json::json!(["/goal status", "/goal resume", "/new"])
    );

    let paused = apply_bound_goal(&session, &GoalOp::Pause, language, async |_| {})
        .await
        .unwrap()
        .unwrap();
    assert_eq!(
        paused.reply,
        "目标已暂停\n已完成 0/1 项。\n发送 /goal resume 可继续执行。"
    );
    assert!(!paused.tick);
    assert!(!paused.can_advance);
    let resumed = apply_bound_goal(&session, &retry, language, async |_| {})
        .await
        .unwrap()
        .unwrap();
    assert!(resumed.tick);
    assert_eq!(resumed.reply, created.reply);
    let cleared = apply_bound_goal(&session, &GoalOp::Clear, language, async |_| {})
        .await
        .unwrap()
        .unwrap();
    assert_eq!(
        cleared.reply,
        "目标已取消\n已完成 0/1 项。\n可新建会话开始其他任务。"
    );
    let stopped = apply_bound_goal(&session, &retry, language, async |_| {})
        .await
        .unwrap()
        .unwrap();
    assert!(!stopped.tick);
    assert!(stopped.reply.contains("目标已取消"));
    let ended = prompt(&host, &id, "/goal 完成其他任务")
        .await
        .unwrap_err()
        .data
        .unwrap();
    assert_eq!(
        ended["recovery"]["actions"],
        serde_json::json!(["/goal status", "/new"])
    );
    assert!(!ended["message"].as_str().unwrap().contains("/goal resume"));
    assert!(!cleared.reply.contains("目标已完成"));
    assert_eq!(
        session.recorded_usage_tokens(),
        planning_usage,
        "retries and controls do not replan an accepted goal"
    );
    session.close().await;
}

async fn prompt(
    agent: &AsterCodeAgent,
    id: &acp::SessionId,
    text: &str,
) -> acp::Result<acp::PromptResponse> {
    agent
        .prompt(acp::PromptRequest::new(
            id.clone(),
            vec![acp::ContentBlock::Text(acp::TextContent::new(text))],
        ))
        .await
}

async fn preview(
    agent: &AsterCodeAgent,
    id: &acp::SessionId,
    expected_source: serde_json::Value,
) -> acp::Result<serde_json::Value> {
    let raw = serde_json::value::to_raw_value(&serde_json::json!({
        "session_id":id.0.as_ref(), "expected_source":expected_source
    }))
    .unwrap();
    let response = agent
        .ext_method(acp::ExtRequest::new(
            "aster/goal/import/preview",
            raw.into(),
        ))
        .await?;
    Ok(serde_json::from_str(response.0.get()).unwrap())
}

async fn import(
    agent: &AsterCodeAgent,
    command: &GoalDefinitionCommandV1,
) -> acp::Result<serde_json::Value> {
    let raw = serde_json::value::to_raw_value(command).unwrap();
    let response = agent
        .ext_method(acp::ExtRequest::new("aster/goal/import", raw.into()))
        .await?;
    Ok(serde_json::from_str(response.0.get()).unwrap())
}

async fn ext(
    agent: &AsterCodeAgent,
    method: &'static str,
    params: serde_json::Value,
) -> acp::Result<serde_json::Value> {
    let raw = serde_json::value::to_raw_value(&params).unwrap();
    let response = agent
        .ext_method(acp::ExtRequest::new(method, raw.into()))
        .await?;
    Ok(serde_json::from_str(response.0.get()).unwrap())
}

fn goal_ref(kind: &str, operation_id: &str, view: &serde_json::Value) -> serde_json::Value {
    serde_json::json!({
        "kind": kind, "operation_id": operation_id,
        "goal_id": view["binding"]["goal_id"], "session_id": view["binding"]["session_id"],
        "workspace": view["binding"]["workspace"], "work_policy_digest": null,
        "expected_goal_revision": view["binding"]["goal_revision"],
        "expected_plan_revision": view["plan_revision"],
        "expected_goal_sequence": view["goal_sequence"],
    })
}

#[tokio::test]
async fn bound_goal_verbs_and_typed_commands_share_core_and_respect_host_disable() {
    let root = tempfile::tempdir().unwrap();
    let mut launch = test_launch(Some(root.path().join("sessions")));
    launch.workspace = root.path().to_owned();
    let mut policy =
        crate::goal::default_continuation_policy(crate::goal::host_clock_ms().unwrap()).unwrap();
    policy.automatic_enabled = false;
    launch.config.goal_control = Some(policy);
    let host = AsterCodeAgent::new(launch);
    let id = host
        .new_session(
            acp::NewSessionRequest::new(root.path()).meta(
                serde_json::json!({"asterEngineering":{"policy":"none"}})
                    .as_object()
                    .unwrap()
                    .clone(),
            ),
        )
        .await
        .unwrap()
        .session_id;
    let session = host
        .sessions
        .lock()
        .await
        .get(id.0.as_ref())
        .unwrap()
        .session
        .clone();
    let thread = aster_core::fact_control::thread_for_session(session.session_id());
    let facts = || aster_core::fact_control::read_workspace_facts(root.path(), &thread).unwrap();
    let state = || async {
        ext(
            &host,
            "aster/goal/state",
            serde_json::json!({"session_id": id.0}),
        )
        .await
        .unwrap()["definition"]
            .clone()
    };
    let unbound = ext(
        &host,
        "aster/goal/state",
        serde_json::json!({"session_id": id.0}),
    )
    .await
    .unwrap();
    assert_eq!(
        unbound,
        serde_json::json!({"definition": null, "work_policy_digest": null, "tick": null})
    );
    assert!(ext(
        &host,
        "aster/goal/state",
        serde_json::json!({"session_id": id.0, "x": 1})
    )
    .await
    .is_err());
    assert!(ext(
        &host,
        "aster/goal/state",
        serde_json::json!({"session_id": "unknown"})
    )
    .await
    .is_err());

    let workspace = WorkspaceServices::local(session.workspace())
        .workspace_ref()
        .clone();
    let create = serde_json::json!({
        "kind": "create", "operation_id": "acp-create", "goal_id": "acp-goal",
        "session_id": id.0, "workspace": workspace,
        "goal": {
            "description": "Report the release code", "success_criteria": ["Reported exactly"],
            "progress": 0.0, "achieved": false, "created_at": 1, "achieved_at": null,
        },
        "non_goals": [], "scope_fact_sequences": [], "work_policy_digest": null,
        "expected_goal_revision": null, "expected_plan_revision": null,
        "expected_goal_sequence": null,
    });
    let mut unknown = create.clone();
    unknown["unexpected"] = true.into();
    let error = ext(&host, "aster/goal/definition", unknown)
        .await
        .unwrap_err();
    assert!(format!("{error:?}").contains("unknown field"), "{error:?}");
    assert_eq!(state().await, serde_json::Value::Null);
    assert!(facts().is_empty(), "a refused command records nothing");

    host.goals.lock().await.insert(
        id.0.to_string(),
        crate::goal::DurableGoal {
            objective: "Stale legacy projection".into(),
            paused: false,
        },
    );
    let created = ext(&host, "aster/goal/definition", create).await.unwrap();
    assert_eq!(created["state"], "active");
    assert_eq!(state().await, created);
    assert!(
        !host.goals.lock().await.contains_key(id.0.as_ref()),
        "binding retires the legacy projection, so GoalAchieved has nothing to retire"
    );
    let mut propose = goal_ref("propose_plan", "acp-propose", &created);
    propose["proposal_sequence"] = serde_json::Value::Null;
    propose["plan"] = serde_json::json!({
        "goal": "Release check", "complexity": "Simple", "required_tools": [], "estimated_steps": 1,
        "steps": [{"id": "report", "content": "Report the release code", "status": "pending",
                   "priority": "medium", "success_criteria": "Reported exactly"}],
    });
    let proposed = ext(&host, "aster/goal/plan", propose).await.unwrap();
    let mut accept = goal_ref("accept_plan", "acp-accept", &proposed);
    accept["plan"] = serde_json::Value::Null;
    accept["proposal_sequence"] = proposed["plan_fact_sequence"].clone();
    let accepted = ext(&host, "aster/goal/plan", accept).await.unwrap();
    assert_eq!(accepted["plan_accepted"], true);

    // No typed method is a wake: a tick is not a control command.
    let bound = facts();
    assert!(ext(
        &host,
        "aster/goal/control",
        goal_ref("tick", "acp-tick", &accepted)
    )
    .await
    .is_err());
    let error = prompt(&host, &id, "/goal Replace the objective")
        .await
        .unwrap_err();
    assert!(format!("{error:?}").contains("goal.condition_unsupported"));
    assert!(
        crate::goal::apply_session_goal(&session, crate::goal::GoalOp::Set("Legacy".into()))
            .await
            .is_err(),
        "the legacy writer cannot advance a bound session"
    );
    assert!(prompt(&host, &id, "/goal status").await.is_ok());
    assert_eq!(facts(), bound, "refusals and status record nothing");

    let state_of = || async { session.goal_definition().unwrap().unwrap().state };
    assert!(prompt(&host, &id, "/goal pause").await.is_ok());
    assert_eq!(state_of().await, GoalState::Paused);
    let paused = facts();
    assert_eq!(paused.last().unwrap().kind, "aster.goal.paused");
    assert!(prompt(&host, &id, "/goal pause").await.is_ok());
    assert_eq!(facts(), paused, "pausing a paused goal records nothing");

    // Resume asks Core for one slice; without trusted bounds Core starts none.
    assert!(prompt(&host, &id, "/goal resume").await.is_ok());
    assert_eq!(state_of().await, GoalState::Active);
    let resumed = facts();
    assert_eq!(resumed.len(), paused.len() + 1);
    assert_eq!(resumed.last().unwrap().kind, "aster.goal.resumed");
    assert!(prompt(&host, &id, "/goal resume").await.is_ok());
    assert_eq!(facts(), resumed);
    assert!(session.runs().await.is_empty());
    assert_eq!(session.recorded_usage_tokens(), (0, 0, 0));

    assert!(prompt(&host, &id, "/goal clear").await.is_ok());
    assert_eq!(state_of().await, GoalState::Cancelled);
    let cancelled = facts();
    assert!(prompt(&host, &id, "/goal pause").await.is_err());
    assert!(prompt(&host, &id, "/goal resume").await.is_ok());
    assert_eq!(
        facts(),
        cancelled,
        "a finished goal neither resumes nor ticks"
    );
    assert!(!host.goals.lock().await.contains_key(id.0.as_ref()));
    session.close().await;
}

#[tokio::test]
async fn bound_goal_clear_uses_original_facts_and_keeps_legacy_source_after_acp_reload() {
    // Keep the multi-host journey off the test thread's stack.
    Box::pin(prove_bound_clear(false)).await;
}

#[tokio::test]
#[ignore = "requires ASTER_CONFIG_FILE and the live boyue/deepseek-v4-flash model"]
async fn bound_goal_clear_retains_real_model_history_through_acp_reload() {
    Box::pin(prove_bound_clear(true)).await;
}

async fn prove_bound_clear(real_model: bool) {
    let root = tempfile::tempdir().unwrap();
    let mut launch = if real_model {
        let config = std::env::var_os("ASTER_CONFIG_FILE").expect("explicit live ACL path");
        let mut launch =
            crate::config::load_launch_config(root.path().to_owned(), Some(config.into())).unwrap();
        assert!(launch
            .config
            .find_provider("boyue")
            .unwrap()
            .models
            .iter()
            .any(|model| model.id == "deepseek-v4-flash"));
        launch.model_id = "boyue/deepseek-v4-flash".into();
        launch.config.default_model = Some(launch.model_id.clone());
        launch.config.sessions_dir = Some(root.path().join("sessions"));
        launch
    } else {
        test_launch(Some(root.path().join("sessions")))
    };
    launch.workspace = root.path().to_owned();
    let legacy = crate::goal::DurableGoal {
        objective: "Retain this legacy source".into(),
        // Keep the unrelated live turn from retiring the legacy source.
        paused: real_model,
    };
    std::fs::create_dir_all(root.path().join(".aster")).unwrap();
    std::fs::write(
        root.path().join(".aster/durable-goal.json"),
        serde_json::to_vec(&legacy).unwrap(),
    )
    .unwrap();
    let path = root.path().join(".aster/durable-goal.json");
    let original_file = std::fs::read(&path).unwrap();
    let host = AsterCodeAgent::new(launch.clone());
    let opened = host
        .new_session(
            acp::NewSessionRequest::new(root.path()).meta(
                serde_json::json!({"asterEngineering":{"policy":"none"}})
                    .as_object()
                    .unwrap()
                    .clone(),
            ),
        )
        .await
        .unwrap();
    let id = opened.session_id;
    assert!(!host.goals.lock().await.contains_key(id.0.as_ref()));
    assert!(prompt(&host, &id, "/goal status").await.is_ok());
    let session = host
        .sessions
        .lock()
        .await
        .get(id.0.as_ref())
        .unwrap()
        .session
        .clone();
    assert!(
        session.goal_definition().unwrap().is_none(),
        "legacy workspace data is not adopted"
    );
    let initial_usage = session.recorded_usage_tokens();
    let thread = aster_core::fact_control::thread_for_session(session.session_id());
    let initial_facts =
        aster_core::fact_control::read_workspace_facts(root.path(), &thread).unwrap();
    let selected = preview(&host, &id, serde_json::Value::Null).await.unwrap();
    assert_eq!(selected["goal"]["objective"], legacy.objective);
    assert_eq!(selected["goal"]["paused"], legacy.paused);
    assert_eq!(
        preview(&host, &id, selected["source"].clone())
            .await
            .unwrap(),
        selected
    );
    assert!(preview(
        &host,
        &acp::SessionId::new("unknown"),
        serde_json::Value::Null
    )
    .await
    .is_err());
    let mut changed = original_file.clone();
    changed.push(b'\n');
    std::fs::write(&path, changed).unwrap();
    assert!(preview(&host, &id, selected["source"].clone())
        .await
        .is_err());
    std::fs::write(&path, &original_file).unwrap();
    assert!(session.goal_definition().unwrap().is_none());
    assert_eq!(session.recorded_usage_tokens(), initial_usage);
    assert_eq!(
        aster_core::fact_control::read_workspace_facts(root.path(), &thread).unwrap(),
        initial_facts
    );
    if real_model {
        let marker = uuid::Uuid::new_v4().to_string();
        std::fs::write(root.path().join("goal-source.txt"), &marker).unwrap();
        let started = std::time::Instant::now();
        let response = tokio::time::timeout(
            std::time::Duration::from_secs(180),
            prompt(
                &host,
                &id,
                "Read goal-source.txt and quote its one-line value.",
            ),
        )
        .await
        .expect("bounded live turn")
        .unwrap_or_else(|error| {
            let tail =
                aster_core::fact_control::read_workspace_facts(root.path(), &thread).map(|facts| {
                    facts
                        .into_iter()
                        .rev()
                        .take(16)
                        .map(|fact| (fact.seq, fact.kind))
                        .collect::<Vec<_>>()
                });
            panic!(
                "live ACP failed: {error:?}; usage={:?}; fact tail={tail:?}",
                session.recorded_usage_tokens()
            );
        });
        assert_eq!(response.stop_reason, acp::StopReason::EndTurn);
        assert!(session
            .durable_transcript()
            .iter()
            .any(|message| message.role == "assistant" && message.text().contains(&marker)));
        assert!(session.recorded_usage_tokens().0 > 0);
        eprintln!(
            "ACP-BOUND-CLEAR model={} elapsed_ms={} usage={:?}",
            launch.model_id,
            started.elapsed().as_millis(),
            session.recorded_usage_tokens()
        );
    }
    let usage = session.recorded_usage_tokens();
    let backend = WorkspaceServices::local(session.workspace());
    let command = GoalDefinitionCommandV1 {
        kind: GoalCommandKindV1::Create,
        import_source: Some(GoalImportSourceV1 {
            identity: serde_json::from_value(selected["source"].clone()).unwrap(),
            paused: legacy.paused,
        }),
        operation_id: "host-create".into(),
        goal_id: "host-bound".into(),
        session_id: session.session_id().into(),
        workspace: backend.workspace_ref().clone(),
        goal: aster_core::planning::AgentGoal::new(legacy.objective.clone())
            .with_criteria(vec!["The original history remains available".into()]),
        non_goals: vec![],
        scope_fact_sequences: vec![],
        work_policy_digest: None,
        expected_goal_revision: None,
        expected_plan_revision: None,
        expected_goal_sequence: None,
    };
    let unbound_facts =
        aster_core::fact_control::read_workspace_facts(root.path(), &thread).unwrap();
    assert!(session.apply_goal_definition(command.clone()).is_err());
    for variant in 0..4 {
        let mut bad = command.clone();
        match variant {
            0 => bad.goal.success_criteria.clear(),
            1 => bad.goal.description = "Different objective".into(),
            2 => bad.import_source.as_mut().unwrap().paused = !legacy.paused,
            _ => {
                let mut changed = original_file.clone();
                changed.push(b'\n');
                std::fs::write(&path, changed).unwrap();
            }
        }
        assert!(import(&host, &bad).await.is_err(), "variant {variant}");
        assert!(session.goal_definition().unwrap().is_none());
        assert_eq!(
            aster_core::fact_control::read_workspace_facts(root.path(), &thread).unwrap(),
            unbound_facts
        );
        std::fs::write(&path, &original_file).unwrap();
    }
    let queue = host
        .sessions
        .lock()
        .await
        .get(id.0.as_ref())
        .unwrap()
        .turn_queue
        .clone();
    let permit = queue.acquire_owned().await.unwrap();
    let mut admission = Box::pin(import(&host, &command));
    assert!(
        tokio::time::timeout(std::time::Duration::from_millis(20), &mut admission)
            .await
            .is_err(),
        "import must serialize behind the original ACP turn queue"
    );
    assert!(session.goal_definition().unwrap().is_none());
    drop(permit);
    let imported = admission.await.unwrap();
    let definition = session.goal_definition().unwrap().unwrap();
    assert_eq!(
        definition.state,
        if legacy.paused {
            GoalState::Paused
        } else {
            GoalState::Active
        }
    );
    assert_eq!(definition.import_source, command.import_source);
    assert_eq!(import(&host, &command).await.unwrap(), imported);
    assert!(!host.goals.lock().await.contains_key(id.0.as_ref()));
    assert!(preview(&host, &id, selected["source"].clone())
        .await
        .is_err());
    let error = prompt(&host, &id, "/goal replace the definition")
        .await
        .unwrap_err();
    assert!(format!("{error:?}").contains("goal.condition_unsupported"));
    // Pause and resume are original Core controls; without trusted bounds the
    // resume's tick starts no Run.
    for (command, state) in [
        ("/goal pause", GoalState::Paused),
        ("/goal resume", GoalState::Active),
    ] {
        assert!(prompt(&host, &id, command).await.is_ok(), "{command}");
        assert_eq!(session.goal_definition().unwrap().unwrap().state, state);
        assert_eq!(std::fs::read(&path).unwrap(), original_file);
    }
    let before = aster_core::fact_control::read_workspace_facts(root.path(), &thread).unwrap();
    assert!(prompt(&host, &id, "/goal status").await.is_ok());
    assert!(prompt(&host, &id, "/goal clear").await.is_ok());
    let cancelled = session.goal_definition().unwrap().unwrap();
    assert_eq!(cancelled.state, GoalState::Cancelled);
    assert_eq!(cancelled.binding, definition.binding);
    let after = aster_core::fact_control::read_workspace_facts(root.path(), &thread).unwrap();
    assert_eq!(&after[..before.len()], before.as_slice());
    assert_eq!(after.len(), before.len() + 1);
    assert_eq!(after.last().unwrap().kind, "aster.goal.cancelled");
    std::fs::write(&path, "changed after admission").unwrap();
    assert_eq!(import(&host, &command).await.unwrap(), imported);
    assert_eq!(
        session.goal_definition().unwrap().unwrap().state,
        GoalState::Cancelled
    );
    std::fs::write(&path, &original_file).unwrap();
    assert!(prompt(&host, &id, "/goal clear").await.is_ok());
    assert_eq!(
        aster_core::fact_control::read_workspace_facts(root.path(), &thread).unwrap(),
        after
    );
    assert_eq!(std::fs::read(&path).unwrap(), original_file);
    assert_eq!(session.recorded_usage_tokens(), usage);
    session.save().await.unwrap();
    session.close().await;
    drop(host);

    let host = AsterCodeAgent::new(launch);
    host.load_session(acp::LoadSessionRequest::new(id.clone(), root.path()))
        .await
        .unwrap();
    assert!(!host.goals.lock().await.contains_key(id.0.as_ref()));
    let session = host
        .sessions
        .lock()
        .await
        .get(id.0.as_ref())
        .unwrap()
        .session
        .clone();
    assert_eq!(
        session.goal_definition().unwrap().unwrap().state,
        GoalState::Cancelled
    );
    assert_eq!(import(&host, &command).await.unwrap(), imported);
    assert_eq!(
        session.goal_definition().unwrap().unwrap().import_source,
        command.import_source
    );
    assert!(prompt(&host, &id, "/goal clear").await.is_ok());
    assert_eq!(
        aster_core::fact_control::read_workspace_facts(root.path(), &thread).unwrap(),
        after
    );
    assert_eq!(std::fs::read(&path).unwrap(), original_file);

    let source = aster_core::session_folder::effect_log_dir(root.path(), session.session_id())
        .join(format!("{thread}.jsonl"));
    let mut corrupted = after;
    corrupted.last_mut().unwrap().payload["schema"] = serde_json::json!("invalid");
    let bytes = corrupted
        .iter()
        .map(|fact| serde_json::to_string(fact).unwrap() + "\n")
        .collect::<String>();
    std::fs::write(&source, &bytes).unwrap();
    host.goals.lock().await.insert(id.0.to_string(), legacy);
    host.reapply_active_goal(id.0.as_ref()).await;
    assert!(!host.goals.lock().await.contains_key(id.0.as_ref()));
    assert!(prompt(&host, &id, "/goal clear").await.is_err());
    assert!(import(&host, &command).await.is_err());
    assert!(preview(&host, &id, serde_json::Value::Null).await.is_err());
    assert_eq!(std::fs::read_to_string(&source).unwrap(), bytes);
    assert_eq!(std::fs::read(&path).unwrap(), original_file);
    assert_eq!(session.recorded_usage_tokens(), usage);
    session.close().await;
    assert!(import(&host, &command).await.is_err());
    assert!(preview(&host, &id, serde_json::Value::Null).await.is_err());
}

#[tokio::test]
async fn unowned_workspace_goal_is_not_automatically_claimed_by_new_sessions() {
    let root = tempfile::tempdir().unwrap();
    let source = root.path().join(".aster/durable-goal.json");
    std::fs::create_dir_all(source.parent().unwrap()).unwrap();
    let original = br#"{"objective":"Explicit import only","paused":false}"#;
    std::fs::write(&source, original).unwrap();
    let mut launch = test_launch(Some(root.path().join("sessions")));
    launch.workspace = root.path().to_owned();
    let host = AsterCodeAgent::new(launch);
    for _ in 0..2 {
        let id = host
            .new_session(
                acp::NewSessionRequest::new(root.path()).meta(
                    serde_json::json!({"asterEngineering":{"policy":"none"}})
                        .as_object()
                        .unwrap()
                        .clone(),
                ),
            )
            .await
            .unwrap()
            .session_id;
        assert!(
            !host.goals.lock().await.contains_key(id.0.as_ref()),
            "workspace source must not become a new session's goal"
        );
        assert!(preview(&host, &id, serde_json::Value::Null).await.is_ok());
        assert_eq!(std::fs::read(&source).unwrap(), original);
        host.sessions
            .lock()
            .await
            .get(id.0.as_ref())
            .unwrap()
            .session
            .close()
            .await;
    }
}

#[tokio::test]
async fn same_session_other_host_cannot_write_or_retire_legacy_goal_after_import() {
    let root = tempfile::tempdir().unwrap();
    let mut launch = test_launch(Some(root.path().join("sessions")));
    launch.workspace = root.path().to_owned();
    let first_host = AsterCodeAgent::new(launch.clone());
    let id = first_host
        .new_session(
            acp::NewSessionRequest::new(root.path()).meta(
                serde_json::json!({"asterEngineering":{"policy":"none"}})
                    .as_object()
                    .unwrap()
                    .clone(),
            ),
        )
        .await
        .unwrap()
        .session_id;
    let first = first_host
        .sessions
        .lock()
        .await
        .get(id.0.as_ref())
        .unwrap()
        .session
        .clone();
    let legacy = crate::goal::apply_session_goal(
        &first,
        crate::goal::GoalOp::Set("Owned legacy goal".into()),
    )
    .await
    .unwrap()
    .next
    .unwrap();
    first.save().await.unwrap();
    assert!(prompt(&first_host, &id, "/goal status").await.is_ok());
    let folder = aster_core::session_folder::find_session_dir(root.path(), id.0.as_ref())
        .unwrap()
        .unwrap();
    let history = serde_json::json!({"seq":1,"type":"user.message","key":"retained-history","payload":{"text":"Retained source history"}});
    std::fs::write(
        folder.join(format!(
            "{}.jsonl",
            aster_core::fact_control::thread_for_session(id.0.as_ref())
        )),
        format!("{history}\n"),
    )
    .unwrap();
    let owned_file = folder.join("durable-goal.json");
    let owned_bytes = std::fs::read(&owned_file).unwrap();
    let source_file = root.path().join(".aster/durable-goal.json");
    let original = br#"{"objective":"Explicitly selected source","paused":false}"#;
    std::fs::write(&source_file, original).unwrap();
    let second_host = AsterCodeAgent::new(launch);
    second_host
        .load_session(acp::LoadSessionRequest::new(id.clone(), root.path()))
        .await
        .unwrap();
    let selected = preview(&second_host, &id, serde_json::Value::Null)
        .await
        .unwrap();
    let command = GoalDefinitionCommandV1 {
        kind: GoalCommandKindV1::Create,
        import_source: Some(GoalImportSourceV1 {
            identity: serde_json::from_value(selected["source"].clone()).unwrap(),
            paused: false,
        }),
        operation_id: "other-host-import".into(),
        goal_id: "imported".into(),
        session_id: id.0.to_string(),
        workspace: WorkspaceServices::local(first.workspace())
            .workspace_ref()
            .clone(),
        goal: aster_core::planning::AgentGoal::new("Explicitly selected source")
            .with_criteria(vec!["Keep both original files unchanged".into()]),
        non_goals: vec![],
        scope_fact_sequences: vec![],
        work_policy_digest: None,
        expected_goal_revision: None,
        expected_plan_revision: None,
        expected_goal_sequence: None,
    };
    first
        .with_legacy_goal_state(|| async {
            assert!(
                import(&second_host, &command).await.is_err(),
                "foreign import must share the original owner"
            );
            Ok(())
        })
        .await
        .unwrap();
    assert!(import(&second_host, &command).await.is_ok());
    assert!(
        crate::goal::apply_session_goal(&first, crate::goal::GoalOp::Clear)
            .await
            .is_err()
    );
    assert!(
        crate::goal::retire_achieved_durable_goal(&first, Some(&legacy))
            .await
            .is_err()
    );
    assert!(
        prompt(&first_host, &id, "/goal pause").await.is_ok(),
        "pause uses the original bound control"
    );
    assert!(
        prompt(&first_host, &id, "/goal clear").await.is_ok(),
        "clear uses the original bound cancel"
    );
    assert!(!first_host.goals.lock().await.contains_key(id.0.as_ref()));
    assert_eq!(std::fs::read(&source_file).unwrap(), original);
    assert_eq!(std::fs::read(&owned_file).unwrap(), owned_bytes);
    assert_eq!(first.recorded_usage_tokens(), (0, 0, 0));
    first.close().await;
    second_host
        .sessions
        .lock()
        .await
        .get(id.0.as_ref())
        .unwrap()
        .session
        .close()
        .await;
}

#[tokio::test]
#[ignore = "requires ASTER_CONFIG_FILE and the live boyue/deepseek-v4-flash model"]
async fn session_scoped_legacy_goal_reaches_real_model_after_new_host_reopen() {
    let root = tempfile::tempdir().unwrap();
    let config = std::env::var_os("ASTER_CONFIG_FILE").expect("explicit live ACL");
    let mut launch =
        crate::config::load_launch_config(root.path().to_owned(), Some(config.into())).unwrap();
    launch.model_id = "boyue/deepseek-v4-flash".into();
    launch.config.default_model = Some(launch.model_id.clone());
    launch.config.sessions_dir = Some(root.path().join("sessions"));
    let first_host = AsterCodeAgent::new(launch.clone());
    let id = first_host
        .new_session(
            acp::NewSessionRequest::new(root.path()).meta(
                serde_json::json!({"asterEngineering":{"policy":"none"}})
                    .as_object()
                    .unwrap()
                    .clone(),
            ),
        )
        .await
        .unwrap()
        .session_id;
    tokio::time::timeout(
        std::time::Duration::from_secs(180),
        prompt(&first_host, &id, "Reply ready. Do not use tools."),
    )
    .await
    .unwrap()
    .unwrap();
    let first = first_host
        .sessions
        .lock()
        .await
        .get(id.0.as_ref())
        .unwrap()
        .session
        .clone();
    let marker = format!("SCOPED-{}", uuid::Uuid::new_v4());
    let objective = format!(
        "The selected objective marker is {marker}. When asked, quote the marker exactly. Do not use tools."
    );
    crate::goal::apply_session_goal(&first, crate::goal::GoalOp::Set(objective.clone()))
        .await
        .unwrap();
    first.save().await.unwrap();
    assert!(
        !first.history().iter().any(|m| m.text().contains(&marker)),
        "the model has never seen the new marker"
    );
    let before = first.recorded_usage_tokens();
    let root_source = root.path().join(".aster/durable-goal.json");
    let unowned = br#"{"objective":"UNOWNED-WORKSPACE-MARKER","paused":false}"#;
    std::fs::write(&root_source, unowned).unwrap();
    first.close().await;
    drop(first_host);

    let next_host = AsterCodeAgent::new(launch);
    next_host
        .load_session(acp::LoadSessionRequest::new(id.clone(), root.path()))
        .await
        .unwrap();
    assert_eq!(
        next_host
            .goals
            .lock()
            .await
            .get(id.0.as_ref())
            .unwrap()
            .objective,
        objective
    );
    let next = next_host
        .sessions
        .lock()
        .await
        .get(id.0.as_ref())
        .unwrap()
        .session
        .clone();
    assert_eq!(next.recorded_usage_tokens(), before);
    assert!(
        next.goal_definition().unwrap().is_none(),
        "legacy restoration grants no bound Goal authority"
    );
    let started = std::time::Instant::now();
    tokio::time::timeout(
        std::time::Duration::from_secs(180),
        prompt(
            &next_host,
            &id,
            "What is the exact marker in my selected objective? Return it verbatim.",
        ),
    )
    .await
    .unwrap()
    .unwrap();
    let history = next.history();
    let answer = history
        .iter()
        .rev()
        .find(|m| m.role == "assistant")
        .unwrap()
        .text();
    assert!(answer.contains(&marker), "{answer}");
    let facts = aster_core::fact_control::read_workspace_facts(next.workspace(), next.session_id())
        .unwrap();
    let input = facts
        .iter()
        .rev()
        .find(|f| f.kind == "user.message")
        .unwrap();
    assert!(input.payload["text"].as_str().unwrap().contains(&marker));
    assert!(!input.payload["text"]
        .as_str()
        .unwrap()
        .contains("UNOWNED-WORKSPACE-MARKER"));
    assert_eq!(std::fs::read(&root_source).unwrap(), unowned);
    assert!(next.recorded_usage_tokens().2 > before.2);
    eprintln!(
        "SCOPED-GOAL-REOPEN model=boyue/deepseek-v4-flash elapsed_ms={} before={before:?} after={:?}",
        started.elapsed().as_millis(),
        next.recorded_usage_tokens()
    );
    next.close().await;
}

#[tokio::test]
async fn fresh_goal_planning_timeout_leaves_no_bound_goal_and_next_prompt_succeeds() {
    let root = tempfile::tempdir().unwrap();
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let mut launch = test_launch(Some(root.path().join("store")));
    launch.workspace = root.path().into();
    launch.config.providers[0].base_url =
        Some(format!("http://{}/v1", listener.local_addr().unwrap()));

    let server = tokio::spawn(async move {
        // Request 1: `/goal ...` planning hangs past idle timeout.
        let (stalled_socket, _) = listener.accept().await.unwrap();
        // Request 2: ordinary prompt `"继续"` succeeds with a normal Anthropic response.
        let (mut ok_socket, _) = listener.accept().await.unwrap();
        use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
        let mut reader = BufReader::new(&mut ok_socket);
        let mut line = String::new();
        let mut content_length = 0usize;
        loop {
            line.clear();
            if reader.read_line(&mut line).await.unwrap() == 0 || line == "\r\n" {
                break;
            }
            if let Some(val) = line.to_ascii_lowercase().strip_prefix("content-length:") {
                content_length = val.trim().parse().unwrap();
            }
        }
        let mut body_buf = vec![0u8; content_length];
        reader.read_exact(&mut body_buf).await.unwrap();
        let reply_body = serde_json::json!({
            "content": [{"type": "text", "text": "继续处理普通对话成功。"}],
            "stop_reason": "end_turn",
            "usage": {"input_tokens": 5, "output_tokens": 4}
        })
        .to_string();
        let response = format!(
            "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
            reply_body.len(),
            reply_body
        );
        ok_socket.write_all(response.as_bytes()).await.unwrap();
        ok_socket.shutdown().await.unwrap();
        drop(stalled_socket);
    });

    let host = AsterCodeAgent::new(launch)
        .with_goal_planning_idle_timeout(std::time::Duration::from_millis(80));
    tokio::task::LocalSet::new()
        .run_until(async move {
            let id = host
                .new_session(acp::NewSessionRequest::new(root.path()))
                .await
                .unwrap()
                .session_id;

            let error = prompt(&host, &id, "/goal 集成最新版本aster到towork")
                .await
                .unwrap_err();
            let data = error
                .data
                .expect("timeout error must carry structured data");
            assert_eq!(data["error_kind"], "goal_planning_timeout");
            assert_eq!(data["code"], "goal.planning_timeout");
            assert_eq!(data["retryable"], true);
            assert_eq!(data["recovery"]["goalSaved"], false);
            assert!(
                data["message"].as_str().unwrap().contains("未保存目标"),
                "must not falsely claim goal is saved: {data}"
            );

            let session = host.sessions.lock().await[id.0.as_ref()].session.clone();
            assert!(
                session.goal_definition().unwrap().is_none(),
                "timed-out fresh /goal must not leave a half-baked Goal in the log"
            );

            let ok = prompt(&host, &id, "继续").await.unwrap();
            assert_eq!(ok.stop_reason, acp::StopReason::EndTurn);
            server.await.unwrap();
            session.close().await;
        })
        .await;
}

#[tokio::test]
async fn preexisting_unplanned_bound_goal_refuses_ordinary_prompt_with_structured_recovery() {
    let root = tempfile::tempdir().unwrap();
    let mut launch = test_launch(Some(root.path().join("sessions")));
    launch.workspace = root.path().to_owned();
    let host = AsterCodeAgent::new(launch);
    let id = host
        .new_session(acp::NewSessionRequest::new(root.path()))
        .await
        .unwrap()
        .session_id;
    let session = host.sessions.lock().await[id.0.as_ref()].session.clone();
    let workspace = WorkspaceServices::local(session.workspace())
        .workspace_ref()
        .clone();
    let create = serde_json::json!({
        "kind": "create", "operation_id": "acp-create", "goal_id": "acp-goal",
        "session_id": id.0, "workspace": workspace,
        "goal": {
            "description": "Legacy unplanned goal", "success_criteria": ["Done"],
            "progress": 0.0, "achieved": false, "created_at": 1, "achieved_at": null,
        },
        "non_goals": [], "scope_fact_sequences": [],
        "work_policy_digest": session.work_policy_digest().unwrap(),
        "expected_goal_revision": null, "expected_plan_revision": null,
        "expected_goal_sequence": null,
    });
    ext(&host, "aster/goal/definition", create).await.unwrap();

    let error = prompt(&host, &id, "继续").await.unwrap_err();
    assert_eq!(error.code, acp::ErrorCode::InvalidParams);
    let data = error.data.expect("structured error payload");
    assert_eq!(data["error_kind"], "goal_plan_required");
    assert_eq!(data["code"], "goal.host_driver_conflict");
    assert_eq!(data["retryable"], false);
    assert!(data["message"].as_str().unwrap().contains("/goal resume"));
    assert!(data["message"].as_str().unwrap().contains("/goal clear"));
    assert_eq!(session.recorded_usage_tokens(), (0, 0, 0));
    session.close().await;
}

#[test]
fn core_error_to_acp_maps_all_goal_refusals_without_duplication() {
    use aster_core::goal_control::{GoalControlError, GoalRefusal};
    let cases = [
        (GoalRefusal::HostDriverConflict, "goal_plan_required"),
        (GoalRefusal::Paused, "goal_paused"),
        (GoalRefusal::Waiting, "goal_waiting"),
        (GoalRefusal::BudgetExhausted, "goal_refused"),
        (GoalRefusal::DeadlineExpired, "goal_refused"),
        (GoalRefusal::Conflict, "goal_refused"),
        (GoalRefusal::ReceiptUnsettled, "goal_refused"),
        (GoalRefusal::EvidenceStale, "goal_refused"),
        (GoalRefusal::ConditionUnsupported, "goal_refused"),
        (GoalRefusal::LegacyAmbiguous, "goal_refused"),
        (GoalRefusal::NotFound, "goal_refused"),
        (GoalRefusal::WriterUnavailable, "goal_refused"),
    ];
    for (refusal, expected_kind) in cases {
        let core_err: aster_core::error::CodeError =
            anyhow::Error::new(GoalControlError::Refused {
                refusal,
                reason: "exact refusal reason",
            })
            .into();
        let acp_err =
            super::goal_ext::core_error_to_acp(&core_err, crate::goal::GoalLanguage::English);
        let data = acp_err.data.expect("structured error data");
        assert_eq!(data["error_kind"], expected_kind);
        assert_eq!(data["code"], refusal.as_str());
        assert_eq!(data["retryable"], false);
        let msg = data["message"].as_str().unwrap();
        assert!(
            msg.matches(refusal.as_str()).count() <= 1,
            "must not duplicate refusal code: {msg}"
        );
        if matches!(
            refusal,
            GoalRefusal::Conflict
                | GoalRefusal::ReceiptUnsettled
                | GoalRefusal::EvidenceStale
                | GoalRefusal::LegacyAmbiguous
                | GoalRefusal::NotFound
                | GoalRefusal::WriterUnavailable
        ) {
            assert!(
                data.get("recovery").is_none(),
                "refusal without recovery actions should omit recovery key: {data}"
            );
        }
    }
}

#[test]
fn session_busy_admission_is_a_typed_refusal() {
    let core_error = aster_core::CodeError::SessionBusy {
        session_id: "busy-session".into(),
    };
    let error = super::goal_ext::core_error_to_acp(&core_error, crate::goal::GoalLanguage::English);

    assert_eq!(error.code, acp::ErrorCode::InternalError);
    assert_eq!(
        error.data,
        Some(serde_json::json!({
            "error_kind": "session_busy",
            "message": "Session 'busy-session' already has an active operation",
            "retryable": false,
        }))
    );
}

#[test]
fn turn_failure_to_acp_maps_completion_gate_and_tool_effect_unresolved_non_retryable() {
    for (msg, expected_kind, expected_code) in [
        (
            "completion gate: workspace mutation abc123 has no bound Passed verification",
            "completion_gate",
            "completion_gate",
        ),
        (
            "tool_effect_unresolved: 1 invocation obligation(s) require identity-bound reconciliation",
            "tool_effect_unresolved",
            "tool_effect_unresolved",
        ),
    ] {
        let err = super::goal_ext::turn_failure_to_acp(msg, crate::goal::GoalLanguage::English);
        let data = err.data.expect("structured error payload");
        assert_eq!(data["error_kind"], expected_kind);
        assert_eq!(data["code"], expected_code);
        assert_eq!(data["retryable"], false);
        assert_eq!(data["message"], msg);
    }
}

#[tokio::test]
async fn fresh_goal_shrink_only_ratchet_skips_legacy_files_and_refuses_legacy_writes() {
    let root = tempfile::tempdir().unwrap();
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let mut launch = test_launch(Some(root.path().join("store")));
    launch.workspace = root.path().into();
    launch.config.providers[0].base_url =
        Some(format!("http://{}/v1", listener.local_addr().unwrap()));

    let (stop_tx, mut stop_rx) = tokio::sync::oneshot::channel::<()>();
    let server = tokio::spawn(async move {
        use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
        let plan_json = serde_json::json!({
            "intent": "plan",
            "requires_planning": true,
            "goal": {"description": "Ratchet check", "success_criteria": ["Done"]},
            "execution_plan": {
                "complexity": "Simple",
                "stages": [{"id": "s1", "description": "Do task", "success_criteria": "Passed"}]
            },
            "optimized_input": "Ratchet check"
        })
        .to_string();
        let achievement_json = serde_json::json!({
            "achieved": true,
            "progress": 1.0,
            "summary": "Done"
        })
        .to_string();
        loop {
            let accepted = tokio::select! {
                _ = &mut stop_rx => break,
                res = listener.accept() => res,
            };
            let Ok((mut socket, _)) = accepted else {
                break;
            };
            let mut reader = BufReader::new(&mut socket);
            let mut line = String::new();
            let mut content_length = 0usize;
            loop {
                line.clear();
                if reader.read_line(&mut line).await.unwrap() == 0 || line == "\r\n" {
                    break;
                }
                if let Some(val) = line.to_ascii_lowercase().strip_prefix("content-length:") {
                    content_length = val.trim().parse().unwrap();
                }
            }
            let mut body_buf = vec![0u8; content_length];
            reader.read_exact(&mut body_buf).await.unwrap();
            let req_text = String::from_utf8_lossy(&body_buf);
            let body_text = if req_text.contains("pre_analysis")
                || req_text.contains("Analyze this user request")
            {
                plan_json.as_str()
            } else if req_text.contains("achieved") || req_text.contains("goal_achievement") {
                achievement_json.as_str()
            } else {
                "已完成"
            };
            let reply_body = serde_json::json!({
                "content": [{"type": "text", "text": body_text}],
                "stop_reason": "end_turn",
                "usage": {"input_tokens": 5, "output_tokens": 5}
            })
            .to_string();
            let response = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                reply_body.len(),
                reply_body
            );
            socket.write_all(response.as_bytes()).await.unwrap();
            socket.shutdown().await.unwrap();
        }
    });

    let host = AsterCodeAgent::new(launch);
    tokio::task::LocalSet::new()
        .run_until(async move {
            let id = host
                .new_session(acp::NewSessionRequest::new(root.path()))
                .await
                .unwrap()
                .session_id;
            let outcome = prompt(&host, &id, "/goal verify ratchet").await.unwrap();
            assert_eq!(outcome.stop_reason, acp::StopReason::EndTurn);

            let session = host.sessions.lock().await[id.0.as_ref()].session.clone();
            assert!(session.goal_definition().unwrap().is_some());
            assert!(
                crate::goal::load_goal(session.workspace(), session.session_id())
                    .await
                    .unwrap()
                    .is_none(),
                "fresh Core-bound /goal must not write legacy durable-goal.json"
            );

            let thread = aster_core::fact_control::thread_for_session(session.session_id());
            let legacy_log_file =
                aster_core::session_folder::legacy_effect_log_dir(session.workspace())
                    .join(format!("{thread}.durable-goal.json"));
            assert!(!legacy_log_file.exists());
            if let Some(session_dir) = aster_core::session_folder::find_session_dir(
                session.workspace(),
                session.session_id(),
            )
            .unwrap()
            {
                assert!(!session_dir.join("durable-goal.json").exists());
            }

            let legacy_err = crate::goal::apply_session_goal(&session, crate::goal::GoalOp::Pause)
                .await
                .unwrap_err();
            assert!(!legacy_err.to_string().is_empty());
            assert!(
                crate::goal::load_goal(session.workspace(), session.session_id())
                    .await
                    .unwrap()
                    .is_none(),
                "legacy writer refusal must leave disk free of legacy goal files"
            );

            let _ = stop_tx.send(());
            server.await.unwrap();
            session.close().await;
        })
        .await;
}

#[tokio::test]
async fn turn_1_session_title_overlaps_concurrently_and_cancels_on_failure() {
    use std::sync::{
        atomic::{AtomicBool, Ordering},
        Arc,
    };
    use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};

    let root = tempfile::tempdir().unwrap();
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let mut launch = test_launch(Some(root.path().join("store")));
    launch.workspace = root.path().into();
    launch.config.providers[0].base_url =
        Some(format!("http://{}/v1", listener.local_addr().unwrap()));

    let fail_turn = Arc::new(AtomicBool::new(false));
    let fail_turn_srv = fail_turn.clone();
    let (title_arrived, _) = tokio::sync::watch::channel(false);
    let (turn_arrived, _) = tokio::sync::watch::channel(false);
    let (failed_title_arrived, _) = tokio::sync::watch::channel(false);
    let failed_title_closed = Arc::new(tokio::sync::Notify::new());
    let failed_title_closed_srv = failed_title_closed.clone();
    let (stop_tx, mut stop_rx) = tokio::sync::oneshot::channel::<()>();
    let server = tokio::spawn(async move {
        loop {
            let accepted = tokio::select! {
                _ = &mut stop_rx => break,
                res = listener.accept() => res,
            };
            let Ok((mut socket, _)) = accepted else {
                break;
            };
            let fail_turn_req = fail_turn_srv.clone();
            let title_arrived = title_arrived.clone();
            let turn_arrived = turn_arrived.clone();
            let failed_title_arrived = failed_title_arrived.clone();
            let failed_title_closed = failed_title_closed_srv.clone();
            tokio::spawn(async move {
                let mut reader = BufReader::new(&mut socket);
                let mut line = String::new();
                let mut content_length = 0usize;
                loop {
                    line.clear();
                    if reader.read_line(&mut line).await.unwrap_or(0) == 0 || line == "\r\n" {
                        break;
                    }
                    if let Some(val) = line.to_ascii_lowercase().strip_prefix("content-length:") {
                        content_length = val.trim().parse().unwrap_or(0);
                    }
                }
                let mut body_buf = vec![0u8; content_length];
                if reader.read_exact(&mut body_buf).await.is_err() {
                    return;
                }
                let req_text = String::from_utf8_lossy(&body_buf);
                let is_title = req_text.contains("session_title");
                let failing = fail_turn_req.load(Ordering::SeqCst);

                if !failing {
                    // Hold both replies until the requests are concurrently in flight.
                    let (arrived, other) = if is_title {
                        (&title_arrived, &turn_arrived)
                    } else {
                        (&turn_arrived, &title_arrived)
                    };
                    arrived.send_replace(true);
                    let _ = other.subscribe().wait_for(|arrived| *arrived).await;
                }

                if is_title {
                    if failing {
                        failed_title_arrived.send_replace(true);
                        let closed = match socket.read(&mut [0]).await {
                            Ok(read) => read == 0,
                            Err(error) => error.kind() == std::io::ErrorKind::ConnectionReset,
                        };
                        if closed {
                            failed_title_closed.notify_one();
                        }
                        return;
                    }
                    let reply_body = serde_json::json!({
                        "content": [{
                            "type": "tool_use",
                            "id": "tool_title_1",
                            "name": "session_title",
                            "input": {"session_title": "Concurrent Fast Title"}
                        }],
                        "stop_reason": "tool_use",
                        "usage": {"input_tokens": 5, "output_tokens": 5}
                    })
                    .to_string();
                    let response = format!(
                        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                        reply_body.len(),
                        reply_body
                    );
                    let _ = socket.write_all(response.as_bytes()).await;
                    let _ = socket.shutdown().await;
                } else if failing {
                    let _ = failed_title_arrived
                        .subscribe()
                        .wait_for(|arrived| *arrived)
                        .await;
                    let err_body = serde_json::json!({
                        "type": "error",
                        "error": {"type": "invalid_request_error", "message": "bad request"}
                    })
                    .to_string();
                    let response = format!(
                        "HTTP/1.1 400 Bad Request\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                        err_body.len(),
                        err_body
                    );
                    let _ = socket.write_all(response.as_bytes()).await;
                    let _ = socket.shutdown().await;
                } else {
                    let reply_body = serde_json::json!({
                        "content": [{"type": "text", "text": "Turn 1 completed"}],
                        "stop_reason": "end_turn",
                        "usage": {"input_tokens": 5, "output_tokens": 5}
                    })
                    .to_string();
                    let response = format!(
                        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                        reply_body.len(),
                        reply_body
                    );
                    let _ = socket.write_all(response.as_bytes()).await;
                    let _ = socket.shutdown().await;
                }
            });
        }
    });

    let host = AsterCodeAgent::new(launch);
    tokio::task::LocalSet::new()
        .run_until(async move {
            let meta = serde_json::json!({ "generateTitle": true })
                .as_object()
                .unwrap()
                .clone();

            let id_ok = host
                .new_session(acp::NewSessionRequest::new(root.path()))
                .await
                .unwrap()
                .session_id;
            let outcome = tokio::time::timeout(
                std::time::Duration::from_secs(5),
                acp::Agent::prompt(
                    &host,
                    acp::PromptRequest::new(id_ok, vec!["summarize repository".into()])
                        .meta(meta.clone()),
                ),
            )
            .await
            .expect("title and first-turn requests must overlap before the server replies")
            .unwrap();
            assert_eq!(outcome.stop_reason, acp::StopReason::EndTurn);
            assert_eq!(
                outcome
                    .meta
                    .as_ref()
                    .and_then(|m| m.get("sessionTitle"))
                    .and_then(|v| v.as_str()),
                Some("Concurrent Fast Title")
            );
            fail_turn.store(true, Ordering::SeqCst);
            let id_fail = host
                .new_session(acp::NewSessionRequest::new(root.path()))
                .await
                .unwrap()
                .session_id;
            let err = tokio::time::timeout(
                std::time::Duration::from_secs(5),
                acp::Agent::prompt(
                    &host,
                    acp::PromptRequest::new(id_fail, vec!["fail turn 1".into()]).meta(meta),
                ),
            )
            .await
            .expect("the failed turn must return while the title response is held")
            .unwrap_err();
            assert!(!err.to_string().is_empty());
            tokio::time::timeout(
                std::time::Duration::from_secs(2),
                failed_title_closed.notified(),
            )
            .await
            .expect("the failed turn must close its in-flight title connection");

            let _ = stop_tx.send(());
            server.await.unwrap();
        })
        .await;
}

#[tokio::test]
async fn goal_resume_reconciles_clean_orphan_slice_and_fails_closed_on_unsettled_tool() {
    use aster_core::goal_control::GoalTickDecisionV1;
    use aster_effect::{
        LogStore as _, ToolInvocationIdentityV1, ToolPreparedV1, ToolRecoveryPolicy,
        TOOL_PREPARED_SCHEMA,
    };

    let root = tempfile::tempdir().unwrap();
    let (mut launch, provider) = planning::launch_replies(
        root.path().join("sessions"),
        vec![
            planning::analysis(planning::SIMPLE_PLAN),
            "Inspected workspace".into(),
        ],
        "200 OK",
    )
    .await;
    launch.workspace = root.path().into();
    let host = AsterCodeAgent::new(launch);
    let id = host
        .new_session(acp::NewSessionRequest::new(root.path()))
        .await
        .unwrap()
        .session_id;
    let session = host
        .sessions
        .lock()
        .await
        .get(id.0.as_ref())
        .unwrap()
        .session
        .clone();
    crate::goal::bind_task_goal(&session, "Recover interrupted goal slices.", async |_| {})
        .await
        .unwrap();

    // Run one real goal slice so the fact log contains an authentic `aster.goal.slice.admitted`
    // fact, then truncate the trailing `aster.goal.slice.settled` line to simulate an abrupt exit
    // before settlement (zero unsettled external tool calls).
    let def = session.goal_definition().unwrap().unwrap();
    let tick_cmd = aster_core::goal_control::GoalControlCommandV1 {
        kind: GoalCommandKindV1::Tick,
        operation_id: "real-slice-1".into(),
        goal_id: def.binding.goal_id.clone(),
        session_id: def.binding.session_id.clone(),
        workspace: def.binding.workspace.clone(),
        work_policy_digest: def.binding.work_policy_digest.clone(),
        expected_goal_revision: def.binding.goal_revision,
        expected_plan_revision: def.plan_revision,
        expected_goal_sequence: def.goal_sequence,
    };
    let aster_core::GoalTickStream::Started(mut stream) =
        session.stream_goal_tick(&tick_cmd).await.unwrap()
    else {
        panic!("ready goal must admit a real slice");
    };
    while stream.events.recv().await.is_some() {}
    stream.worker.await.unwrap();
    provider.await.unwrap();

    let thread = aster_core::fact_control::thread_for_session(session.session_id());
    let log_dir = aster_core::session_folder::effect_log_dir(root.path(), session.session_id());
    let log = aster_effect::FileLog::open(&log_dir).unwrap();
    let full_facts = log.read(&thread).unwrap();
    assert_eq!(full_facts.last().unwrap().kind, "aster.goal.slice.settled");

    let log_file = log_dir.join(format!("{thread}.jsonl"));
    let truncate_last_fact = || {
        let content = std::fs::read_to_string(&log_file).unwrap();
        let mut lines: Vec<&str> = content.lines().collect();
        lines.pop().unwrap();
        let mut updated = lines.join("\n");
        updated.push('\n');
        std::fs::write(&log_file, updated).unwrap();
    };
    truncate_last_fact();

    let def_orphan = session.goal_definition().unwrap().unwrap();
    let preview_cmd = aster_core::goal_control::GoalControlCommandV1 {
        kind: GoalCommandKindV1::Tick,
        operation_id: "check-before-resume".into(),
        goal_id: def_orphan.binding.goal_id.clone(),
        session_id: def_orphan.binding.session_id.clone(),
        workspace: def_orphan.binding.workspace.clone(),
        work_policy_digest: def_orphan.binding.work_policy_digest.clone(),
        expected_goal_revision: def_orphan.binding.goal_revision,
        expected_plan_revision: def_orphan.plan_revision,
        expected_goal_sequence: def_orphan.goal_sequence,
    };
    assert_eq!(
        session.preview_goal_tick(&preview_cmd).await.unwrap(),
        GoalTickDecisionV1::Reconcile,
        "clean orphan slice starts in Reconcile before /goal resume"
    );

    // Case A: `/goal resume` safely reconciles the clean orphan slice and enables ticking.
    let reply = crate::goal::apply_bound_goal(
        &session,
        &crate::goal::GoalOp::Resume,
        crate::goal::GoalLanguage::English,
        async |_| {},
    )
    .await
    .unwrap()
    .unwrap();
    assert!(
        reply.tick,
        "clean orphan slice must reconcile and allow resume ticking; reply={}",
        reply.reply
    );
    let after_clean = log.read(&thread).unwrap();
    assert_eq!(after_clean.last().unwrap().kind, "aster.goal.slice.settled");
    assert_eq!(
        after_clean.last().unwrap().payload["body"]["outcome"],
        "interrupted"
    );

    // Case B: truncate that settlement fact again and append an unsettled NeverReplay tool.prepared
    // inside the open slice; `/goal resume` must fail closed without settling or ticking.
    truncate_last_fact();
    let args_digest =
        aster_effect::tool_args_digest(&serde_json::json!({"command": "rm"})).unwrap();
    let prepared = ToolPreparedV1 {
        schema: TOOL_PREPARED_SCHEMA.into(),
        identity: ToolInvocationIdentityV1 {
            turn: 1,
            cycle: 0,
            tool_call_id: "unsettled-bash-1".into(),
            batch_index: 0,
            admission: None,
        },
        tool_name: "bash".into(),
        original_args_digest: args_digest.clone(),
        effective_args_digest: args_digest,
        recovery: ToolRecoveryPolicy::NeverReplay,
        baseline: None,
    };
    log.append(
        &thread,
        &[aster_effect::NewFact {
            kind: "tool.prepared".into(),
            key: "prepared:real-slice-1:unsettled".into(),
            payload: serde_json::json!({ "prepared": prepared }),
        }],
        None,
    )
    .unwrap();
    let before_unsettled_resume = log.read(&thread).unwrap();

    let refused = crate::goal::apply_bound_goal(
        &session,
        &crate::goal::GoalOp::Resume,
        crate::goal::GoalLanguage::English,
        async |_| {},
    )
    .await
    .unwrap()
    .unwrap();
    assert!(!refused.can_advance);
    assert!(
        !refused.tick,
        "unsettled NeverReplay tool.prepared must fail closed and refuse resume ticking"
    );
    assert_eq!(
        log.read(&thread).unwrap().len(),
        before_unsettled_resume.len(),
        "fail-closed refusal must append zero settlement facts"
    );
    assert!(
        refused.reply.contains("Execution records need review"),
        "reply must surface Reconcile guidance: {}",
        refused.reply
    );

    // Case C: once that NeverReplay tool has a known settled `tool.result` (even with
    // unverified workspace mutations and no `turn.complete`), the slice's execution outcome
    // is known; `/goal resume` reconciles it as Interrupted and re-enables ticking while
    // preserving the unsettled mutation debt for the recovery slice.
    let result = aster_effect::ToolExecutionResultV1 {
        schema: aster_effect::TOOL_RESULT_SCHEMA.into(),
        identity: prepared.identity.clone(),
        prepared_digest: prepared.digest().unwrap(),
        outcome: aster_effect::ToolExecutionOutcome::Succeeded,
        exit_code: Some(0),
        output: serde_json::json!({
            "kind": "aster.fact.tool_result.v1",
            "text": "wrote changed.rs",
            "is_error": false,
            "exit_code": 0,
            "metadata": {}
        })
        .to_string()
        .into(),
        effects: aster_effect::ToolEffectObservationV1::complete(vec![
            aster_effect::ToolPathChangeV1 {
                path: "changed.rs".into(),
                before: Some(aster_effect::ToolFileIdentityV1 {
                    kind: aster_effect::ToolFileKind::Missing,
                    content_digest: None,
                    mode: None,
                }),
                after: aster_effect::ToolFileIdentityV1 {
                    kind: aster_effect::ToolFileKind::File,
                    content_digest: Some(format!(
                        "sha256:{}",
                        aster_core::content_digest::sha256_hex("fn changed() {}\n")
                    )),
                    mode: Some(0o644),
                },
            },
        ]),
    };
    log.append(
        &thread,
        &[aster_effect::NewFact {
            kind: "tool.result".into(),
            key: "result:real-slice-1:settled".into(),
            payload: serde_json::json!({ "receipt": result }),
        }],
        None,
    )
    .unwrap();

    let recovered = crate::goal::apply_bound_goal(
        &session,
        &crate::goal::GoalOp::Resume,
        crate::goal::GoalLanguage::English,
        async |_| {},
    )
    .await
    .unwrap()
    .unwrap();
    assert!(
        recovered.tick,
        "mutating slice with known settled tool receipts must reconcile and resume; reply={}",
        recovered.reply
    );
    let after_mutating_resume = log.read(&thread).unwrap();
    assert_eq!(
        after_mutating_resume.last().unwrap().kind,
        "aster.goal.slice.settled"
    );
    assert_eq!(
        after_mutating_resume.last().unwrap().payload["body"]["outcome"],
        "interrupted"
    );
    assert!(
        !after_mutating_resume[before_unsettled_resume.len()..]
            .iter()
            .any(|fact| fact.kind == "turn.complete"),
        "reconciling a mutating slice must not fabricate turn.complete for unverified mutations"
    );
    let def_after_resume = session.goal_definition().unwrap().unwrap();
    let preview_after_resume = aster_core::goal_control::GoalControlCommandV1 {
        kind: GoalCommandKindV1::Tick,
        operation_id: "check-after-mutating-resume".into(),
        goal_id: def_after_resume.binding.goal_id.clone(),
        session_id: def_after_resume.binding.session_id.clone(),
        workspace: def_after_resume.binding.workspace.clone(),
        work_policy_digest: def_after_resume.binding.work_policy_digest.clone(),
        expected_goal_revision: def_after_resume.binding.goal_revision,
        expected_plan_revision: def_after_resume.plan_revision,
        expected_goal_sequence: def_after_resume.goal_sequence,
    };
    assert_eq!(
        session
            .preview_goal_tick(&preview_after_resume)
            .await
            .unwrap(),
        GoalTickDecisionV1::Advance,
        "after reconciling a settled mutating slice, preview_goal_tick must Advance (not deadlock in Reconcile)"
    );

    session.close().await;
}

#[tokio::test]
async fn goal_verify_step_events_emit_verifying_setup_activity_without_affecting_plan_steps() {
    use std::rc::Rc;
    use tokio_util::compat::{TokioAsyncReadCompatExt as _, TokioAsyncWriteCompatExt as _};

    struct CaptureExtClient(tokio::sync::mpsc::UnboundedSender<(String, serde_json::Value)>);

    #[async_trait::async_trait(?Send)]
    impl acp::Client for CaptureExtClient {
        async fn request_permission(
            &self,
            _args: acp::RequestPermissionRequest,
        ) -> acp::Result<acp::RequestPermissionResponse> {
            Err(acp::Error::method_not_found())
        }
        async fn session_notification(&self, _args: acp::SessionNotification) -> acp::Result<()> {
            Ok(())
        }
        async fn ext_notification(&self, args: acp::ExtNotification) -> acp::Result<()> {
            let value = serde_json::from_str(args.params.get()).unwrap_or(serde_json::Value::Null);
            let _ = self.0.send((args.method.to_string(), value));
            Ok(())
        }
    }

    tokio::task::LocalSet::new()
        .run_until(async {
            let root = tempfile::tempdir().unwrap();
            let mut launch = test_launch(Some(root.path().join("sessions")));
            launch.workspace = root.path().into();
            let host = Rc::new(AsterCodeAgent::new(launch));
            let (agent_duplex, client_duplex) = tokio::io::duplex(64 * 1024);
            let (agent_read, agent_write) = tokio::io::split(agent_duplex);
            let (client_read, client_write) = tokio::io::split(client_duplex);
            let (agent_conn, agent_io) = acp::AgentSideConnection::new(
                Rc::clone(&host),
                agent_write.compat_write(),
                agent_read.compat(),
                |fut| {
                    tokio::task::spawn_local(fut);
                },
            );
            host.set_client(Rc::new(agent_conn));
            let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel();
            let (_client_conn, client_io) = acp::ClientSideConnection::new(
                CaptureExtClient(tx),
                client_write.compat_write(),
                client_read.compat(),
                |fut| {
                    tokio::task::spawn_local(fut);
                },
            );
            let agent_task = tokio::task::spawn_local(async move {
                let _ = agent_io.await;
            });
            let client_task = tokio::task::spawn_local(async move {
                let _ = client_io.await;
            });

            let id = host
                .new_session(acp::NewSessionRequest::new(root.path()))
                .await
                .unwrap()
                .session_id;
            let session = host
                .sessions
                .lock()
                .await
                .get(id.0.as_ref())
                .unwrap()
                .session
                .clone();
            let mut state = super::TurnState::default();

            // Ordinary plan step events must NOT emit goal setup activity.
            host.handle_event(
                &id,
                &session,
                &mut state,
                aster_core::AgentEvent::StepStart {
                    step_id: "s1".into(),
                    description: "ordinary step".into(),
                    step_number: 1,
                    total_steps: 2,
                },
            )
            .await;

            // Goal-step verification StepStart/StepEnd must emit "verifying" then null.
            let verify_id = format!("{}s1", aster_core::goal_control::GOAL_VERIFY_STEP_ID_PREFIX);
            host.handle_event(
                &id,
                &session,
                &mut state,
                aster_core::AgentEvent::StepStart {
                    step_id: verify_id.clone(),
                    description: "Verifying goal step…".into(),
                    step_number: 1,
                    total_steps: 2,
                },
            )
            .await;
            host.handle_event(
                &id,
                &session,
                &mut state,
                aster_core::AgentEvent::StepEnd {
                    step_id: verify_id,
                    status: aster_core::planning::TaskStatus::Completed,
                    step_number: 1,
                    total_steps: 2,
                },
            )
            .await;

            let first = tokio::time::timeout(std::time::Duration::from_secs(2), rx.recv())
                .await
                .unwrap()
                .unwrap();
            let second = tokio::time::timeout(std::time::Duration::from_secs(2), rx.recv())
                .await
                .unwrap()
                .unwrap();
            assert_eq!(first.0, "aster/goal/setup_activity");
            assert_eq!(first.1["stage"], "verifying");
            assert_eq!(second.0, "aster/goal/setup_activity");
            assert!(second.1["stage"].is_null());
            assert!(rx.try_recv().is_err());

            session.close().await;
            agent_task.abort();
            client_task.abort();
        })
        .await;
}

#[tokio::test]
async fn goal_status_and_typed_plan_emit_todolist_plan_and_structured_steps() {
    use std::rc::Rc;
    use tokio_util::compat::{TokioAsyncReadCompatExt, TokioAsyncWriteCompatExt};

    struct CaptureSessionClient(tokio::sync::mpsc::UnboundedSender<acp::SessionUpdate>);

    #[async_trait::async_trait(?Send)]
    impl acp::Client for CaptureSessionClient {
        async fn request_permission(
            &self,
            _args: acp::RequestPermissionRequest,
        ) -> acp::Result<acp::RequestPermissionResponse> {
            Err(acp::Error::method_not_found())
        }
        async fn session_notification(&self, args: acp::SessionNotification) -> acp::Result<()> {
            let _ = self.0.send(args.update);
            Ok(())
        }
    }

    tokio::task::LocalSet::new()
        .run_until(async {
            let root = tempfile::tempdir().unwrap();
            let mut launch = test_launch(Some(root.path().join("sessions")));
            launch.workspace = root.path().into();
            let mut policy = crate::goal::default_continuation_policy(
                crate::goal::host_clock_ms().unwrap(),
            )
            .unwrap();
            policy.automatic_enabled = false;
            launch.config.goal_control = Some(policy);
            let host = Rc::new(AsterCodeAgent::new(launch));
            let (agent_duplex, client_duplex) = tokio::io::duplex(64 * 1024);
            let (agent_read, agent_write) = tokio::io::split(agent_duplex);
            let (client_read, client_write) = tokio::io::split(client_duplex);
            let (agent_conn, agent_io) = acp::AgentSideConnection::new(
                Rc::clone(&host),
                agent_write.compat_write(),
                agent_read.compat(),
                |fut| {
                    tokio::task::spawn_local(fut);
                },
            );
            host.set_client(Rc::new(agent_conn));
            let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel();
            let (_client_conn, client_io) = acp::ClientSideConnection::new(
                CaptureSessionClient(tx),
                client_write.compat_write(),
                client_read.compat(),
                |fut| {
                    tokio::task::spawn_local(fut);
                },
            );
            let agent_task = tokio::task::spawn_local(async move {
                let _ = agent_io.await;
            });
            let client_task = tokio::task::spawn_local(async move {
                let _ = client_io.await;
            });

            let id = host
                .new_session(
                    acp::NewSessionRequest::new(root.path()).meta(
                        serde_json::json!({"asterEngineering":{"policy":"none"}})
                            .as_object()
                            .cloned(),
                    ),
                )
                .await
                .unwrap()
                .session_id;
            let session = host
                .sessions
                .lock()
                .await
                .get(id.0.as_ref())
                .unwrap()
                .session
                .clone();
            let workspace = WorkspaceServices::local(session.workspace())
                .workspace_ref()
                .clone();
            let create = serde_json::json!({
                "kind": "create", "operation_id": "op-create",
                "goal_id": "g-todo", "session_id": id.0.as_ref(),
                "workspace": workspace,
                "goal": {
                    "description": "Ship todo list", "success_criteria": ["All 2 steps pass"],
                    "progress": 0.0, "achieved": false, "created_at": 1, "achieved_at": null,
                },
                "non_goals": [], "scope_fact_sequences": [], "work_policy_digest": null,
                "expected_goal_revision": null, "expected_plan_revision": null,
                "expected_goal_sequence": null,
            });
            let created = ext(&host, "aster/goal/definition", create).await.unwrap();
            let mut propose = goal_ref("propose_plan", "op-propose", &created);
            propose["proposal_sequence"] = serde_json::Value::Null;
            propose["plan"] = serde_json::json!({
                "goal": "Ship todo list", "complexity": "Medium", "required_tools": [],
                "estimated_steps": 2,
                "steps": [
                    {"id": "s1", "content": "保护未提交改动并刷新现状\n附带详细说明", "status": "pending", "priority": "high", "success_criteria": "step 1 verified"},
                    {"id": "s2", "content": "修复缺陷并跑通定向测试", "status": "pending", "priority": "medium", "dependencies": ["s1"], "success_criteria": "step 2 verified"},
                ],
            });
            let proposed = ext(&host, "aster/goal/plan", propose).await.unwrap();
            let mut accept = goal_ref("accept_plan", "op-accept", &proposed);
            accept["plan"] = serde_json::Value::Null;
            accept["proposal_sequence"] = proposed["plan_fact_sequence"].clone();
            ext(&host, "aster/goal/plan", accept).await.unwrap();

            // Drain earlier updates then invoke `/goal status`.
            tokio::time::sleep(std::time::Duration::from_millis(50)).await;
            while rx.try_recv().is_ok() {}
            let _ = prompt(&host, &id, "/goal status").await.unwrap();
            tokio::time::sleep(std::time::Duration::from_millis(50)).await;

            let mut saw_plan = None;
            let mut saw_steps = None;
            while let Ok(update) = rx.try_recv() {
                match update {
                    acp::SessionUpdate::Plan(plan) => saw_plan = Some(plan),
                    acp::SessionUpdate::AgentMessageChunk(chunk)
                        if chunk
                            .meta
                            .as_ref()
                            .and_then(|m| m.get("asterGoalStatus"))
                            .and_then(|v| v.as_bool())
                            == Some(true) =>
                    {
                        assert_eq!(
                            chunk.meta.as_ref().unwrap().get("asterGoalStatusSummary"),
                            None,
                            "an explicit /goal status keeps the checklist visible",
                        );
                        saw_steps = chunk
                            .meta
                            .as_ref()
                            .and_then(|m| m.get("asterGoalSteps"))
                            .cloned();
                    }
                    _ => {}
                }
            }
            let plan = saw_plan.expect("/goal status must emit SessionUpdate::Plan");
            assert_eq!(
                plan.meta.as_ref().and_then(|meta| meta.get(aster_acp_lib::GOAL_PLAN_STATUS_META))
                    .map(|status| (&status["state"], &status["completed"], &status["total"])),
                Some((&serde_json::json!("active"), &serde_json::json!(0), &serde_json::json!(2))),
            );
            assert_eq!(plan.entries.len(), 2);
            assert_eq!(plan.entries[0].content, "保护未提交改动并刷新现状");
            assert_eq!(plan.entries[0].status, acp::PlanEntryStatus::Pending);
            assert_eq!(plan.entries[1].content, "修复缺陷并跑通定向测试");
            assert_eq!(plan.entries[1].status, acp::PlanEntryStatus::Pending);

            let steps = saw_steps
                .expect("/goal status must attach asterGoalSteps")
                .as_array()
                .unwrap()
                .clone();
            assert_eq!(steps.len(), 2);
            assert_eq!(steps[0]["label"], "保护未提交改动并刷新现状");
            assert_eq!(steps[0]["status"], "pending");
            assert_eq!(steps[1]["label"], "修复缺陷并跑通定向测试");
            assert_eq!(steps[1]["status"], "pending");

            let resumed = prompt(&host, &id, "/goal resume").await.unwrap();
            assert_eq!(resumed.stop_reason, acp::StopReason::EndTurn);
            let mut saw_resume_plan = false;
            let resume_card = tokio::time::timeout(std::time::Duration::from_secs(2), async {
                loop {
                    match rx.recv().await.unwrap() {
                        acp::SessionUpdate::Plan(plan) => {
                            assert_eq!(plan.entries.len(), 2);
                            saw_resume_plan = true;
                        }
                        acp::SessionUpdate::AgentMessageChunk(chunk)
                            if chunk.meta.as_ref().is_some_and(|meta| {
                                meta.get("asterGoalStatus").and_then(serde_json::Value::as_bool)
                                    == Some(true)
                            }) =>
                        {
                            break chunk;
                        }
                        _ => {}
                    }
                }
            })
            .await
            .expect("a stopped automatic resume must report its status");
            assert!(saw_resume_plan, "the live Tasks plan remains available");
            let resume_meta = resume_card.meta.unwrap();
            assert_eq!(
                resume_meta.get(aster_acp_lib::GOAL_PROGRESS_IN_STATUS_BAR_META),
                None,
                "the status bar must not absorb a stopping reason",
            );
            assert_eq!(
                resume_meta.get("asterGoalStatusSummary"),
                Some(&serde_json::Value::Bool(true)),
                "an automatic Goal report must not render a second checklist",
            );
            assert_eq!(resume_meta["asterGoalSteps"], serde_json::Value::Array(steps));
            let acp::ContentBlock::Text(content) = resume_card.content else {
                panic!("expected the original Goal status text");
            };
            assert!(
                content.text.contains("The execution limit has been reached."),
                "the automatic report keeps the stopping reason: {}",
                content.text,
            );

            // `/goal clear` transitions unfinished steps to cancelled so TodoPane auto-hides.
            let _ = prompt(&host, &id, "/goal clear").await.unwrap();
            tokio::time::sleep(std::time::Duration::from_millis(50)).await;
            let mut cleared_plan = None;
            let mut cleared_steps = None;
            while let Ok(update) = rx.try_recv() {
                match update {
                    acp::SessionUpdate::Plan(plan) => cleared_plan = Some(plan),
                    acp::SessionUpdate::AgentMessageChunk(chunk) => {
                        if let Some(meta) = chunk.meta.filter(|meta| {
                            meta.get("asterGoalStatus").and_then(serde_json::Value::as_bool)
                                == Some(true)
                        }) {
                            assert_eq!(meta.get("asterGoalStatusSummary"), None);
                            cleared_steps = meta.get("asterGoalSteps").cloned();
                        }
                    }
                    _ => {}
                }
            }
            let cleared_steps = cleared_steps.expect("retained cancelled checklist");
            assert_eq!(cleared_steps[0]["status"], "cancelled");
            assert_eq!(cleared_steps[1]["status"], "cancelled");
            let cleared_plan = cleared_plan.expect("/goal clear must emit updated SessionUpdate::Plan");
            assert_eq!(cleared_plan.entries[0].status, acp::PlanEntryStatus::Completed);
            assert_eq!(
                cleared_plan.entries[0]
                    .meta
                    .as_ref()
                    .and_then(|m| m.get("asterStatus"))
                    .and_then(|v| v.as_str()),
                Some("cancelled")
            );

            session.close().await;
            agent_task.abort();
            client_task.abort();
        })
        .await;
}

#[tokio::test]
async fn goal_auto_recovers_from_transient_provider_failure_and_fails_closed_on_401() {
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::sync::Arc;
    use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};

    let root = tempfile::tempdir().unwrap();
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let mut launch = test_launch(Some(root.path().join("store")));
    launch.workspace = root.path().into();
    launch.config.providers[0].base_url =
        Some(format!("http://{}/v1", listener.local_addr().unwrap()));

    // First 11 execution calls return 503 with Retry-After: 0.01 so slice 1
    // exhausts provider retries cleanly in ~0.1s and records a typed
    // RetryableProviderFailure; slice 2 then succeeds and completes the Goal.
    let fail_budget = Arc::new(AtomicUsize::new(11));
    let exec_calls = Arc::new(AtomicUsize::new(0));
    let server_fail_budget = Arc::clone(&fail_budget);
    let server_exec_calls = Arc::clone(&exec_calls);
    let (stop_tx, mut stop_rx) = tokio::sync::oneshot::channel::<()>();

    let server = tokio::spawn(async move {
        let plan_json = serde_json::json!({
            "intent": "plan",
            "requires_planning": true,
            "goal": {"description": "Recover transient network drop", "success_criteria": ["Done"]},
            "execution_plan": {
                "complexity": "Simple",
                "stages": [{"id": "s1", "description": "Finish task", "success_criteria": "Passed"}]
            },
            "optimized_input": "Recover transient network drop"
        })
        .to_string();
        loop {
            let accepted = tokio::select! {
                _ = &mut stop_rx => break,
                res = listener.accept() => res,
            };
            let Ok((mut socket, _)) = accepted else {
                break;
            };
            let fail_budget = Arc::clone(&server_fail_budget);
            let exec_calls = Arc::clone(&server_exec_calls);
            let plan_json = plan_json.clone();
            tokio::spawn(async move {
                let mut reader = BufReader::new(&mut socket);
                let mut line = String::new();
                let mut content_length = 0usize;
                loop {
                    line.clear();
                    if reader.read_line(&mut line).await.unwrap_or(0) == 0 || line == "\r\n" {
                        break;
                    }
                    if let Some(val) = line.to_ascii_lowercase().strip_prefix("content-length:") {
                        content_length = val.trim().parse().unwrap_or(0);
                    }
                }
                let mut body_buf = vec![0u8; content_length];
                let _ = reader.read_exact(&mut body_buf).await;
                let req_text = String::from_utf8_lossy(&body_buf);
                let is_planning = req_text.contains("pre_analysis")
                    || req_text.contains("Analyze this user request");

                if !is_planning {
                    exec_calls.fetch_add(1, Ordering::SeqCst);
                    let remaining =
                        fail_budget
                            .try_update(Ordering::SeqCst, Ordering::SeqCst, |n| n.checked_sub(1));
                    if remaining.is_ok() {
                        let body = r#"{"type":"error","error":{"type":"overloaded_error","message":"transient 503"}}"#;
                        let resp = format!(
                            "HTTP/1.1 503 Service Unavailable\r\nContent-Type: application/json\r\nRetry-After: 0.01\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                            body.len(),
                            body
                        );
                        let _ = socket.write_all(resp.as_bytes()).await;
                        let _ = socket.shutdown().await;
                        return;
                    }
                }

                let body_text = if is_planning {
                    plan_json.as_str()
                } else {
                    "Goal step completed after transient failure"
                };
                let reply_body = serde_json::json!({
                    "content": [{"type": "text", "text": body_text}],
                    "stop_reason": "end_turn",
                    "usage": {"input_tokens": 5, "output_tokens": 5}
                })
                .to_string();
                let resp = format!(
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                    reply_body.len(),
                    reply_body
                );
                let _ = socket.write_all(resp.as_bytes()).await;
                let _ = socket.shutdown().await;
            });
        }
    });

    let host = AsterCodeAgent::new(launch)
        .with_goal_transient_recovery_delay(std::time::Duration::from_millis(1));
    tokio::task::LocalSet::new()
        .run_until(async move {
            let id = host
                .new_session(acp::NewSessionRequest::new(root.path()))
                .await
                .unwrap()
                .session_id;
            let outcome = tokio::time::timeout(
                std::time::Duration::from_secs(15),
                prompt(&host, &id, "/goal Finish task reliably"),
            )
            .await
            .expect("goal transient recovery must finish promptly")
            .expect("goal must auto-recover after slice 1 transient provider failure");
            assert_eq!(outcome.stop_reason, acp::StopReason::EndTurn);
            assert!(
                exec_calls.load(Ordering::SeqCst) >= 12,
                "slice 1 exhausted 11 transient attempts and slice 2 completed"
            );
            let _ = stop_tx.send(());
            server.await.unwrap();
        })
        .await;

    // Non-retryable 401 must still fail closed immediately without auto-recovery.
    let auth_root = tempfile::tempdir().unwrap();
    let auth_listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let mut auth_launch = test_launch(Some(auth_root.path().join("store")));
    auth_launch.workspace = auth_root.path().into();
    auth_launch.config.providers[0].base_url =
        Some(format!("http://{}/v1", auth_listener.local_addr().unwrap()));
    let auth_exec_calls = Arc::new(AtomicUsize::new(0));
    let server_auth_calls = Arc::clone(&auth_exec_calls);
    let (auth_stop_tx, mut auth_stop_rx) = tokio::sync::oneshot::channel::<()>();

    let auth_server = tokio::spawn(async move {
        let plan_json = serde_json::json!({
            "intent": "plan",
            "requires_planning": true,
            "goal": {"description": "Auth fail closed", "success_criteria": ["Done"]},
            "execution_plan": {
                "complexity": "Simple",
                "stages": [{"id": "s1", "description": "Stop on 401", "success_criteria": "Passed"}]
            },
            "optimized_input": "Auth fail closed"
        })
        .to_string();
        loop {
            let accepted = tokio::select! {
                _ = &mut auth_stop_rx => break,
                res = auth_listener.accept() => res,
            };
            let Ok((mut socket, _)) = accepted else {
                break;
            };
            let calls = Arc::clone(&server_auth_calls);
            let plan_json = plan_json.clone();
            tokio::spawn(async move {
                let mut reader = BufReader::new(&mut socket);
                let mut line = String::new();
                let mut content_length = 0usize;
                loop {
                    line.clear();
                    if reader.read_line(&mut line).await.unwrap_or(0) == 0 || line == "\r\n" {
                        break;
                    }
                    if let Some(val) = line.to_ascii_lowercase().strip_prefix("content-length:") {
                        content_length = val.trim().parse().unwrap_or(0);
                    }
                }
                let mut body_buf = vec![0u8; content_length];
                let _ = reader.read_exact(&mut body_buf).await;
                let req_text = String::from_utf8_lossy(&body_buf);
                let is_planning = req_text.contains("pre_analysis")
                    || req_text.contains("Analyze this user request");
                if !is_planning {
                    calls.fetch_add(1, Ordering::SeqCst);
                    let body = r#"{"type":"error","error":{"type":"authentication_error","message":"invalid key"}}"#;
                    let resp = format!(
                        "HTTP/1.1 401 Unauthorized\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                        body.len(),
                        body
                    );
                    let _ = socket.write_all(resp.as_bytes()).await;
                    let _ = socket.shutdown().await;
                    return;
                }
                let reply_body = serde_json::json!({
                    "content": [{"type": "text", "text": plan_json}],
                    "stop_reason": "end_turn",
                    "usage": {"input_tokens": 5, "output_tokens": 5}
                })
                .to_string();
                let resp = format!(
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                    reply_body.len(),
                    reply_body
                );
                let _ = socket.write_all(resp.as_bytes()).await;
                let _ = socket.shutdown().await;
            });
        }
    });

    let auth_host = AsterCodeAgent::new(auth_launch)
        .with_goal_transient_recovery_delay(std::time::Duration::from_millis(1));
    tokio::task::LocalSet::new()
        .run_until(async move {
            let id = auth_host
                .new_session(acp::NewSessionRequest::new(auth_root.path()))
                .await
                .unwrap()
                .session_id;
            let err = tokio::time::timeout(
                std::time::Duration::from_secs(10),
                prompt(&auth_host, &id, "/goal Stop on 401"),
            )
            .await
            .expect("401 must fail immediately")
            .expect_err("non-retryable 401 must not auto-recover");
            assert!(!err.to_string().is_empty());
            assert_eq!(
                auth_exec_calls.load(Ordering::SeqCst),
                1,
                "401 must execute exactly once with zero auto-recovery slices"
            );
            let _ = auth_stop_tx.send(());
            auth_server.await.unwrap();
        })
        .await;
}
