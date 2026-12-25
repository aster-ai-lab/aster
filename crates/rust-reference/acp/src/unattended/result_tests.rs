use super::*;

#[test]
fn transient_provider_exhaustion_overrides_an_earlier_completion_gate_error() {
    for status in [429, 503] {
        let mut progress = RunProgress::new();
        progress.phase = ExecutionPhase::Joining;
        progress
            .remember_error("completion gate: workspace mutation has no bound Passed verification");
        let provider: anyhow::Error =
            aster_core::llm::RetryExhaustedError::from_status(11, status, "fixture").into();
        let failure = aster_core::llm::RetryableProviderFailure::from_error(&provider).unwrap();
        let error: anyhow::Error = RetryableExternalFailure(failure).into();
        progress.remember_failure(&error);
        let (outcome, reason) = classify_failure(&progress, &error);
        let report = serde_json::to_value(progress.report(outcome, reason)).unwrap();
        assert_eq!(report["reason"], "retryable_external");
        assert_eq!(report["outcome"], "failed");
        assert_eq!(report["providerStatus"], status);
        assert_eq!(report["exitCode"], 1);
        assert!(report["lastError"]
            .as_str()
            .unwrap()
            .contains(&status.to_string()));
        assert!(!report["lastError"]
            .as_str()
            .unwrap()
            .contains("completion gate"));
    }
}

#[test]
fn an_unfinished_goal_refusal_is_a_failed_result_with_an_explicit_terminal_error() {
    let mut progress = RunProgress::new();
    progress.phase = ExecutionPhase::Streaming;
    progress.terminal_event = true;
    progress.remember_error("earlier recoverable tool failure");
    let error: anyhow::Error = crate::goal::GoalContinuationStopped(
        aster_core::goal_control::GoalTickDecisionV1::NeedsInput,
    )
    .into();
    progress.remember_failure(&error);
    let (outcome, reason) = classify_failure(&progress, &error);
    let report = serde_json::to_value(progress.report(outcome, reason)).unwrap();
    assert_eq!(report["outcome"], "failed");
    assert_eq!(report["reason"], "execution_failed");
    assert_eq!(report["exitCode"], 1);
    assert!(report["lastError"]
        .as_str()
        .unwrap()
        .contains("goal.continuation_stopped"));
    assert!(report["lastError"]
        .as_str()
        .unwrap()
        .contains("next=needs_input"));
}

#[test]
fn report_serializes_terminal_reason_and_counters() {
    let mut progress = RunProgress::new();
    progress.turns = 3;
    progress.tool_calls = 5;
    progress.successful_tool_calls = 4;
    progress.artifact_evidence_count = 2;
    progress.error_count = 1;
    progress.provider = Some("openai".to_string());
    progress.provider_status = Some(402);
    progress.terminal_event = true;
    let report = progress.report(
        ExecutionResultOutcomeV1::Succeeded,
        TerminalReason::AgentEnd,
    );
    let json = serde_json::to_value(report).expect("report JSON");
    assert_eq!(json["schema"], TERMINAL_BENCH_RESULT_SCHEMA_V1);
    assert_eq!(json["outcome"], "succeeded");
    assert_eq!(json["reason"], "agent_end");
    assert_eq!(json["terminalEvent"], true);
    assert_eq!(json["turns"], 3);
    assert_eq!(json["toolCalls"], 5);
    assert_eq!(json["successfulToolCalls"], 4);
    assert_eq!(json["artifactEvidenceCount"], 2);
    assert_eq!(json["errorCount"], 1);
    assert_eq!(json["provider"], "openai");
    assert_eq!(json["providerStatus"], 402);
}

#[test]
fn reported_errors_are_bounded_without_breaking_utf8() {
    let error = bound_error("错误".repeat(MAX_REPORTED_ERROR_BYTES));
    assert!(error.is_char_boundary(error.len()));
    assert!(error.len() <= MAX_REPORTED_ERROR_BYTES);
    assert!(error.ends_with('…'));
}

#[test]
fn stream_eof_is_reported_as_a_failed_terminal_reason() {
    let mut progress = RunProgress::new();
    progress.stream_closed_without_terminal_event = true;
    let error = anyhow::anyhow!("stream ended");
    let (outcome, reason) = classify_failure(&progress, &error);
    assert!(matches!(outcome, ExecutionResultOutcomeV1::Failed));
    assert!(matches!(
        reason,
        TerminalReason::StreamClosedWithoutTerminalEvent
    ));
}

#[test]
fn a_child_tool_http_401_outranks_stream_closed_class() {
    let mut progress = RunProgress::new();
    progress.stream_closed_without_terminal_event = true;
    progress.tool_calls = 1;
    note_provider_rejection(&mut progress, "boyue API account has no balance (HTTP 401)");
    progress.remember_error("Aster Code stream ended without a terminal event");
    let error = anyhow::anyhow!("Aster Code stream ended without a terminal event");
    let (outcome, reason) = classify_failure(&progress, &error);
    assert!(matches!(outcome, ExecutionResultOutcomeV1::Failed));
    assert!(matches!(reason, TerminalReason::ProviderRejected));
    assert_eq!(
        progress.last_error(),
        Some("boyue API account has no balance (HTTP 401)")
    );
}

#[test]
fn a_historical_boyue_invalid_token_line_is_still_provider_rejected() {
    let mut progress = RunProgress::new();
    progress.stream_closed_without_terminal_event = true;
    note_provider_rejection(&mut progress, "boyue API returned HTTP 401: Invalid token");
    let error = anyhow::anyhow!("Aster Code stream ended without a terminal event");
    let (_, reason) = classify_failure(&progress, &error);
    assert!(matches!(reason, TerminalReason::ProviderRejected));
}

#[test]
fn a_clean_worker_exit_is_not_the_generic_stream_closed_reason() {
    let mut progress = RunProgress::new();
    progress.mark_worker_exited_without_terminal_event();
    let error = anyhow::anyhow!("Aster Code worker exited without a terminal event");
    let (outcome, reason) = classify_failure(&progress, &error);
    assert!(matches!(outcome, ExecutionResultOutcomeV1::Failed));
    assert!(matches!(
        reason,
        TerminalReason::WorkerExitedWithoutTerminalEvent
    ));
}

#[test]
fn remembered_http_402_outranks_stream_closed_class() {
    let mut progress = RunProgress::new();
    progress.stream_closed_without_terminal_event = true;
    progress
        .remember_error("deepseek API returned HTTP 402: Insufficient Balance (request_id: test)");
    let error = anyhow::anyhow!("Aster Code stream ended without a terminal event");
    let (outcome, reason) = classify_failure(&progress, &error);
    assert!(matches!(outcome, ExecutionResultOutcomeV1::Failed));
    assert!(matches!(reason, TerminalReason::ProviderRejected));
}

#[test]
fn execution_deadline_is_reported_as_timed_out() {
    let progress = RunProgress::new();
    let error = anyhow::Error::new(ExecutionDeadline).context("finish unattended attempt");
    let (outcome, reason) = classify_failure(&progress, &error);
    assert!(matches!(outcome, ExecutionResultOutcomeV1::TimedOut));
    assert!(matches!(reason, TerminalReason::DeadlineExceeded));
}

#[test]
fn goal_deadline_keeps_its_terminal_reason_through_adapter_context() {
    let mut progress = RunProgress::new();
    progress.phase = ExecutionPhase::Streaming;
    progress.remember_error("earlier recoverable tool failure");
    let source = aster_core::goal_control::GoalControlError::Refused {
        refusal: aster_core::goal_control::GoalRefusal::DeadlineExpired,
        reason: "automatic continuation deadline has expired",
    };
    let error = anyhow::Error::new(aster_core::CodeError::Internal(source.into()))
        .context("next goal slice");
    progress.remember_failure(&error);
    let (outcome, reason) = classify_failure(&progress, &error);
    let report = serde_json::to_value(progress.report(outcome, reason)).unwrap();
    assert_eq!(report["outcome"], "timed_out");
    assert_eq!(report["reason"], "deadline_exceeded");
    assert_eq!(report["exitCode"], 1);
    assert!(report["lastError"]
        .as_str()
        .unwrap()
        .contains("goal.deadline_expired"));
}

#[test]
fn rendered_deadline_words_do_not_grant_a_host_timeout_result() {
    let mut progress = RunProgress::new();
    progress.phase = ExecutionPhase::Streaming;
    for text in [
        "goal.deadline_expired: automatic continuation deadline has expired",
        "Execution timeout exceeded",
    ] {
        let error = anyhow::anyhow!("{text}");
        let (outcome, reason) = classify_failure(&progress, &error);
        assert!(matches!(outcome, ExecutionResultOutcomeV1::Failed));
        assert!(matches!(reason, TerminalReason::ExecutionFailed));
    }
}

#[test]
fn missing_action_evidence_is_a_terminal_failure() {
    let mut progress = RunProgress::new();
    progress.terminal_event = true;
    progress.mark_evidence_missing();
    let error = anyhow::anyhow!("agent ended without evidence");
    let (outcome, reason) = classify_failure(&progress, &error);
    assert!(matches!(outcome, ExecutionResultOutcomeV1::Failed));
    assert!(matches!(reason, TerminalReason::EvidenceMissing));
}

#[test]
fn typed_provider_response_is_classified_without_text_matching() {
    let progress = RunProgress::new();
    let error = anyhow::Error::new(aster_core::llm::NonRetryableLlmError::from_status(
        "openai", 402, "quota",
    ));
    let (outcome, reason) = classify_failure(&progress, &error);
    assert!(matches!(outcome, ExecutionResultOutcomeV1::Failed));
    assert!(matches!(reason, TerminalReason::ProviderRejected));
}

#[test]
fn typed_provider_response_wins_over_deadline_words_in_body() {
    let progress = RunProgress::new();
    let error = anyhow::Error::new(aster_core::llm::NonRetryableLlmError::from_status(
        "openai",
        400,
        "request deadline rejected by provider",
    ));
    let (outcome, reason) = classify_failure(&progress, &error);
    assert!(matches!(outcome, ExecutionResultOutcomeV1::Failed));
    assert!(matches!(reason, TerminalReason::ProviderRejected));
}

#[test]
fn retry_exhaustion_is_classified_as_provider_exhausted() {
    let progress = RunProgress::new();
    let error = anyhow::anyhow!(
        "LLM API request failed after 11 attempts. Last status: 429 Body: rate limited"
    );
    let (outcome, reason) = classify_failure(&progress, &error);
    assert!(matches!(outcome, ExecutionResultOutcomeV1::Failed));
    assert!(matches!(reason, TerminalReason::ProviderExhausted));
}

#[test]
fn typed_retry_exhaustion_is_classified_without_rendered_text() {
    let progress = RunProgress::new();
    let error = anyhow::Error::new(aster_core::llm::RetryExhaustedError::from_status(
        2,
        503,
        "service unavailable",
    ));
    let (outcome, reason) = classify_failure(&progress, &error);
    assert!(matches!(outcome, ExecutionResultOutcomeV1::Failed));
    assert!(matches!(reason, TerminalReason::ProviderExhausted));
}

#[test]
fn typed_provider_failure_metadata_is_retained_in_report() {
    let mut progress = RunProgress::new();
    let error = anyhow::Error::new(aster_core::llm::NonRetryableLlmError::from_status(
        "anthropic",
        401,
        "denied",
    ));
    progress.remember_failure(&error);
    let report = progress.report(
        ExecutionResultOutcomeV1::Failed,
        TerminalReason::ProviderRejected,
    );
    let json = serde_json::to_value(report).expect("report JSON");
    assert_eq!(json["provider"], "anthropic");
    assert_eq!(json["providerStatus"], 401);
}

#[test]
fn typed_retry_failure_status_is_retained_in_report() {
    let mut progress = RunProgress::new();
    let error = anyhow::Error::new(aster_core::llm::RetryExhaustedError::from_status(
        3,
        429,
        "rate limited",
    ));
    progress.remember_failure(&error);
    let report = progress.report(
        ExecutionResultOutcomeV1::Failed,
        TerminalReason::ProviderExhausted,
    );
    let json = serde_json::to_value(report).expect("report JSON");
    assert_eq!(json["providerStatus"], 429);
}

#[test]
fn artifact_evidence_counter_walks_nested_tool_metadata() {
    let metadata = serde_json::json!({
        "artifact_uri": "aster://one",
        "nested": [{"artifact_uri": "aster://two"}, {"other": true}]
    });
    assert_eq!(count_artifact_evidence(&metadata), 2);
}

#[tokio::test]
async fn result_persistence_is_atomic_and_replaces_previous_report() {
    let directory = tempfile::tempdir().expect("temporary directory");
    let path = directory.path().join("aster.result.json");
    let mut progress = RunProgress::new();
    progress.terminal_event = true;
    let first = progress.report(
        ExecutionResultOutcomeV1::Succeeded,
        TerminalReason::AgentEnd,
    );
    persist_result(&path, &first)
        .await
        .expect("write first report");

    let second = progress.report(
        ExecutionResultOutcomeV1::Failed,
        TerminalReason::ExecutionFailed,
    );
    persist_result(&path, &second)
        .await
        .expect("replace report");
    let bytes = tokio::fs::read(&path).await.expect("read report");
    let value: serde_json::Value = serde_json::from_slice(&bytes).expect("valid report JSON");
    assert_eq!(value["outcome"], "failed");
    assert_eq!(value["reason"], "execution_failed");
    let entries = std::fs::read_dir(directory.path())
        .expect("list result directory")
        .collect::<std::result::Result<Vec<_>, _>>()
        .expect("read result directory entries");
    assert_eq!(entries.len(), 1, "temporary file must not remain");
}

#[test]
fn tool_effect_unresolved_failure_classifies_distinctly_from_worker_join_failed() {
    let mut progress = RunProgress::new();
    progress.phase = ExecutionPhase::Streaming;
    progress.remember_error("earlier recoverable tool failure");
    let error: anyhow::Error =
        ToolEffectUnresolvedFailure(aster_core::harness_loop::ToolEffectUnresolved {
            obligation_ids: vec!["1:0:0:auto-task".to_string()],
        })
        .into();
    progress.remember_failure(&error);
    let (outcome, reason) = classify_failure(&progress, &error);
    let report = serde_json::to_value(progress.report(outcome, reason)).unwrap();
    assert_eq!(report["outcome"], "failed");
    assert_eq!(report["reason"], "tool_effect_unresolved");
    assert_eq!(report["exitCode"], 1);
    assert!(
        report["lastError"]
            .as_str()
            .unwrap()
            .contains("tool_effect_unresolved:"),
        "lastError should carry exact unresolved detail: {report}"
    );

    // Also verify wrapped anyhow context chains carrying core ToolEffectUnresolved
    // (such as pre-stream admission errors) classify identically.
    let mut progress2 = RunProgress::new();
    progress2.phase = ExecutionPhase::Startup;
    let wrapped = anyhow::Error::new(aster_core::harness_loop::ToolEffectUnresolved {
        obligation_ids: vec!["1:0:0:pre-stream".to_string()],
    })
    .context("start Aster Code stream");
    progress2.remember_failure(&wrapped);
    let (outcome2, reason2) = classify_failure(&progress2, &wrapped);
    assert!(matches!(outcome2, ExecutionResultOutcomeV1::Failed));
    assert!(matches!(reason2, TerminalReason::ToolEffectUnresolved));
    assert_eq!(
        unresolved_tool_effect(&wrapped).map(|u| u.obligation_ids.as_slice()),
        Some(&["1:0:0:pre-stream".to_string()][..])
    );
}

#[test]
fn fact_store_unavailable_failure_classifies_distinctly_from_generic_errors() {
    let mut progress = RunProgress::new();
    progress.phase = ExecutionPhase::Streaming;
    progress.remember_error("earlier recoverable tool failure");
    let wrapped = anyhow::Error::new(aster_effect::ActorError::FactStoreUnavailable {
        detail: "state root was deleted mid-run".into(),
    })
    .context("next goal slice");
    progress.remember_failure(&wrapped);
    let (outcome, reason) = classify_failure(&progress, &wrapped);
    let report = serde_json::to_value(progress.report(outcome, reason)).unwrap();
    assert_eq!(report["outcome"], "failed");
    assert_eq!(report["reason"], "fact_store_unavailable");
    assert_eq!(report["exitCode"], 1);
    assert!(
        report["lastError"]
            .as_str()
            .unwrap()
            .contains("fact store unavailable"),
        "lastError must preserve fact-store diagnostics over earlier errors: {report}"
    );
    assert!(fact_store_unavailable(&wrapped)
        .as_deref()
        .is_some_and(|detail| detail.contains("state root was deleted mid-run")));
}
