//! The unattended prompt: the host admission loop around repeated core
//! streams of one ACP prompt. Interactive prompts never reach this module.

use super::*;
use crate::unattended::result::{
    classify_failure, persist_result, ExecutionDeadline, ExecutionPhase,
    FactStoreUnavailableFailure, RetryableExternalFailure, RunProgress, TerminalReason,
    ToolEffectUnresolvedFailure,
};
use crate::unattended::{
    bind_continuation, first_prompt, host_admission_step, host_verification_report,
    non_terminal_continuation, note_event, AttemptFacts, HostAdmissionBudget, HostAdmissionStep,
    Unattended, BEFORE_ANY_GATE_CONTINUATION, FRESH_REVIEW_FOCUS, IDLE_AFTER_BIND_CONTINUATION,
    UNPROVEN_STOP_CONTINUATION,
};
use anyhow::{bail, Context};
use aster_core::execution_identity::ExecutionResultOutcomeV1;

pub(super) enum Attempt {
    Ended {
        turn_permit: OwnedMutexGuard<()>,
        facts: AttemptFacts,
        join_failure: Option<String>,
    },
    Cancelled(acp::Result<acp::PromptResponse>),
}

impl AsterCodeAgent {
    /// Run `task` to a terminal host decision, then write the result record.
    /// The turn permit is held across attempts, so no other prompt interleaves.
    pub(super) async fn unattended_prompt(
        &self,
        session_id: &acp::SessionId,
        session: &AgentSession,
        task: &str,
        generation: u64,
        turn_permit: &mut Option<OwnedMutexGuard<()>>,
        unattended: &Unattended,
    ) -> acp::Result<acp::PromptResponse> {
        let mut progress = RunProgress::new();
        let run = self
            .unattended_run(
                session_id,
                session,
                task,
                generation,
                turn_permit,
                unattended,
                &mut progress,
            )
            .await;
        let mut failure = match run {
            Ok(Some(cancelled)) => return cancelled,
            Ok(None) => None,
            Err(error) => Some(error),
        };
        if let Some(error) = &failure {
            progress.remember_failure(error);
        }
        if failure.is_none() && !progress.has_action_evidence() {
            progress.mark_evidence_missing();
            failure = Some(anyhow::anyhow!(
                "Aster Code agent ended without a successful tool execution"
            ));
        }
        let (outcome, reason) = match &failure {
            None => (
                ExecutionResultOutcomeV1::Succeeded,
                TerminalReason::AgentEnd,
            ),
            Some(error) => classify_failure(&progress, error),
        };
        if let Some(detail) = failure
            .as_ref()
            .and_then(crate::unattended::result::fact_store_unavailable)
        {
            if !progress.terminal_event {
                self.emit_turn_outcome(
                    session_id,
                    turn::fact_store_unavailable_outcome_payload(&detail),
                )
                .await;
                progress.terminal_event = true;
            }
        }
        if let Some(path) = &unattended.result_file {
            if let Err(error) = persist_result(path, &progress.report(outcome, reason)).await {
                tracing::error!(path = %path.display(), "could not write the result record: {error:#}");
                failure.get_or_insert(error);
            }
        }
        match failure {
            None => Ok(acp::PromptResponse::new(acp::StopReason::EndTurn)),
            // These outcomes are recorded in the result file. Returning a
            // JSON-RPC internal error makes Harbor's summary say only
            // "Internal error" and hides the reason.
            Some(_)
                if matches!(
                    reason,
                    TerminalReason::ProviderRejected
                        | TerminalReason::RetryableExternal
                        | TerminalReason::WorkerExitedWithoutTerminalEvent
                        | TerminalReason::StreamClosedWithoutTerminalEvent
                        | TerminalReason::DeadlineExceeded
                        | TerminalReason::EvidenceMissing
                ) =>
            {
                Ok(acp::PromptResponse::new(acp::StopReason::EndTurn))
            }
            Some(error) => {
                if let Some(unresolved) = crate::unattended::result::unresolved_tool_effect(&error)
                {
                    Err(turn::reconciliation_error(unresolved))
                } else if let Some(detail) =
                    crate::unattended::result::fact_store_unavailable(&error)
                {
                    Err(turn::fact_store_unavailable_error(&detail))
                } else {
                    Err(agent_failure_error(&format!("{error:#}")))
                }
            }
        }
    }

    /// `Ok(Some(_))` is a cancelled prompt and writes no record, like a
    /// killed native runner.
    #[allow(clippy::too_many_arguments)]
    async fn unattended_run(
        &self,
        session_id: &acp::SessionId,
        session: &AgentSession,
        task: &str,
        generation: u64,
        turn_permit: &mut Option<OwnedMutexGuard<()>>,
        unattended: &Unattended,
        progress: &mut RunProgress,
    ) -> anyhow::Result<Option<acp::Result<acp::PromptResponse>>> {
        let mut prompt = first_prompt(task);
        let mut bound_digests = HashSet::new();
        let mut budget = HostAdmissionBudget::default();
        let started_at = progress.started_at;
        let budget_time = std::time::Duration::from_millis(unattended.max_execution_ms);
        let remaining = || budget_time.saturating_sub(started_at.elapsed());
        let mut goal_tick = if unattended.goal_continuation {
            if remaining().is_zero() {
                return Err(ExecutionDeadline.into());
            }
            let tick = tokio::select! {
                biased;
                _ = self.wait_for_turn_cancel(session_id.0.as_ref(), generation) => {
                    return Ok(Some(Ok(acp::PromptResponse::new(acp::StopReason::Cancelled))));
                }
                result = tokio::time::timeout(remaining(), crate::goal::bind_task_goal(session, task, async |_| {})) => {
                    result.map_err(|_| ExecutionDeadline)?.context("bind the task goal")?
                }
            };
            self.emit_goal_plan(session_id, session, true).await;
            Some(tick)
        } else {
            None
        };
        loop {
            if remaining().is_zero() {
                return Err(ExecutionDeadline.into());
            }
            progress.turns += 1;
            progress.phase = ExecutionPhase::Streaming;
            progress.terminal_event = false;
            // Each attempt is a fresh core run with the full core budget; the
            // run-wide deadline is what remains of the host budget.
            let admission = async {
                Ok::<_, anyhow::Error>(match goal_tick.take() {
                    Some(tick) => match session
                        .stream_goal_tick(&tick)
                        .await
                        .context("start the goal slice")?
                    {
                        aster_core::GoalTickStream::Started(stream) => stream,
                        aster_core::GoalTickStream::Decided(decision) => {
                            return Err(crate::goal::GoalContinuationStopped(decision).into());
                        }
                        aster_core::GoalTickStream::Replayed(snapshot) => {
                            bail!("the goal slice replayed Run {}", snapshot.id)
                        }
                    },
                    None => session
                        .stream_with_run(&prompt, None)
                        .await
                        .context("start Aster Code stream")?,
                })
            };
            let stream = tokio::select! {
                biased;
                _ = self.wait_for_turn_cancel(session_id.0.as_ref(), generation) => {
                    return Ok(Some(Ok(acp::PromptResponse::new(acp::StopReason::Cancelled))));
                }
                _ = tokio::time::sleep(remaining()) => return Err(ExecutionDeadline.into()),
                result = admission => result?,
            };
            let permit = turn_permit
                .take()
                .ok_or_else(|| anyhow::anyhow!("unattended run lost its turn permit"))?;
            let attempt = self
                .unattended_attempt(
                    session_id,
                    session,
                    stream,
                    generation,
                    permit,
                    progress,
                    remaining(),
                )
                .await?;
            let (permit, facts, join_failure) = match attempt {
                Attempt::Cancelled(response) => return Ok(Some(response)),
                Attempt::Ended {
                    turn_permit,
                    facts,
                    join_failure,
                } => (turn_permit, facts, join_failure),
            };
            *turn_permit = Some(permit);
            if let Some(detail) = facts.fact_store_unavailable.clone() {
                return Err(FactStoreUnavailableFailure(detail).into());
            }
            aster_core::state_root::verify_override_intact()?;
            if let Some(failure) = facts.provider_failure.filter(|_| join_failure.is_none()) {
                // An exact failed Goal Run cannot be replayed as a new slice.
                // Its provider has already applied the HTTP Retry-After policy.
                if unattended.goal_continuation {
                    return Err(RetryableExternalFailure(failure).into());
                }
                let Some(delay) = budget.provider_retry_delay() else {
                    return Err(RetryableExternalFailure(failure).into());
                };
                if let Some(detail) = &facts.last_error {
                    prompt = non_terminal_continuation(detail);
                }
                tokio::select! {
                    biased;
                    _ = self.wait_for_turn_cancel(session_id.0.as_ref(), generation) => {
                        return Ok(Some(Ok(acp::PromptResponse::new(acp::StopReason::Cancelled))));
                    }
                    _ = tokio::time::sleep(remaining()) => {
                        return Err(ExecutionDeadline.into());
                    }
                    _ = tokio::time::sleep(delay) => {}
                }
                continue;
            }
            budget.provider_failures = 0;
            if let Some(unresolved) = facts.reconciliation.clone() {
                return Err(ToolEffectUnresolvedFailure(unresolved).into());
            }
            if unattended.goal_continuation {
                if facts
                    .last_error
                    .as_deref()
                    .is_some_and(crate::unattended::result::is_provider_rejection)
                    || progress
                        .last_error()
                        .is_some_and(crate::unattended::result::is_provider_rejection)
                {
                    let detail = facts
                        .last_error
                        .clone()
                        .or_else(|| progress.last_error().map(str::to_owned))
                        .unwrap_or_else(|| "provider rejected the request".into());
                    bail!("{detail}");
                }
                if let Some(failure) = join_failure {
                    bail!("join Aster Code stream: {failure}");
                }
                // The next slice is another original Run. A freeform prompt
                // here would leave the goal unfinished and settle it as
                // interrupted.
                let next = tokio::select! {
                    biased;
                    _ = self.wait_for_turn_cancel(session_id.0.as_ref(), generation) => {
                        self.emit_goal_plan(session_id, session, false).await;
                        return Ok(Some(Ok(acp::PromptResponse::new(acp::StopReason::Cancelled))));
                    }
                    _ = tokio::time::sleep(remaining()) => {
                        self.emit_goal_plan(session_id, session, false).await;
                        return Err(ExecutionDeadline.into());
                    }
                    next = crate::goal::bound_goal_step(session) => next.context("next goal slice")?,
                };
                match next {
                    crate::goal::BoundGoalStep::Advance(tick) => {
                        self.emit_goal_plan(session_id, session, true).await;
                        goal_tick = Some(tick);
                        continue;
                    }
                    crate::goal::BoundGoalStep::Finished => {
                        self.emit_goal_plan(session_id, session, false).await;
                        return Ok(None);
                    }
                    crate::goal::BoundGoalStep::Stopped(reason) => {
                        self.emit_goal_plan(session_id, session, false).await;
                        return Err(crate::goal::GoalContinuationStopped(reason).into());
                    }
                }
            }
            let step = host_admission_step(
                &mut bound_digests,
                &mut budget,
                &facts,
                progress.terminal_event,
            );
            tracing::info!(
                ?step,
                bound = bound_digests.len(),
                "unattended host admission"
            );
            match step {
                HostAdmissionStep::BindNewDigest => {
                    let digest = facts
                        .gate_digest
                        .context("host admission bind missing mutation digest")?;
                    session.record_verification_reports([host_verification_report(&digest)]);
                    progress.host_gate_bind_count += 1;
                    self.emit_xai_session_update(
                        session_id,
                        serde_json::json!({
                            "sessionUpdate": "host_gate_bound",
                            "reason": "unverified_mutation",
                            "turn": progress.turns,
                            "effect_digest": digest,
                            "host_gate_bind_count": progress.host_gate_bind_count,
                        }),
                    )
                    .await;
                    prompt = bind_continuation(
                        &digest,
                        facts.last_error.as_deref(),
                        progress.host_gate_bind_count,
                    );
                }
                HostAdmissionStep::SameDigestStillOpen => {
                    let digest = facts.gate_digest.unwrap_or_default();
                    bail!("completion gate still open after host verification for {digest}");
                }
                HostAdmissionStep::GateBindBudgetExhausted => {
                    let digest = facts.gate_digest.unwrap_or_default();
                    bail!(
                        "completion gate bind budget exhausted after {} distinct mutation digests (latest {digest})",
                        crate::unattended::LOOP_POLICY.host_max_gate_binds
                    );
                }
                HostAdmissionStep::NudgeIdleAfterBind => {
                    prompt = IDLE_AFTER_BIND_CONTINUATION.to_string();
                }
                HostAdmissionStep::NudgeBeforeAnyGate => {
                    prompt = BEFORE_ANY_GATE_CONTINUATION.to_string();
                }
                HostAdmissionStep::NudgeUnprovenStop => {
                    prompt = UNPROVEN_STOP_CONTINUATION.to_string();
                }
                HostAdmissionStep::FreshContextReview => {
                    let compacted = tokio::select! {
                        biased;
                        _ = self.wait_for_turn_cancel(session_id.0.as_ref(), generation) => {
                            return Ok(Some(Ok(acp::PromptResponse::new(acp::StopReason::Cancelled))));
                        }
                        _ = tokio::time::sleep(remaining()) => return Err(ExecutionDeadline.into()),
                        result = session.compact_conversation(Some(FRESH_REVIEW_FOCUS)) => result,
                    };
                    if let Err(error) = compacted {
                        tracing::warn!("compact before the fresh reading skipped: {error}");
                    }
                    prompt = first_prompt(task);
                }
                HostAdmissionStep::RetryNonTerminal => {
                    let remembered = facts
                        .last_error
                        .clone()
                        .or_else(|| progress.last_error().map(str::to_owned));
                    if remembered
                        .as_deref()
                        .is_some_and(crate::unattended::result::is_provider_rejection)
                    {
                        bail!(
                            "{}",
                            remembered.unwrap_or_else(|| "provider rejected the request".into())
                        );
                    }
                    let only_generic =
                        |text: &str| crate::unattended::result::is_generic_stream_close(text);
                    let no_concrete = remembered.as_deref().is_none_or(only_generic)
                        && progress.last_error().is_none_or(only_generic);
                    // A joined worker with no concrete failure and no end event
                    // is its own outcome. Retrying it sixteen times only
                    // overwrites the record with the generic stream-closed text.
                    if join_failure.is_none() && no_concrete {
                        progress.mark_worker_exited_without_terminal_event();
                        bail!("Aster Code worker exited without a terminal event");
                    }
                    let detail = join_failure
                        .or(facts.last_error)
                        .unwrap_or_else(|| "stream closed without terminal event".to_string());
                    prompt = non_terminal_continuation(&detail);
                }
                HostAdmissionStep::NonTerminalExhausted => {
                    if let Some(failure) = join_failure.or_else(|| {
                        progress.last_error().and_then(|text| {
                            (!crate::unattended::result::is_generic_stream_close(text))
                                .then(|| text.to_owned())
                        })
                    }) {
                        bail!("{failure}");
                    }
                    progress.stream_closed_without_terminal_event = true;
                    bail!("Aster Code stream ended without a terminal event");
                }
                HostAdmissionStep::Finish => {
                    if !progress.terminal_event {
                        if let Some(failure) = join_failure {
                            bail!("join Aster Code stream: {failure}");
                        }
                        progress.stream_closed_without_terminal_event = true;
                        bail!("Aster Code stream ended without a terminal event");
                    }
                    if let Some(failure) = join_failure {
                        tracing::warn!("worker ended after terminal event: {failure}");
                    }
                    return Ok(None);
                }
            }
        }
    }

    /// One core stream, rendered to the client like a prompt turn and
    /// counted into `progress`. Cancel leaves exactly as `drain_turn` does.
    /// Past `remaining` the core run is cancelled, drained and the run fails
    /// on the execution deadline.
    #[allow(clippy::too_many_arguments)]
    pub(super) async fn unattended_attempt(
        &self,
        session_id: &acp::SessionId,
        session: &AgentSession,
        stream: aster_core::AgentRunStream,
        generation: u64,
        turn_permit: OwnedMutexGuard<()>,
        progress: &mut RunProgress,
        remaining: std::time::Duration,
    ) -> anyhow::Result<Attempt> {
        let mut facts = AttemptFacts::default();
        let run_id = stream.run.as_ref().map(|run| run.id().to_owned());
        let attempt::AttemptCompletion {
            mut state,
            join_failure,
            turn_permit,
            ..
        } = match self
            .drive_attempt(
                session_id,
                session,
                stream,
                generation,
                turn_permit,
                None,
                Some(remaining),
                |event| note_event(progress, &mut facts, event),
            )
            .await
        {
            attempt::AttemptDrive::Ended(completion) => completion,
            attempt::AttemptDrive::Cancelled(response) => {
                return Ok(Attempt::Cancelled(response));
            }
            attempt::AttemptDrive::DeadlineExceeded => return Err(ExecutionDeadline.into()),
        };
        if let Some(run_id) = run_id {
            facts.provider_failure = session.run_provider_failure(&run_id).await;
        }
        if let Some(failure) = &join_failure {
            progress.phase = ExecutionPhase::Joining;
            progress.remember_error(failure);
            facts.failed = true;
        }
        self.publish_attempt_outcome(session_id, &mut state).await;
        Ok(Attempt::Ended {
            turn_permit,
            facts,
            join_failure,
        })
    }
}
