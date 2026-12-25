use super::*;

const INVALID_COMPLEXITY: &str = r#"{"intent":"plan","requires_planning":true,"goal":{"description":"Repair callers","success_criteria":["Tests pass"]},"execution_plan":{"complexity":"Unknown","stages":[]},"optimized_input":"Repair callers"}"#;

fn bind_source(session: &AgentSession, text: &str) {
    let log = session
        .run_admission
        .fact_log_slot()
        .lock()
        .unwrap()
        .clone()
        .unwrap();
    let thread = crate::fact_control::thread_for_session(session.session_id());
    let facts = log
        .append(
            &thread,
            &[aster_effect::NewFact {
                kind: "user.message".into(),
                key: "authorized-plan".into(),
                payload: serde_json::json!({"text":text}),
            }],
            None,
        )
        .unwrap();
    let before = session.goal_definition().unwrap().unwrap();
    let mut revision = command(session, None);
    revision.kind = GoalCommandKindV1::Revise;
    revision.operation_id = "scope-revision".into();
    revision.expected_goal_revision = Some(before.binding.goal_revision);
    revision.expected_plan_revision = before.plan_revision;
    revision.expected_goal_sequence = Some(before.goal_sequence);
    revision.scope_fact_sequences = vec![facts.last().unwrap().seq];
    session.apply_goal_definition(revision).unwrap();
}

#[derive(Default)]
struct PlanningBudget {
    checks: AtomicUsize,
    usage: Mutex<Vec<TokenUsage>>,
    deny: bool,
}

#[async_trait::async_trait]
impl crate::budget::BudgetGuard for PlanningBudget {
    async fn check_before_llm(&self, _: &str, _: usize) -> crate::budget::BudgetDecision {
        self.checks.fetch_add(1, Ordering::SeqCst);
        if self.deny {
            crate::budget::BudgetDecision::Deny {
                resource: "tokens".into(),
                reason: "Planning budget exhausted".into(),
            }
        } else {
            crate::budget::BudgetDecision::Allow
        }
    }

    async fn record_after_llm(&self, _: &str, usage: &TokenUsage) {
        self.usage.lock().unwrap().push(usage.clone());
    }
}

#[tokio::test]
async fn generated_plan_is_typed_and_does_not_accept_progress_or_replace_the_plan() {
    let root = tempfile::tempdir().unwrap();
    let budget = Arc::new(PlanningBudget::default());
    let contract = crate::verification::VerificationContractV1::new(
        "caller-check",
        "cargo test --locked --lib",
        ["src/**"],
    )
    .unwrap();
    let (agent, session, client) = fixture(
        root.path(),
        false,
        options("generated-plan")
            .with_budget_guard(budget.clone())
            .with_verification_contract(contract.clone()),
    )
    .await;
    client.scripted.lock().unwrap().push_back(LlmResponse {
        message: Message::assistant(r#"{"intent":"plan","requires_planning":true,"goal":{"description":"Repair callers","success_criteria":["Original tests pass"]},"execution_plan":{"complexity":"Medium","stages":[{"id":"repair","description":"Repair callers","success_criteria":"Current callers compile"},{"id":"verify","description":"Run original tests","dependencies":["repair"],"success_criteria":"Original tests pass"}]},"optimized_input":"Repair callers and verify"}"#),
        usage: TokenUsage { prompt_tokens: 11, completion_tokens: 7, total_tokens: 18, ..Default::default() },
        stop_reason: None, token_logprobs: vec![], meta: None,
    });
    let before = session.goal_definition().unwrap().unwrap();
    let plan = session.generate_goal_plan().await.unwrap();
    assert_eq!(plan.steps.len(), 2);
    assert_eq!(plan.steps[1].dependencies, ["repair"]);
    assert!(plan
        .steps
        .iter()
        .all(|step| step.status == crate::planning::TaskStatus::Pending));
    let after = session.goal_definition().unwrap().unwrap();
    assert_eq!(before.goal_sequence, after.goal_sequence);
    assert_eq!(before.plan_revision, after.plan_revision);
    assert!(!after.plan_accepted);
    assert_eq!(client.calls.load(Ordering::SeqCst), 1);
    assert_eq!(budget.checks.load(Ordering::SeqCst), 1);
    assert_eq!(budget.usage.lock().unwrap()[0].total_tokens, 18);
    assert_eq!(session.recorded_usage_tokens(), (11, 7, 18));
    assert!(client.inputs.lock().unwrap()[0].contains("Repair existing callers"));
    assert!(client.inputs.lock().unwrap()[0]
        .contains(&serde_json::to_value(&contract).unwrap().to_string()));
    assert!(client.systems.lock().unwrap()[0]
        .contains("Each stage requires fresh independent verification with status Passed"));
    assert!(client.systems.lock().unwrap()[0].contains("execution_plan.stages"));
    session.close().await;
    agent.close().await;
}

#[tokio::test]
async fn denied_planning_budget_never_enters_the_provider() {
    let root = tempfile::tempdir().unwrap();
    let budget = Arc::new(PlanningBudget {
        deny: true,
        ..Default::default()
    });
    let (agent, session, client) = fixture(
        root.path(),
        false,
        options("plan-denied").with_budget_guard(budget.clone()),
    )
    .await;
    assert!(matches!(
        session.generate_goal_plan().await,
        Err(crate::error::CodeError::BudgetExhausted { .. })
    ));
    assert_eq!(budget.checks.load(Ordering::SeqCst), 1);
    assert_eq!(client.calls.load(Ordering::SeqCst), 0);
    assert!(budget.usage.lock().unwrap().is_empty());
    assert_eq!(session.recorded_usage_tokens(), (0, 0, 0));
    session.close().await;
    agent.close().await;
}

#[tokio::test]
async fn malformed_goal_stage_responses_fail_without_accepting_a_plan() {
    for response in [
        "[]",
        r#"{"execution_plan":null}"#,
        r#"{"execution_plan":{"steps":[]}}"#,
        r#"{"execution_plan":{"stages":null}}"#,
    ] {
        let root = tempfile::tempdir().unwrap();
        let (agent, session, client) = fixture(root.path(), false, options("invalid-stages")).await;
        client.scripted.lock().unwrap().push_back(LlmResponse {
            message: Message::assistant(response),
            usage: TokenUsage::default(),
            stop_reason: None,
            token_logprobs: vec![],
            meta: None,
        });
        let before = session.goal_definition().unwrap().unwrap();
        assert!(session.generate_goal_plan().await.is_err(), "{response}");
        let after = session.goal_definition().unwrap().unwrap();
        assert_eq!(before.goal_sequence, after.goal_sequence);
        assert!(!after.plan_accepted);
        session.close().await;
        agent.close().await;
    }
}

#[tokio::test]
async fn a_noncanonical_complexity_uses_the_bounded_repair_and_counts_both_responses() {
    let root = tempfile::tempdir().unwrap();
    let (agent, session, client) = fixture(root.path(), false, options("repair-complexity")).await;
    let mut response = serde_json::json!({"intent":"Plan","requires_planning":true,
        "goal":{"description":"Repair callers","success_criteria":["Current tests pass"]},
        "execution_plan":{"complexity":"moderate","stages":[{"id":"repair","description":"Repair and verify callers","success_criteria":"Current tests pass"}]},
        "optimized_input":"Repair callers and verify"});
    for (complexity, prompt_tokens, completion_tokens) in [("moderate", 5, 3), ("Medium", 7, 4)] {
        response["execution_plan"]["complexity"] = complexity.into();
        client.scripted.lock().unwrap().push_back(LlmResponse {
            message: Message::assistant(&response.to_string()),
            usage: TokenUsage {
                prompt_tokens,
                completion_tokens,
                total_tokens: prompt_tokens + completion_tokens,
                ..Default::default()
            },
            stop_reason: None,
            token_logprobs: vec![],
            meta: None,
        });
    }
    let before = session.goal_definition().unwrap().unwrap().goal_sequence;
    let plan = session.generate_goal_plan().await.unwrap();
    assert_eq!(plan.complexity, crate::planning::Complexity::Medium);
    assert_eq!(client.calls.load(Ordering::SeqCst), 2);
    assert_eq!(session.recorded_usage_tokens(), (12, 7, 19));
    let after = session.goal_definition().unwrap().unwrap();
    assert_eq!(after.goal_sequence, before);
    assert!(!after.plan_accepted);
    session.close().await;
    agent.close().await;
}

#[tokio::test]
async fn dropping_a_planner_releases_admission_without_accepting_a_plan() {
    let root = tempfile::tempdir().unwrap();
    let (agent, session, client) = fixture(root.path(), false, options("plan-cancelled")).await;
    let sequence = session.goal_definition().unwrap().unwrap().goal_sequence;
    client.stall_at.store(1, Ordering::SeqCst);
    let entered = Arc::new(tokio::sync::Notify::new());
    let notify = entered.clone();
    *client.before_response.lock().unwrap() = Some(Box::new(move |_| notify.notify_one()));
    client.scripted.lock().unwrap().push_back(LlmResponse {
        message: Message::assistant(INVALID_COMPLEXITY),
        usage: TokenUsage::default(),
        stop_reason: None,
        token_logprobs: vec![],
        meta: None,
    });
    let mut planning = Box::pin(session.generate_goal_plan());
    tokio::time::timeout(std::time::Duration::from_secs(5), async {
        tokio::select! {
            result = &mut planning => panic!("the model must stay pending: {result:?}"),
            _ = entered.notified() => {}
        }
    })
    .await
    .unwrap();
    assert!(matches!(
        session.generate_goal_plan().await,
        Err(crate::error::CodeError::SessionBusy { .. })
    ));
    drop(planning);
    assert_eq!(
        session.goal_definition().unwrap().unwrap().goal_sequence,
        sequence
    );
    assert!(session.generate_goal_plan().await.is_err());
    assert_eq!(
        client.calls.load(Ordering::SeqCst),
        4,
        "the new planner acquires admission and retains its two bounded repairs"
    );
    session.close().await;
    agent.close().await;
}

#[tokio::test]
async fn planning_sources_are_the_exact_bound_facts() {
    let root = tempfile::tempdir().unwrap();
    let (agent, session, client) = fixture(root.path(), false, options("plan-sources")).await;
    bind_source(&session, "AUTHORIZED-STAGES: repair callers, then run original tests. Do not claim either accepted yet.");
    assert!(
        session.generate_goal_plan().await.is_err(),
        "the model fixture returns malformed content"
    );
    let input = client.inputs.lock().unwrap()[0].clone();
    assert!(input.contains("AUTHORIZED-STAGES"));
    assert!(
        !input.contains("\"key\":\"plan\""),
        "unbound historical proposals are excluded"
    );
    session.close().await;
    agent.close().await;
}

#[tokio::test]
async fn oversized_planning_context_is_refused_before_the_provider() {
    let root = tempfile::tempdir().unwrap();
    let (agent, session, client) = fixture(
        root.path(),
        false,
        options("plan-window").with_max_context_tokens(12288),
    )
    .await;
    bind_source(&session, &"1234 ".repeat(16_384));
    assert!(matches!(
        session.generate_goal_plan().await,
        Err(crate::error::CodeError::Context(_))
    ));
    assert_eq!(client.calls.load(Ordering::SeqCst), 0);
    session.close().await;
    agent.close().await;
}

#[tokio::test]
async fn malformed_model_plan_is_not_replaced_with_a_generic_task() {
    let root = tempfile::tempdir().unwrap();
    let (agent, session, client) = fixture(root.path(), false, options("invalid-plan")).await;
    let before = session.goal_definition().unwrap().unwrap().goal_sequence;
    client.scripted.lock().unwrap().push_back(LlmResponse {
        message: Message::assistant(INVALID_COMPLEXITY),
        usage: TokenUsage {
            prompt_tokens: 11,
            completion_tokens: 7,
            total_tokens: 18,
            ..Default::default()
        },
        stop_reason: None,
        token_logprobs: vec![],
        meta: None,
    });
    assert!(session.generate_goal_plan().await.is_err());
    assert_eq!(
        session.recorded_usage_tokens(),
        (11, 7, 18),
        "a rejected plan still consumed a successful provider response"
    );
    assert_eq!(
        session.goal_definition().unwrap().unwrap().goal_sequence,
        before
    );
    assert_eq!(client.calls.load(Ordering::SeqCst), 3);
    session.close().await;
    assert!(matches!(
        session.generate_goal_plan().await,
        Err(crate::error::CodeError::SessionClosed { .. })
    ));
    agent.close().await;
}

#[tokio::test]
async fn the_model_can_select_the_original_single_step_without_rewriting_the_objective() {
    let root = tempfile::tempdir().unwrap();
    let (agent, session, client) = fixture(root.path(), false, options("simple-plan")).await;
    client.scripted.lock().unwrap().push_back(LlmResponse {
        message: Message::assistant(r#"{"intent":"GeneralPurpose","requires_planning":false,"goal":{"description":"A shorter model label","success_criteria":[]},"execution_plan":{"complexity":"Simple","stages":[]},"optimized_input":"A rewritten request"}"#),
        usage: TokenUsage::default(), stop_reason: None, token_logprobs: vec![], meta: None,
    });
    let plan = session.generate_goal_plan().await.unwrap();
    assert_eq!(plan.goal, "Repair existing callers");
    assert_eq!(plan.steps.len(), 1);
    assert_eq!(plan.steps[0].content, "Repair existing callers");
    assert_eq!(
        plan.steps[0].success_criteria.as_deref(),
        Some("All original checks pass")
    );
    assert_eq!(client.calls.load(Ordering::SeqCst), 1);
    session.close().await;
    agent.close().await;
}

#[tokio::test]
async fn durable_stage_plans_preserve_more_than_five_steps_in_order() {
    let root = tempfile::tempdir().unwrap();
    let (agent, session, client) = fixture(root.path(), false, options("eight-stage-plan")).await;
    let steps = (0..8).map(|index| serde_json::json!({"id":format!("stage-{index}"),"description":format!("Deliver stage {index}"),"dependencies":if index == 0 {vec![]} else {vec![format!("stage-{}", index-1)]},"success_criteria":format!("Artifact {index} passes its original check")})).collect::<Vec<_>>();
    let response = serde_json::json!({"intent":"Plan","requires_planning":true,"goal":{"description":"Deliver the eight stages","success_criteria":["All eight artifacts pass"]},"execution_plan":{"complexity":"VeryComplex","stages":steps},"optimized_input":"Deliver the eight authorized stages"});
    client.scripted.lock().unwrap().push_back(LlmResponse {
        message: Message::assistant(&response.to_string()),
        usage: TokenUsage::default(),
        stop_reason: None,
        token_logprobs: vec![],
        meta: None,
    });
    let plan = session.generate_goal_plan().await.unwrap();
    assert_eq!(plan.steps.len(), 8);
    for (index, step) in plan.steps.iter().enumerate() {
        assert_eq!(step.id, format!("stage-{index}"));
    }
    assert_eq!(plan.steps[7].dependencies, ["stage-6"]);
    session.close().await;
    agent.close().await;
}

#[tokio::test]
async fn the_goal_deadline_cancels_auxiliary_planning_and_refuses_a_late_retry() {
    use super::automatic::{now_ms, policy};
    let root = tempfile::tempdir().unwrap();
    let (agent, session, client) = fixture_with(
        root.path(),
        false,
        options("plan-deadline"),
        Some(policy(true, 8, 4, now_ms() + 3_000)),
    )
    .await;
    client.stall_at.store(1, Ordering::SeqCst);
    let error = tokio::time::timeout(
        std::time::Duration::from_secs(5),
        session.generate_goal_plan(),
    )
    .await
    .unwrap()
    .unwrap_err();
    let is_deadline = |error: crate::error::CodeError| {
        matches!(error,
        crate::error::CodeError::Internal(source) if matches!(source.downcast_ref::<crate::goal_control::GoalControlError>(), Some(crate::goal_control::GoalControlError::Refused { refusal: crate::goal_control::GoalRefusal::DeadlineExpired, .. })))
    };
    assert!(is_deadline(error));
    assert!(is_deadline(session.generate_goal_plan().await.unwrap_err()));
    assert_eq!(client.calls.load(Ordering::SeqCst), 1);
    assert!(!session.goal_definition().unwrap().unwrap().plan_accepted);
    session.close().await;
    agent.close().await;
}

#[tokio::test]
async fn planning_deadline_includes_waiting_for_the_shared_scheduler() {
    use super::automatic::{now_ms, policy};
    let root = tempfile::tempdir().unwrap();
    let (agent, session, client) = fixture_with(
        root.path(),
        false,
        options("queued-plan-deadline"),
        Some(policy(true, 8, 4, now_ms() + 3_000)),
    )
    .await;
    let scheduler = &session.task_scheduler;
    let capacity = scheduler.stats().await.unwrap().max_active;
    let cancellation = tokio_util::sync::CancellationToken::new();
    let mut occupied = Vec::new();
    for index in 0..capacity {
        occupied.push(
            scheduler
                .acquire(
                    crate::task_scheduler::TaskPriority::Foreground,
                    format!("occupied-{index}"),
                    &cancellation,
                )
                .await
                .unwrap(),
        );
    }
    let result = tokio::time::timeout(
        std::time::Duration::from_secs(4),
        session.generate_goal_plan(),
    )
    .await;
    assert!(
        result.is_ok(),
        "the Goal deadline must include scheduler waiting"
    );
    assert!(
        matches!(result.unwrap().unwrap_err(), crate::error::CodeError::Internal(source)
        if matches!(source.downcast_ref::<crate::goal_control::GoalControlError>(), Some(crate::goal_control::GoalControlError::Refused { refusal: crate::goal_control::GoalRefusal::DeadlineExpired, .. })))
    );
    assert_eq!(client.calls.load(Ordering::SeqCst), 0);
    drop(occupied);
    session.close().await;
    agent.close().await;
}

#[test]
fn queued_fact_reads_respect_the_deadline_and_release_original_admission() {
    use super::automatic::{now_ms, policy};
    tokio::runtime::Builder::new_current_thread().enable_all().max_blocking_threads(1)
        .build().unwrap().block_on(async {
            let root = tempfile::tempdir().unwrap();
            let (agent, session, client) = fixture_with(root.path(), false, options("queued-fact-read"), Some(policy(true, 8, 4, now_ms()+3_000))).await;
            let sequence = session.goal_definition().unwrap().unwrap().goal_sequence;
            let (entered, waiting) = tokio::sync::oneshot::channel();
            let (release, blocked) = std::sync::mpsc::channel();
            let blocker = tokio::task::spawn_blocking(move || {
                entered.send(()).unwrap();
                blocked.recv_timeout(std::time::Duration::from_secs(10)).unwrap();
            });
            waiting.await.unwrap();
            let result = tokio::time::timeout(std::time::Duration::from_secs(4), session.generate_goal_plan()).await;
            release.send(()).unwrap();
            blocker.await.unwrap();
            tokio::task::spawn_blocking(|| ()).await.unwrap();
            let error = result.expect("a blocked pool must not block the async deadline").unwrap_err();
            assert!(matches!(error, crate::error::CodeError::Internal(source) if matches!(source.downcast_ref::<crate::goal_control::GoalControlError>(), Some(crate::goal_control::GoalControlError::Refused { refusal: crate::goal_control::GoalRefusal::DeadlineExpired, .. }))));
            assert_eq!(client.calls.load(Ordering::SeqCst), 0);
            assert_eq!(session.goal_definition().unwrap().unwrap().goal_sequence, sequence);
            let lease = session.run_admission.try_acquire(session.session_id()).unwrap();
            drop(lease);
            session.close().await;
            agent.close().await;
        });
}

#[tokio::test]
async fn preview_goal_plan_writes_zero_facts_on_success_failure_and_cancellation() {
    let root = tempfile::tempdir().unwrap();
    let agent = Agent::from_config(fixture_config(None)).await.unwrap();
    let client = Arc::new(GoalClient::default());
    let session = agent
        .build_session(
            root.path().display().to_string(),
            client.clone(),
            &options("preview-plan")
                .with_planning_mode(crate::PlanningMode::Enabled)
                .with_goal_tracking(true),
        )
        .unwrap();
    let draft = command(&session, None);
    let thread = crate::fact_control::thread_for_session(session.session_id());

    // 1. Failure leaves zero Goal facts.
    client.scripted.lock().unwrap().push_back(LlmResponse {
        message: Message::assistant(INVALID_COMPLEXITY),
        usage: TokenUsage::default(),
        stop_reason: None,
        token_logprobs: vec![],
        meta: None,
    });
    assert!(session.preview_goal_plan(&draft).await.is_err());
    assert!(session.goal_definition().unwrap().is_none());
    assert!(
        crate::fact_control::read_workspace_facts(root.path(), &thread)
            .unwrap()
            .is_empty()
    );

    // 2. Success also leaves zero Goal facts until explicitly committed.
    let valid = serde_json::json!({
        "intent": "plan",
        "requires_planning": true,
        "goal": {"description": "Repair existing callers", "success_criteria": ["All original checks pass"]},
        "execution_plan": {
            "complexity": "Simple",
            "stages": [{"id": "repair", "description": "Repair and verify", "success_criteria": "Checks pass"}]
        },
        "optimized_input": "Repair existing callers"
    });
    client.scripted.lock().unwrap().push_back(LlmResponse {
        message: Message::assistant(&valid.to_string()),
        usage: TokenUsage::default(),
        stop_reason: None,
        token_logprobs: vec![],
        meta: None,
    });
    let plan = session.preview_goal_plan(&draft).await.unwrap();
    assert_eq!(plan.steps.len(), 1);
    assert!(session.goal_definition().unwrap().is_none());
    assert!(
        crate::fact_control::read_workspace_facts(root.path(), &thread)
            .unwrap()
            .is_empty()
    );

    // 3. Cancellation leaves zero Goal facts and releases admission.
    client
        .stall_at
        .store(client.calls.load(Ordering::SeqCst) + 1, Ordering::SeqCst);
    let entered = Arc::new(tokio::sync::Notify::new());
    let notify = entered.clone();
    *client.before_response.lock().unwrap() = Some(Box::new(move |_| notify.notify_one()));
    let mut pending = Box::pin(session.preview_goal_plan(&draft));
    tokio::select! {
        res = &mut pending => panic!("expected pending preview: {res:?}"),
        _ = entered.notified() => {}
    }
    drop(pending);
    assert!(session.goal_definition().unwrap().is_none());
    assert!(session
        .run_admission
        .try_acquire(session.session_id())
        .is_ok());

    session.close().await;
    agent.close().await;
}

#[test]
fn workspace_planning_snapshot_skips_ignored_dirs_extracts_manifests_and_caps_at_8kib() {
    let empty_root = tempfile::tempdir().unwrap();
    assert!(
        crate::agent_api::goal_facade::collect_workspace_planning_snapshot(empty_root.path())
            .is_none(),
        "empty workspace must return None"
    );

    let root = tempfile::tempdir().unwrap();
    for ignored in [".git", "target", "node_modules", ".venv", "dist", "build"] {
        std::fs::create_dir_all(root.path().join(ignored)).unwrap();
        std::fs::write(root.path().join(ignored).join("noise.txt"), "skip").unwrap();
    }
    std::fs::create_dir_all(root.path().join("crates/core")).unwrap();
    std::fs::write(root.path().join("README.md"), "# repo").unwrap();
    std::fs::write(
        root.path().join("Cargo.toml"),
        "[package]\nname = \"demo\"\nversion = \"0.1.0\"\nedition = \"2021\"\n[workspace]\nmembers = [\"crates/core\"]\n",
    )
    .unwrap();
    std::fs::write(
        root.path().join("package.json"),
        r#"{"name":"web","version":"1.0.0","scripts":{"build":"rsbuild build","test":"vitest"}}"#,
    )
    .unwrap();
    std::fs::write(
        root.path().join("justfile"),
        "# comment\ntest:\n\tcargo test\nbuild-studio:\n\tcargo build\n",
    )
    .unwrap();

    let snap = crate::agent_api::goal_facade::collect_workspace_planning_snapshot(root.path())
        .expect("snapshot");
    let entries = snap["entries"].as_array().unwrap();
    assert!(entries.iter().any(|v| v == "crates/"));
    assert!(entries.iter().any(|v| v == "Cargo.toml"));
    for ignored in [
        ".git/",
        "target/",
        "node_modules/",
        ".venv/",
        "dist/",
        "build/",
    ] {
        assert!(!entries.iter().any(|v| v == ignored), "must skip {ignored}");
    }
    assert_eq!(snap["manifests"]["Cargo.toml"]["package_name"], "demo");
    assert_eq!(
        snap["manifests"]["package.json"]["scripts"],
        serde_json::json!(["build", "test"])
    );
    assert_eq!(
        snap["manifests"]["justfile"]["recipes"],
        serde_json::json!(["build-studio", "test"])
    );
    assert!(serde_json::to_vec(&snap).unwrap().len() <= 8 * 1024);

    // Oversized directory listing still stays bounded at <= 8 KiB.
    for i in 0..120 {
        std::fs::write(
            root.path()
                .join(format!("long_file_entry_{i:03}_{}.txt", "x".repeat(80))),
            "",
        )
        .unwrap();
    }
    let big = crate::agent_api::goal_facade::collect_workspace_planning_snapshot(root.path())
        .expect("bounded snapshot");
    assert!(serde_json::to_vec(&big).unwrap().len() <= 8 * 1024);
    assert_eq!(big["entries_truncated"], serde_json::json!(true));

    #[cfg(unix)]
    {
        let link_root = tempfile::tempdir().unwrap();
        let outside = tempfile::tempdir().unwrap();
        let secret_cargo = outside.path().join("Cargo.toml");
        std::fs::write(&secret_cargo, "[package]\nname = \"secret\"\n").unwrap();
        std::os::unix::fs::symlink(&secret_cargo, link_root.path().join("Cargo.toml")).unwrap();
        let link_snap =
            crate::agent_api::goal_facade::collect_workspace_planning_snapshot(link_root.path())
                .expect("symlink entry should list name");
        assert!(link_snap["entries"]
            .as_array()
            .unwrap()
            .iter()
            .any(|v| v == "Cargo.toml@"));
        assert!(
            link_snap.get("manifests").is_none(),
            "symlinked manifest must never be read: {link_snap}"
        );
    }
}

#[tokio::test]
async fn goal_planning_context_drops_workspace_snapshot_when_budget_is_tight() {
    let root = tempfile::tempdir().unwrap();
    std::fs::write(
        root.path().join("Cargo.toml"),
        "[package]\nname = \"tight-fit\"\nversion = \"0.1.0\"\n[workspace]\nmembers = [\"a\", \"b\", \"c\"]\n",
    )
    .unwrap();
    for i in 0..40 {
        std::fs::write(
            root.path()
                .join(format!("module_{i:02}_{}.rs", "y".repeat(30))),
            "",
        )
        .unwrap();
    }
    let agent = Agent::from_config(fixture_config(None)).await.unwrap();
    let client = Arc::new(GoalClient::default());
    let session = agent
        .build_session(
            root.path().display().to_string(),
            client,
            &options("tight-ctx")
                .with_planning_mode(crate::PlanningMode::Enabled)
                .with_goal_tracking(true),
        )
        .unwrap();
    let draft = command(&session, None);
    let thread = crate::fact_control::thread_for_session(session.session_id());
    let (_, prepared) = session
        .prepare_goal_definition(&[], &thread, &draft)
        .unwrap();
    let goal = prepared.definition;

    let mut ctx = crate::agent_api::goal_facade::GoalPlanningContext::from_session(&session);
    ctx.context_window = 64_000;
    let (with_snap_prompt, with_snap_req) = ctx.build_request(&goal, &[], false).unwrap();
    let with_snap_val: serde_json::Value = serde_json::from_str(&with_snap_prompt).unwrap();
    assert!(with_snap_val.get("workspace_snapshot").is_some());

    let mut val_without = with_snap_val.clone();
    val_without
        .as_object_mut()
        .unwrap()
        .remove("workspace_snapshot");
    let without_prompt =
        serde_json::Value::Object(val_without.as_object().unwrap().clone()).to_string();
    let language = ctx.reply_language.clone().or_else(|| {
        crate::prompts::resolve_product_output_language(
            ctx.default_language.as_deref(),
            &goal.goal.description,
        )
    });
    let req_without = crate::planning::LlmPlanner::goal_pre_analysis_request(
        &without_prompt,
        language.as_deref(),
    );
    let tokens_without =
        crate::llm::structured::estimate_initial_prompt_tokens(&req_without, ctx.support);
    let tokens_with =
        crate::llm::structured::estimate_initial_prompt_tokens(&with_snap_req, ctx.support);
    assert!(
        tokens_with > tokens_without + 10,
        "snapshot should cost tokens: {tokens_with} vs {tokens_without}"
    );

    // Set window strictly between tokens_without + output_reserve and tokens_with + output_reserve.
    ctx.context_window = tokens_without + ctx.output_reserve + 5;
    let (fallback_prompt, _) = ctx.build_request(&goal, &[], false).unwrap();
    let fallback_val: serde_json::Value = serde_json::from_str(&fallback_prompt).unwrap();
    assert!(
        fallback_val.get("workspace_snapshot").is_none(),
        "tight budget must drop workspace_snapshot rather than failing"
    );

    session.close().await;
    agent.close().await;
}

#[test]
fn generated_goal_plan_normalizes_oversized_cjk_criteria_blank_fields_and_cycles() {
    let goal = crate::planning::AgentGoal::new("按规划完成k3s的优化和修复")
        .with_criteria(vec!["所有端到端测试与形式化验证通过".into()]);

    let huge_cjk_criteria = "验证所有k3s阶段端到端测试100%通过且形式化模型无反例；".repeat(30);
    assert!(huge_cjk_criteria.len() > 1024);
    let mut plan = crate::planning::ExecutionPlan::new(
        format!("目标\0{}", "长描述".repeat(1500)),
        crate::planning::Complexity::Complex,
    );
    plan.add_step(
        crate::planning::Task::new("stage-1", "阶段一：完成k3s核心优化\0并验证")
            .with_success_criteria(huge_cjk_criteria)
            .with_dependencies(vec![
                "stage-2".into(),
                "nonexistent".into(),
                "stage-1".into(),
            ]),
    );
    plan.add_step(
        crate::planning::Task::new("stage-2", "阶段二：完成形式化验证")
            .with_success_criteria("   \n\t ")
            .with_dependencies(vec!["stage-1".into(), "stage-1".into()]),
    );

    assert!(crate::goal_control::validate_goal_plan(&plan).is_err());

    crate::agent_api::goal_facade::normalize_generated_goal_plan(&mut plan, &goal);

    crate::goal_control::validate_goal_plan(&plan)
        .expect("normalized LLM goal plan must always satisfy durable Goal bounds");
    let c0 = plan.steps[0].success_criteria.as_deref().unwrap();
    assert!(c0.len() <= 1024 && c0.ends_with('…'));
    let c1 = plan.steps[1].success_criteria.as_deref().unwrap();
    assert!(!c1.trim().is_empty() && c1.len() <= 1024);
    assert!(!plan.goal.contains('\0') && plan.goal.len() <= 4096);
}
