use super::*;

fn digest(index: u32) -> String {
    format!("{index:064x}")
}

fn facts(gate_digest: Option<String>, tools: usize, failed: bool) -> AttemptFacts {
    AttemptFacts {
        gate_digest,
        tools,
        failed,
        last_error: None,
        provider_failure: None,
        reconciliation: None,
        fact_store_unavailable: None,
    }
}

#[test]
fn provider_retries_leave_task_admission_budgets_untouched() {
    let mut budget = HostAdmissionBudget::default();
    for delay in [1, 2] {
        assert_eq!(
            budget.provider_retry_delay(),
            Some(std::time::Duration::from_secs(delay))
        );
    }
    assert_eq!(budget.provider_retry_delay(), None);
    assert_eq!(
        (
            budget.idle_used,
            budget.non_terminal_used,
            budget.unproven_stops
        ),
        (0, 0, 0)
    );
    budget.provider_failures = 0;
    assert_eq!(
        budget.provider_retry_delay(),
        Some(std::time::Duration::from_secs(1))
    );
}

#[test]
fn distinct_mutation_digests_do_not_consume_the_idle_retry_budget() {
    let mut bound = HashSet::new();
    let mut budget = HostAdmissionBudget::default();
    for index in 0..(HOST_MAX_GATE_BINDS as u32) {
        assert_eq!(
            host_admission_step(
                &mut bound,
                &mut budget,
                &facts(Some(digest(index)), 3, true),
                true
            ),
            HostAdmissionStep::BindNewDigest,
        );
    }
    assert_eq!(bound.len(), HOST_MAX_GATE_BINDS);
    assert_eq!(budget.idle_used, 0);
    assert_eq!(budget.non_terminal_used, 0);
    assert_eq!(budget.unproven_stops, 0);
    // An already-bound digest fails closed before budget exhaustion.
    assert_eq!(
        host_admission_step(
            &mut bound,
            &mut budget,
            &facts(Some(digest(0)), 3, true),
            true
        ),
        HostAdmissionStep::SameDigestStillOpen,
    );
    // A further distinct digest past HOST_MAX_GATE_BINDS fails closed (#392).
    assert_eq!(
        host_admission_step(
            &mut bound,
            &mut budget,
            &facts(Some(digest(HOST_MAX_GATE_BINDS as u32)), 3, true),
            true
        ),
        HostAdmissionStep::GateBindBudgetExhausted,
    );
}

#[test]
fn a_tool_using_stop_after_a_bind_is_not_a_grade_until_the_cap() {
    let mut bound = HashSet::from([digest(7)]);
    let mut budget = HostAdmissionBudget::default();
    let stop = facts(None, 2, false);
    for expected in 1..=HOST_UNPROVEN_STOPS {
        assert_eq!(
            host_admission_step(&mut bound, &mut budget, &stop, true),
            HostAdmissionStep::NudgeUnprovenStop,
        );
        assert_eq!(budget.unproven_stops, expected);
    }
    assert_eq!(
        host_admission_step(&mut bound, &mut budget, &stop, true),
        HostAdmissionStep::FreshContextReview,
    );
    assert!(budget.fresh_review_used);
    assert_eq!(budget.unproven_stops, 0);
    for _ in 1..=HOST_UNPROVEN_STOPS {
        assert_eq!(
            host_admission_step(&mut bound, &mut budget, &stop, true),
            HostAdmissionStep::NudgeUnprovenStop,
        );
    }
    assert_eq!(
        host_admission_step(&mut bound, &mut budget, &stop, true),
        HostAdmissionStep::Finish,
    );
    assert_eq!(budget.idle_used, 0);
    assert_eq!(
        host_admission_step(
            &mut bound,
            &mut budget,
            &facts(Some(digest(7)), 2, true),
            true
        ),
        HostAdmissionStep::SameDigestStillOpen,
    );
}

#[test]
fn idle_and_non_terminal_retries_still_stop() {
    let mut bound = HashSet::new();
    let mut budget = HostAdmissionBudget::default();
    for _ in 0..(HOST_IDLE_ATTEMPTS - 1) {
        assert_eq!(
            host_admission_step(&mut bound, &mut budget, &facts(None, 2, false), true),
            HostAdmissionStep::NudgeBeforeAnyGate,
        );
    }
    assert_eq!(
        host_admission_step(&mut bound, &mut budget, &facts(None, 2, false), true),
        HostAdmissionStep::Finish,
    );

    let mut bound = HashSet::from([digest(4)]);
    let mut budget = HostAdmissionBudget::default();
    for _ in 0..(HOST_IDLE_ATTEMPTS - 1) {
        assert_eq!(
            host_admission_step(&mut bound, &mut budget, &facts(None, 0, true), false),
            HostAdmissionStep::NudgeIdleAfterBind,
        );
    }
    assert_eq!(
        host_admission_step(&mut bound, &mut budget, &facts(None, 0, false), true),
        HostAdmissionStep::Finish,
    );

    let mut bound = HashSet::new();
    let mut budget = HostAdmissionBudget::default();
    for _ in 0..(HOST_IDLE_ATTEMPTS - 1) {
        assert_eq!(
            host_admission_step(&mut bound, &mut budget, &facts(None, 4, true), false),
            HostAdmissionStep::RetryNonTerminal,
        );
    }
    assert_eq!(
        host_admission_step(&mut bound, &mut budget, &facts(None, 4, true), false),
        HostAdmissionStep::NonTerminalExhausted,
    );
}

#[test]
fn host_report_binds_a_passed_required_check_to_the_digest() {
    let digest = digest(9);
    let report = host_verification_report(&digest);
    assert_eq!(
        report.schema,
        aster_core::verification::VERIFICATION_REPORT_SCHEMA
    );
    assert_eq!(report.effect_digest.as_deref(), Some(digest.as_str()));
    assert_eq!(report.status, VerificationStatus::Passed);
    assert!(report
        .checks
        .iter()
        .all(|check| check.required && check.status == VerificationStatus::Passed));
}

#[test]
fn host_notes_keep_the_bind_distinct_from_the_grader() {
    let digest = digest(1);
    let gate = "completion gate: workspace mutation digest (work/explore.py) has no bound Passed verification. Next step: run one `bash` command that exits 0 and includes `test -f work/explore.py`.";
    let bound = bind_continuation(&digest, Some(gate), 1);
    assert!(bound.contains(&digest));
    assert!(bound.contains(gate));
    assert!(bound.contains("Next step: run one `bash` command"));
    assert!(!bound.contains("Repeated host gate bind"));
    assert!(!bind_continuation(&digest, Some("unrelated error"), 1).contains("unrelated error"));
    let repeated = bind_continuation(&digest, Some(gate), 2);
    assert!(repeated.contains("Repeated host gate bind (2/8)"));
    assert!(repeated.contains("remove any temporary or backup side-effect files"));
    for note in [
        TASK_PROOF_NOTE,
        bound.as_str(),
        UNPROVEN_STOP_CONTINUATION,
        &first_prompt("task"),
    ] {
        assert!(note.contains("not the task grader"), "{note}");
    }
    assert!(first_prompt("the task").starts_with("the task\n\n"));
    assert!(FRESH_REVIEW_FOCUS.contains("Drop claims"));
    assert!(non_terminal_continuation("boom").contains("(boom)"));
}

#[test]
fn the_profile_answers_for_itself_with_every_capability_on() {
    let profile = Unattended::new(1_000, None).expect("profile");
    let skills = PathBuf::from("/skills");
    let options = profile
        .session_options("sid", "openai/gpt-test", vec![skills.clone()])
        .expect("options");
    assert_eq!(options.session_id.as_deref(), Some("sid"));
    assert_eq!(options.model.as_deref(), Some("openai/gpt-test"));
    assert!(options.confirmation_manager.is_some());
    assert!(options.permission_checker.is_none());
    assert!(options.confirmation_policy.is_none());
    // File memory resolves under the state root, so no store override.
    assert!(options.memory_store.is_none());
    assert!(options.skill_registry.is_none());
    assert_eq!(options.skill_dirs, vec![skills]);
    assert!(options.watch_skill_dirs.is_empty());
    assert!(options.code_intelligence);
    let delegation = options.auto_delegation.as_ref().expect("delegation");
    assert!(delegation.enabled && delegation.auto_parallel && delegation.allow_manual_delegation);
    assert_eq!(options.max_parallel_tasks, Some(MAX_PARALLEL_TASKS));
    assert!(options.session_store.is_none());
    assert_eq!(options.planning_mode, PlanningMode::Enabled);
    assert_eq!(options.reasoning_effort.as_deref(), Some("max"));
    assert_eq!(options.llm_api_timeout_ms, Some(LLM_TIMEOUT_MS));
    assert_eq!(options.max_tool_rounds, Some(MAX_TOOL_ROUNDS));
    assert_eq!(options.max_continuation_turns, Some(MAX_CONTINUATION_TURNS));
    assert_eq!(options.max_execution_time_ms, Some(1_000));
    let slots = options.prompt_slots.expect("prompt slots");
    assert_eq!(slots.style, Some(AgentStyle::GeneralPurpose));
    assert_eq!(slots.extra.as_deref(), Some(TASK_PROOF_NOTE));
    assert_eq!(options.work_policy.unwrap().id(), "engineering-v1");
    assert!(Unattended::new(0, None).is_err());
}

#[test]
fn native_effort_and_reset_are_admitted() {
    for token in [
        "default", "none", "minimal", "low", "medium", "high", "xhigh", "max",
    ] {
        let profile = Unattended::new(1_000, None)
            .unwrap()
            .with_reasoning_effort(token)
            .unwrap();
        assert_eq!(profile.reasoning_effort, token);
    }
    for token in ["ultracode", "unknown"] {
        assert!(Unattended::new(1_000, None)
            .unwrap()
            .with_reasoning_effort(token)
            .is_err());
    }
}

#[test]
fn an_engineering_launch_puts_the_named_policy_on_every_session() {
    let profile = Unattended::new(1_000, None)
        .and_then(|profile| profile.with_engineering_policy("engineering-v1"))
        .expect("profile");
    let options = profile
        .session_options("sid", "m", Vec::new())
        .expect("options");
    let expected = crate::engineering::named_policy("engineering-v1").expect("policy");
    assert!(options.work_policy.as_ref() == Some(&expected));
    assert!(Unattended::new(1_000, None)
        .and_then(|profile| profile.with_engineering_policy("engineering-v9"))
        .is_err());
}

#[test]
fn a_goal_launch_has_a_small_stall_bound_within_the_run_deadline() {
    let goal = Unattended::new(1_000, None).expect("profile");
    let policy = goal.goal_control(5_000).expect("policy").expect("goal");
    assert!(policy.automatic_enabled);
    assert_eq!(policy.max_slices.get(), 1_000);
    assert_eq!(policy.max_no_progress_slices.get(), 3);
    assert_eq!(policy.deadline_unix_ms.get(), 6_000);
    policy.check_admission(5_000).expect("admissible");
    let options = goal
        .session_options("sid", "m", Vec::new())
        .expect("options");
    assert_eq!(options.planning_mode, PlanningMode::Enabled);
    let disabled = goal
        .without_goal_continuation()
        .with_engineering_policy("none")
        .unwrap();
    assert!(disabled.goal_control(5_000).unwrap().is_none());
    let options = disabled.session_options("sid", "m", vec![]).unwrap();
    assert!(options.work_policy.is_none());
    assert_eq!(options.planning_mode, PlanningMode::Disabled);
}

#[tokio::test]
async fn auto_approval_never_parks_a_tool() {
    let profile = Unattended::new(1_000, None).expect("profile");
    let manager = profile
        .session_options("sid", "m", Vec::new())
        .expect("options")
        .confirmation_manager
        .expect("confirmation manager");
    assert!(!manager.requires_confirmation("bash").await);
}

#[test]
fn events_count_into_the_record_and_the_gate_digest_is_read_back() {
    let mut progress = RunProgress::new();
    let mut attempt = AttemptFacts::default();
    let gate = format!(
        "completion gate: workspace mutation {} (src/lib.rs) has no bound Passed verification",
        digest(3)
    );
    for event in [
        AgentEvent::TurnStart { turn: 0 },
        AgentEvent::ToolStart {
            id: "t1".into(),
            name: "bash".into(),
        },
        AgentEvent::ToolEnd {
            id: "t1".into(),
            name: "bash".into(),
            output: "ok".into(),
            exit_code: 0,
            metadata: Some(serde_json::json!({"artifact_uri": "aster://one"})),
            error_kind: None,
            args: None,
        },
        AgentEvent::ToolEnd {
            id: "t2".into(),
            name: "read".into(),
            output: "denied".into(),
            exit_code: 1,
            metadata: None,
            error_kind: None,
            args: None,
        },
        AgentEvent::Error { message: gate },
    ] {
        note_event(&mut progress, &mut attempt, &event);
    }
    assert_eq!(progress.turns, 1);
    assert_eq!(progress.tool_calls, 2, "a start alone is not a call");
    assert_eq!(progress.successful_tool_calls, 1);
    assert_eq!(progress.artifact_evidence_count, 1);
    assert_eq!(progress.error_count, 1);
    assert!(!progress.terminal_event);
    assert_eq!(attempt.tools, 2);
    assert!(attempt.failed);
    assert_eq!(attempt.gate_digest, Some(digest(3)));

    let mut other = AttemptFacts::default();
    note_event(
        &mut progress,
        &mut other,
        &AgentEvent::Error {
            message: "provider returned HTTP 500".into(),
        },
    );
    assert!(other.failed);
    assert_eq!(other.gate_digest, None);
}

#[test]
fn a_failed_tool_that_reports_http_401_is_a_provider_rejection() {
    let mut progress = RunProgress::new();
    let mut attempt = AttemptFacts::default();
    note_event(
        &mut progress,
        &mut attempt,
        &AgentEvent::ToolEnd {
            id: "task-1".into(),
            name: "task".into(),
            output: "boyue API account has no balance (HTTP 401)".into(),
            exit_code: 1,
            metadata: None,
            error_kind: None,
            args: None,
        },
    );
    assert!(attempt.failed);
    assert_eq!(progress.successful_tool_calls, 0);
    assert_eq!(progress.provider_status, Some(401));
    let error = anyhow::anyhow!("Aster Code stream ended without a terminal event");
    let (_, reason) = result::classify_failure(&progress, &error);
    assert!(matches!(reason, result::TerminalReason::ProviderRejected));
}

#[test]
fn note_event_preserves_typed_tool_effect_unresolved_reconciliation() {
    let mut progress = RunProgress::new();
    let mut attempt = AttemptFacts::default();
    let unresolved = aster_core::harness_loop::ToolEffectUnresolved {
        obligation_ids: vec!["1:0:0:auto-task".into()],
    };
    note_event(
        &mut progress,
        &mut attempt,
        &AgentEvent::ToolEffectUnresolved {
            error: unresolved.clone(),
        },
    );
    assert!(attempt.failed);
    assert_eq!(
        attempt
            .reconciliation
            .as_ref()
            .map(|e| e.obligation_ids.as_slice()),
        Some(unresolved.obligation_ids.as_slice())
    );
    let error: anyhow::Error = result::ToolEffectUnresolvedFailure(unresolved).into();
    progress.remember_failure(&error);
    let (outcome, reason) = result::classify_failure(&progress, &error);
    assert!(matches!(
        outcome,
        aster_core::execution_identity::ExecutionResultOutcomeV1::Failed
    ));
    assert!(matches!(
        reason,
        result::TerminalReason::ToolEffectUnresolved
    ));
}

#[test]
fn gate_continuations_count_events_across_attempts_without_claiming_host_binds() {
    let mut progress = RunProgress::new();
    for turn in [2, 4] {
        let mut facts = AttemptFacts::default();
        note_event(
            &mut progress,
            &mut facts,
            &AgentEvent::CompletionGateContinued {
                turn,
                observation_digests: vec![digest(1)],
                gate_continuation_count: 1,
            },
        );
        assert!(facts.gate_digest.is_none());
        assert!(!facts.failed);
    }
    let report = serde_json::to_value(progress.report(
        aster_core::execution_identity::ExecutionResultOutcomeV1::Failed,
        result::TerminalReason::ExecutionFailed,
    ))
    .unwrap();
    assert_eq!(report["gateContinuationCount"], 2);
    assert_eq!(report["hostGateBindCount"], 0);
    assert_eq!(report["errorCount"], 0);
}

#[test]
fn permission_denied_is_counted_as_unsuccessful_tool_call() {
    let mut progress = RunProgress::new();
    let mut facts = AttemptFacts::default();
    note_event(
        &mut progress,
        &mut facts,
        &AgentEvent::PermissionDenied {
            tool_id: "call-1".into(),
            tool_name: "bash".into(),
            args: serde_json::json!({"command": "echo hi"}),
            reason: "child_checker_denied".into(),
        },
    );
    assert_eq!(progress.tool_calls, 1);
    assert_eq!(progress.successful_tool_calls, 0);
    assert_eq!(facts.tools, 1);
    assert!(!facts.failed);
}

#[test]
fn unattended_state_root_is_isolated_from_tmp_aster_acp_globs_and_workspace() {
    let workspace = tempfile::tempdir().unwrap();
    let candidates = unattended_state_parent_candidates(Some(workspace.path()));
    assert!(
        !candidates.is_empty(),
        "must yield at least one isolated state-root parent"
    );
    let temp_dir = std::env::temp_dir();
    let primary = &candidates[0];
    assert!(
        !primary.starts_with(workspace.path()),
        "state parent must never land inside the graded workspace: {}",
        primary.display()
    );
    assert!(
        !primary
            .file_name()
            .and_then(|name| name.to_str())
            .is_some_and(|name| name.starts_with("aster-acp-")),
        "state parent must not match /tmp/aster-acp-* globs: {}",
        primary.display()
    );
    // When a user home/state directory exists, the primary candidate lives
    // completely outside temp_dir; even the last-resort fallback uses a
    // hidden dot-prefixed directory outside `/tmp/aster-acp-*`.
    let fallback = candidates.last().unwrap();
    if fallback.starts_with(&temp_dir) {
        let relative = fallback.strip_prefix(&temp_dir).unwrap();
        let first_component = relative
            .components()
            .next()
            .unwrap()
            .as_os_str()
            .to_string_lossy();
        assert!(
            first_component.starts_with('.'),
            "temp_dir fallback must be dot-prefixed so /tmp/aster-acp-* never matches it: {first_component}"
        );
    }

    // Creating a concrete run directory inside a temp parent uses opaque
    // `run-<hex>` naming (never `aster-acp-*`) and owner-only permissions.
    let sandbox_parent = tempfile::tempdir().unwrap();
    let created = create_private_run_dir(&sandbox_parent.path().join("state")).unwrap();
    let leaf = created.file_name().unwrap().to_str().unwrap();
    assert!(leaf.starts_with("run-"), "unexpected leaf name: {leaf}");
    assert!(!leaf.starts_with("aster-acp-"));
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mode = std::fs::metadata(&created).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o700);
    }

    assert!(
        TASK_PROOF_NOTE.contains("never remove host runtime or state directories"),
        "host proof note must explicitly keep host runtime dirs out of cleanup scope"
    );
}

#[test]
fn note_event_preserves_typed_fact_store_unavailable_with_terminal_event() {
    let mut progress = RunProgress::new();
    let mut attempt = AttemptFacts::default();
    let detail = "fact store unavailable: fact log directory was removed or unlinked".to_string();
    note_event(
        &mut progress,
        &mut attempt,
        &AgentEvent::FactStoreUnavailable {
            message: detail.clone(),
        },
    );
    assert!(attempt.failed);
    assert!(progress.terminal_event);
    assert_eq!(progress.error_count, 1);
    assert_eq!(
        attempt.fact_store_unavailable.as_deref(),
        Some(detail.as_str())
    );

    let error: anyhow::Error = result::FactStoreUnavailableFailure(detail.clone()).into();
    progress.remember_failure(&error);
    let (outcome, reason) = result::classify_failure(&progress, &error);
    assert!(matches!(
        outcome,
        aster_core::execution_identity::ExecutionResultOutcomeV1::Failed
    ));
    assert!(matches!(
        reason,
        result::TerminalReason::FactStoreUnavailable
    ));
    let report = serde_json::to_value(progress.report(outcome, reason)).unwrap();
    assert_eq!(report["outcome"], "failed");
    assert_eq!(report["reason"], "fact_store_unavailable");
    assert_eq!(report["terminalEvent"], true);
    assert_eq!(report["exitCode"], 1);
    assert_eq!(report["lastError"], detail);
}
