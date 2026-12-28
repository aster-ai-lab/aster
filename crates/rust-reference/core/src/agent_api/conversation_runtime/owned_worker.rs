use super::*;

pub(super) async fn owned_conversation_worker(
    mut captured: OwnedConversationCapture,
    request: OwnedConversationRequest,
    mode: run_admission::ExecutionMode,
    original: Arc<run_admission::OriginalExecutionContext>,
    ready: tokio::sync::oneshot::Sender<Result<OwnedReady>>,
    result: tokio::sync::oneshot::Sender<std::result::Result<AgentResult, BlockingFailure>>,
    events: mpsc::Sender<AgentEvent>,
) {
    use run_admission::OriginalScopeKind as Scope;
    let mut ready = Some(ready);
    let bind_source_generation =
        matches!(&request, OwnedConversationRequest::PreparedRecovery { .. });
    let mut request = request;
    let goal_tick = match &mut request {
        OwnedConversationRequest::Prompt { goal_tick, .. } => goal_tick.take(),
        _ => None,
    };
    let deadline = goal_tick
        .as_deref()
        .map(|(_, source)| source.policy.deadline_unix_ms.get());
    let cancellation = captured.preparation.cancellation.clone();
    let deadline_store = Arc::clone(&captured.finish.run_store);
    let deadline_original = Arc::clone(&original);
    let deadline_events = events.clone();
    let mut execution = Box::pin(async {
        let request_inputs: Result<_> = async {
            let resolved = match request {
                OwnedConversationRequest::Prompt {
                    prompt,
                    attachments,
                    history,
                    command_capable,
                    exact_run_id,
                    ..
                } => (
                    prompt,
                    attachments,
                    history,
                    command_capable,
                    exact_run_id,
                    None,
                    false,
                ),
                OwnedConversationRequest::ExactRecovery {
                    source,
                    target,
                    prompt,
                } => {
                    let checkpoint = owned_load_checkpoint(
                        captured.preparation.checkpoint.store.as_ref(),
                        &captured.preparation.session_id,
                        &source,
                    )
                    .await?
                    .ok_or_else(|| {
                        CodeError::Session(format!("no loop checkpoint found for run '{source}'"))
                    })?;
                    (
                        prompt,
                        Vec::new(),
                        None,
                        false,
                        Some(target),
                        Some(checkpoint),
                        false,
                    )
                }
                OwnedConversationRequest::PreparedRecovery {
                    checkpoint,
                    target,
                    prompt,
                } => (
                    prompt,
                    Vec::new(),
                    None,
                    false,
                    Some(target),
                    Some(*checkpoint),
                    false,
                ),
                OwnedConversationRequest::OrdinaryResume { source } => {
                    let checkpoint = owned_load_checkpoint(
                        captured.preparation.checkpoint.store.as_ref(),
                        &captured.preparation.session_id,
                        &source,
                    )
                    .await?;
                    if checkpoint.is_none() {
                        let thread = crate::fact_control::thread_for_session(
                            &captured.preparation.session_id,
                        );
                        let empty = crate::fact_control::read_workspace_facts(
                            &captured.preparation.workspace,
                            &thread,
                        )
                        .map(|facts| facts.is_empty())
                        .unwrap_or(true);
                        if empty {
                            return Err(CodeError::Session(
                                if captured.preparation.checkpoint.store.is_none() {
                                    "resume_run requires a session_store on this session".to_owned()
                                } else {
                                    format!("no loop checkpoint found for run '{source}'")
                                },
                            ));
                        }
                    }
                    let prompt = checkpoint
                        .as_ref()
                        .and_then(|checkpoint| {
                            checkpoint
                                .messages
                                .iter()
                                .find(|message| message.role == "user")
                        })
                        .map(Message::text)
                        .unwrap_or_default();
                    (prompt, Vec::new(), None, false, None, checkpoint, true)
                }
                OwnedConversationRequest::ResumeInterruptedTurn => {
                    let state = crate::fact_control::inspect_interrupted_turn(
                        &captured.preparation.workspace,
                        &captured.preparation.session_id,
                    )?;
                    if state != crate::fact_control::InterruptedTurnState::Resumable {
                        return Err(CodeError::Session(
                            "no safely resumable interrupted turn".to_owned(),
                        ));
                    }
                    (String::new(), Vec::new(), None, false, None, None, true)
                }
            };
            if let Some(checkpoint) = &resolved.5 {
                captured
                    .preparation
                    .checkpoint
                    .persistence
                    .validate_checkpoint_source(checkpoint)?;
            }
            Ok(resolved)
        }
        .await;
        let (prompt, attachments, history, command_capable, exact, checkpoint, ordinary) =
            match request_inputs {
                Ok(actual) => actual,
                Err(error) => {
                    // Only read-only request resolution occurred; neither scope,
                    // Run, inbox nor committer was constructed on this branch.
                    original.record_scope_not_attempted(Scope::Command)?;
                    original.record_scope_not_attempted(Scope::Fact)?;
                    owned_no_run_finish(&captured, &original).await?;
                    return Err(error);
                }
            };
        if command_capable {
            let is_command = crate::commands::CommandRegistry::is_command(&prompt);
            if is_command {
                let command = captured.preparation.command.take().ok_or_else(|| {
                    CodeError::Session("original command projection missing".into())
                })?;
                original.mark_scope_attempted(Scope::Command)?;
                let (runtime, guard, _) =
                    match super::super::agent_loop_runtime::admit_captured_runtime_projection(
                        command,
                        &captured.preparation.boundary,
                        captured.preparation.cancellation.clone(),
                        &captured.preparation.workspace,
                    )
                    .await
                    {
                        Ok(actual) => actual,
                        Err(failure) => {
                            let (error, actual) = failure.into_original_observation();
                            if let Some((guard, close)) = actual {
                                original.record_scope_returned(Scope::Command, &guard)?;
                                original.record_scope_close(Scope::Command, &close)?;
                            }
                            original.record_scope_not_attempted(Scope::Fact)?;
                            let cleanup = owned_no_run_finish(&captured, &original).await;
                            return Err(combine_original_failure(error, cleanup));
                        }
                    };
                original.record_scope_returned(Scope::Command, &guard)?;
                let prepared =
                    command_runtime::prepare_owned(&captured.commands, &prompt, &runtime, guard)
                        .await;
                let (guard, closed, text) = prepared.into_original_observation();
                original.record_scope_close(Scope::Command, &closed)?;
                drop(guard);
                if let Err(error) = closed {
                    original.record_scope_not_attempted(Scope::Fact)?;
                    let cleanup = owned_no_run_finish(&captured, &original).await;
                    return Err(combine_original_failure(error.into(), cleanup));
                }
                if let Some(text) = text {
                    original.record_scope_not_attempted(Scope::Fact)?;
                    owned_no_run_finish(&captured, &original).await?;
                    if let Some(ready) = ready.take() {
                        let _ = ready.send(Ok(OwnedReady::Command));
                    }
                    let answer = captured
                        .commands
                        .blocking_result(text.clone(), history.as_deref());
                    if mode != run_admission::ExecutionMode::Blocking {
                        command_runtime::send_text_output(&events, text).await;
                    }
                    return Ok(Some(answer));
                }
            } else {
                original.record_scope_not_attempted(Scope::Command)?;
            }
        } else {
            original.record_scope_not_attempted(Scope::Command)?;
        }
        if mode == run_admission::ExecutionMode::Blocking && command_capable {
            if let Some(warning) = &captured.init_warning {
                tracing::warn!(
                    session_id = %captured.preparation.session_id,
                    "Session init warning: {}", warning
                );
            }
        }
        // Debt is read from the original workspace inside the owned worker.
        if mode == run_admission::ExecutionMode::Streaming || ordinary {
            let thread = crate::fact_control::thread_for_session(&captured.preparation.session_id);
            let owed =
                crate::fact_control::read_workspace_facts(&captured.preparation.workspace, &thread)
                    .map(|facts| crate::fact_control::unsettled_mutation_paths(&facts))
                    .unwrap_or_default();
            if let Some(directive) =
                owed_work_directive(&owed, &captured.config.verification_contracts)
            {
                captured
                    .preparation
                    .construction
                    .append_turn_guidance(&directive);
            }
        }
        // Exact reservation precedes capability admission, as in the original
        // ingress. Existing is a passive replay and cannot mint another owner.
        let external = if let Some(id) = exact.as_deref() {
            let reservation = match captured.controls.reserve_run_with_id(id, &prompt).await {
                Ok(actual) => actual,
                Err(error @ CodeError::RunIdentityConflict { .. }) => {
                    original.record_scope_not_attempted(Scope::Fact)?;
                    owned_no_run_finish(&captured, &original).await?;
                    return Err(error);
                }
                Err(error) => return Err(error), // Unknown Created/owner failure remains unproved.
            };
            if reservation.replayed() {
                original.record_scope_not_attempted(Scope::Fact)?;
                let snapshot = reservation.snapshot().clone();
                owned_no_run_finish(&captured, &original).await?;
                if let Some(ready) = ready.take() {
                    let _ = ready.send(Ok(OwnedReady::Replayed(snapshot)));
                }
                return Ok(None);
            }
            let actual = original.created_handle()?;
            if bind_source_generation {
                if let Some(binding) = checkpoint
                    .as_ref()
                    .and_then(|value| value.capability_binding.clone())
                {
                    captured
                        .controls
                        .bind_capability_generation(id, binding)
                        .await?;
                }
            }
            Some(actual)
        } else {
            None
        };
        let event_tx = if mode == run_admission::ExecutionMode::Blocking {
            None
        } else {
            Some(events.clone())
        };
        let mut pinned =
            prepare_owned_fact(captured, Arc::clone(&original), &prompt, external, event_tx)
                .await?;
        if let Some(surface) = pinned.parts.surface.as_mut() {
            surface.goal_tick = goal_tick;
        }
        if let Some(checkpoint) = checkpoint.as_ref() {
            let seeded = seed_resumed_mutation_parts(&pinned.parts, checkpoint).and_then(|()| {
                if ordinary {
                    Ok(())
                } else {
                    seed_exact_recovery_parts(&pinned.parts, &checkpoint.messages)
                }
            });
            if let Err(error) = seeded {
                return Err(
                    fail_owned_prepared(pinned, CodeError::Session(format!("{error:#}"))).await,
                );
            }
        }
        if let Some(ready) = ready.take() {
            let _ = ready.send(Ok(OwnedReady::Fact {
                run: pinned.run.clone(),
                snapshot: pinned.snapshot.clone(),
            }));
        }
        settle_owned_fact(
            pinned,
            OwnedFactExecution {
                prompt,
                attachments,
                history,
                checkpoint,
                ordinary,
                exact,
                mode,
            },
            events,
        )
        .await
    });
    let resolved: Result<_> = tokio::select! {
        biased;
        error = automatic_goal_deadline(deadline) => {
            cancellation.cancel();
            let expired = match &error {
                CodeError::Internal(cause) => cause.chain().any(|cause| matches!(
                    cause.downcast_ref::<crate::goal_control::GoalControlError>(),
                    Some(crate::goal_control::GoalControlError::Refused {
                        refusal: crate::goal_control::GoalRefusal::DeadlineExpired, ..
                    })
                )),
                _ => false,
            };
            if expired {
                if let (Some(deadline), Ok(run)) = (deadline, deadline_original.created_handle()) {
                    // Report expiry without publishing a terminal before real settlement.
                    let notice = AgentEvent::BudgetThresholdHit {
                        resource: "goal_deadline_unix_ms".into(),
                        kind: "hard".into(),
                        consumed: deadline as f64,
                        limit: deadline as f64,
                        message: Some(format!("{error}; cancellation requested; original owner settlement is pending")),
                    };
                    deadline_store.record_event(run.id(), notice.clone()).await;
                    let _ = deadline_events.try_send(notice);
                }
            }
            // Bound deadline teardown so a stalled execution cannot hang past
            // goal_deadline; dropping `execution` lets the guardian finish
            // fenced release cleanly.
            let stopped = match tokio::time::timeout(
                std::time::Duration::from_secs(10),
                execution.as_mut(),
            )
            .await
            {
                Ok(result) => result,
                Err(_) => {
                    // Authorize fenced release before dropping `execution` so
                    // the guardian does not park permanently in `RetainedUnproved`.
                    deadline_original.request_fenced_release();
                    Err(CodeError::Internal(anyhow::anyhow!(
                        "original worker did not settle within 10s after goal deadline"
                    )))
                }
            };
            if let Ok(run) = deadline_original.created_handle() {
                let event = AgentEvent::Error {
                    message: error.to_string(),
                };
                deadline_store.record_event(run.id(), event.clone()).await;
                let _ = deadline_events.try_send(event);
            }
            Err(match stopped {
                Ok(_) => error,
                Err(stopped) => CodeError::Internal(
                    anyhow::Error::new(error).context(format!("stopped Run: {stopped}")),
                ),
            })
        }
        resolved = execution.as_mut() => resolved,
    };
    drop(execution);
    match resolved {
        Ok(Some(answer)) => {
            let _ = result.send(Ok(answer));
        }
        Ok(None) => {}
        Err(error) => {
            if let Some(ready) = ready.take() {
                let _ = ready.send(Err(error));
            } else {
                let _ = result.send(Err(BlockingFailure {
                    error,
                    cleanup_complete: deadline_original.worker_cleanup_complete(),
                }));
            }
        }
    }
}

async fn automatic_goal_deadline(deadline: Option<u64>) -> CodeError {
    let Some(deadline) = deadline else {
        return std::future::pending().await;
    };
    let now = match super::super::goal_facade::host_clock_unix_ms() {
        Ok(now) => now,
        Err(error) => return error,
    };
    tokio::time::sleep(std::time::Duration::from_millis(
        deadline.saturating_sub(now),
    ))
    .await;
    CodeError::Internal(
        crate::goal_control::GoalControlError::Refused {
            refusal: crate::goal_control::GoalRefusal::DeadlineExpired,
            reason: "automatic continuation deadline has expired",
        }
        .into(),
    )
}

pub(super) struct OwnedFactExecution {
    pub(super) prompt: String,
    pub(super) attachments: Vec<Attachment>,
    pub(super) history: Option<Vec<Message>>,
    pub(super) checkpoint: Option<LoopCheckpoint>,
    pub(super) ordinary: bool,
    pub(super) exact: Option<String>,
    pub(super) mode: run_admission::ExecutionMode,
}

pub(super) async fn settle_owned_fact(
    mut pinned: OwnedPinnedFact,
    execution: OwnedFactExecution,
    events: mpsc::Sender<AgentEvent>,
) -> Result<Option<AgentResult>> {
    struct AskUserRunGuard(String);
    impl Drop for AskUserRunGuard {
        fn drop(&mut self) {
            crate::ask_user::release_run(&self.0);
        }
    }
    let _ask_user_run_guard = AskUserRunGuard(pinned.run.id().to_owned());
    let original = Arc::clone(&pinned.original);
    let host_cancellation = pinned
        .parts
        .surface
        .as_ref()
        .map(|surface| surface.cancel.clone());
    let OwnedFactExecution {
        prompt,
        attachments,
        history,
        mut checkpoint,
        ordinary,
        exact,
        mode,
    } = execution;
    let mut current_goal = None;
    let prior_mutation_digest = pinned
        .parts
        .surface
        .as_ref()
        .filter(|_| {
            mode == run_admission::ExecutionMode::Streaming
                && !ordinary
                && exact.is_none()
                && checkpoint.is_none()
        })
        .and_then(|surface| {
            let ledger = surface
                .ledger
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            (!ledger.is_empty()).then(|| ledger.digest().to_owned())
        });
    let settled = async {
        let fact = pinned.parts.open()?;
        current_goal = fact.current_goal().cloned();
        if let Some(checkpoint) = checkpoint.as_ref() {
            if let Some(surface) = &pinned.parts.surface {
                surface
                    .agent
                    .fact_restore_read_only_synthesis(&checkpoint.convergence);
            }
        }
        if ordinary {
            if let Some(checkpoint) = checkpoint.as_ref() {
                let mut seed = checkpoint.messages.clone();
                if seed
                    .last()
                    .is_some_and(|message| message.role == "assistant")
                {
                    seed.pop();
                }
                fact.seed_recovery_history(&seed, &prompt)?;
                fact.resume().await
            } else {
                let settled = fact.resume().await?;
                settle_confirmations(&fact, settled, &pinned.parts).await
            }
        } else if checkpoint.is_some() {
            fact.resume().await
        } else {
            if let Some(history) = history.as_deref() {
                fact.seed_history(history)?;
            }
            prepare_pre_analysis(&pinned.parts, &prompt, fact.current_goal()).await?;
            let settled = fact
                .user_text_with_attachments(&prompt, &attachments)
                .await?;
            settle_confirmations(&fact, settled, &pinned.parts).await
        }
    }
    .await;
    let mut usage = pinned.parts.usage();
    let messages = pinned.parts.transcript();
    if ordinary {
        if let Some(checkpoint) = checkpoint.as_ref() {
            usage.prompt_tokens = usage
                .prompt_tokens
                .saturating_add(checkpoint.total_usage.prompt_tokens);
            usage.completion_tokens = usage
                .completion_tokens
                .saturating_add(checkpoint.total_usage.completion_tokens);
            usage.total_tokens = usage
                .total_tokens
                .saturating_add(checkpoint.total_usage.total_tokens);
        }
    }
    let mut mapped = match settled.as_ref() {
        Ok(settled) => {
            if let Some(schema_error) = settled.view.schema_error.as_deref() {
                Err(anyhow::anyhow!(
                    "fact_log_schema_error: {schema_error}; run /recover to inspect the workspace in a fresh session"
                ))
            } else {
                Ok(agent_result(settled, messages, usage))
            }
        }
        Err(error) => Err(match error.downcast_ref::<CodeError>() {
            Some(CodeError::Internal(inner)) => anyhow::anyhow!("{inner:#}"),
            _ => anyhow::anyhow!("{error:#}"),
        }),
    };
    if ordinary {
        if let (Ok(result), Some(checkpoint)) = (&mut mapped, checkpoint.take()) {
            result.tool_calls_count = result
                .tool_calls_count
                .saturating_add(checkpoint.tool_calls_count);
        }
    }
    // Capture turn-local evidence before terminal Steer adds another user fact.
    if let Ok(result) = &mut mapped {
        result.forced_stop = captured_forced_stop(&pinned.parts);
    }
    let mut accepted_step = None;
    let mut goal_attestation: Option<(Vec<crate::verification::VerificationReport>, bool)> = None;
    let mut goal_feedback = None;
    if let (Some(surface), Some(goal), Ok(result)) =
        (&pinned.parts.surface, &current_goal, &mut mapped)
    {
        let ledger = surface
            .ledger
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .clone();
        let mut fresh = Vec::new();
        surface.agent.merge_completion_attestor(&ledger, &mut fresh);
        let mut judged = false;
        match crate::fact_control::assess_goal_step(surface, goal, result, fresh.first()).await {
            Ok((prepared, usage, feedback, step_judged)) => {
                accepted_step = prepared;
                goal_feedback = feedback;
                judged = step_judged;
                result.usage.accumulate(&usage);
            }
            Err(error) => mapped = Err(error),
        }
        goal_attestation = Some((fresh, judged));
    }
    mapped = settle_owned_capability_run(&pinned, mapped).await;
    pinned.parts.retire_fact_host_events();
    pinned.parts.retire_checkpoint_senders();
    // A late checkpoint cannot overwrite the terminal retained input/history.
    let committer = observe_owned_committer(&original).await;
    if let Err(error) = committer {
        mapped = combine_retention_failure(mapped, "checkpoint committer", error);
    } else if let Some(surface) = &pinned.parts.surface {
        if let Err(error) = crate::fact_control::settle_terminal_run_controls(surface).await {
            mapped = combine_retention_failure(mapped, "terminal input retention", error);
        }
        match crate::fact_control::retained_transcript(surface) {
            Ok(messages) => {
                if let Ok(result) = &mut mapped {
                    result.messages = messages;
                }
            }
            Err(error) => {
                mapped = combine_retention_failure(mapped, "terminal transcript", error);
            }
        }
    }
    original.seal_original_controls().await?;
    mapped = mapped.and_then(|result| {
        // Any non-goal turn that produced a reply without changing the mutation
        // ledger digest (whether 0 tools or read-only inspection tools ran)
        // must not fail as a fresh workspace mutation gate error.
        let no_new_mutation_reply = current_goal.is_none()
            && result.forced_stop.is_none()
            && !result.text.trim().is_empty();
        let goal_gate =
            goal_attestation
                .as_ref()
                .map(|(reports, judged)| turn_outcome::GoalGateContext {
                    attestation: reports.as_slice(),
                    judged: *judged,
                });
        let outcome = gate_result(&pinned.parts, result, goal_gate);
        match (outcome, prior_mutation_digest.as_deref()) {
            (Err(error), Some(digest)) if no_new_mutation_reply => {
                match error.downcast::<crate::harness_loop::UnverifiedMutation>() {
                    Ok(unverified) if unverified.digest == digest => {
                        Err(crate::harness_loop::PriorVerificationPending(unverified).into())
                    }
                    Ok(unverified) => Err(unverified.into()),
                    Err(error) => Err(error),
                }
            }
            (outcome, _) => outcome,
        }
    });
    if mapped.is_ok() {
        if let (Some(surface), Some(prepared)) = (&pinned.parts.surface, accepted_step) {
            if let Err(error) = crate::fact_control::commit_goal_step(
                surface,
                prepared,
                &original.model_call_port(),
            ) {
                mapped = Err(error);
            }
        }
    }
    if let (Some(surface), Some(goal)) = (&pinned.parts.surface, &current_goal) {
        let usage = mapped.as_ref().ok().map(|result| result.usage.clone());
        if let Err(error) = crate::fact_control::settle_goal_slice(
            surface,
            goal,
            usage,
            goal_feedback,
            &original.model_call_port(),
        ) {
            mapped = combine_retention_failure(mapped, "goal slice settlement", error);
        }
    }
    let update_history = history.is_none() && !ordinary && exact.is_none();
    // Keep each original route's memory/End/committer ordering.
    let admitted = if ordinary {
        None
    } else {
        admit_settled_memory(&pinned.parts, &prompt, &mapped)
    };
    // The completed fact can no longer open another main model facade. Drop
    // its strong host senders before telemetry or a retained memory tail can
    // clone the original agent; the passive channel identity remains bound.
    pinned.parts.retire_fact_host_events();
    let publication = if mode == run_admission::ExecutionMode::Blocking && !ordinary {
        if let Some(ticket) = admitted {
            extract_admitted_memory(&pinned.parts, &prompt, &mapped, ticket, false).await;
        }
        let publication = pinned
            .finish
            .publish_owned(&original, &mapped, update_history)
            .await?;
        drop(pinned.parts);
        publication
    } else if mode == run_admission::ExecutionMode::Streaming {
        let streamed = pinned.parts.surface.as_ref().is_some_and(|surface| {
            surface
                .streamed_text
                .load(std::sync::atomic::Ordering::Relaxed)
        });
        if let Some(surface) = &mut pinned.parts.surface {
            surface.events.take();
            surface.checkpoint.take();
        }
        let publication = pinned
            .finish
            .publish_owned(&original, &mapped, update_history)
            .await?;
        let telemetry =
            emit_memory_telemetry(&events, &pinned.parts, host_cancellation.as_ref()).await;
        spawn_recalled_memory_usage(&pinned.parts, telemetry, &mapped);
        emit_gated(
            &events,
            &settled,
            &mapped,
            streamed,
            publication,
            pinned.run.id(),
            host_cancellation.as_ref(),
            Some(&pinned.finish),
        )
        .await;
        drop(events);
        let parts = pinned.parts;
        tokio::spawn(async move {
            if let Some(ticket) = admitted {
                extract_admitted_memory(&parts, &prompt, &mapped, ticket, true).await;
            }
        });
        pinned.cleanup.finish_owned(&original).await?;
        return Ok(None);
    } else {
        let publication = pinned
            .finish
            .publish_owned(&original, &mapped, false)
            .await?;
        if mode != run_admission::ExecutionMode::Blocking {
            let streamed = pinned.parts.surface.as_ref().is_some_and(|surface| {
                surface
                    .streamed_text
                    .load(std::sync::atomic::Ordering::Relaxed)
            });
            emit_gated(
                &events,
                &settled,
                &mapped,
                streamed,
                publication,
                pinned.run.id(),
                host_cancellation.as_ref(),
                Some(&pinned.finish),
            )
            .await;
        }
        drop(events);
        if let Some(surface) = &mut pinned.parts.surface {
            surface.events.take();
        }
        if let Some(ticket) = admitted {
            if current_goal.is_some() {
                // Goal slices execute back-to-back in a multi-slice loop. The ticket is
                // already registered on `AgentMemory` so `session.close()` drains it
                // cleanly, keeping slow LLM memory extraction off the inter-slice path.
                let response_text = mapped.as_ref().ok().map(|result| result.text.clone());
                let parts = pinned.parts;
                tokio::spawn(async move {
                    if let Some(response_text) = response_text {
                        extract_admitted_memory_text(&parts, &prompt, &response_text, ticket, true)
                            .await;
                    }
                });
            } else {
                extract_admitted_memory(&pinned.parts, &prompt, &mapped, ticket, true).await;
                drop(pinned.parts);
            }
        } else {
            drop(pinned.parts);
        }
        publication
    };
    if let Err(cleanup) = pinned.cleanup.finish_owned(&original).await {
        return Err(match mapped {
            Ok(_) => cleanup,
            Err(primary) => CodeError::Session(format!(
                "{primary:#}; original cleanup remains unproved: {cleanup}"
            )),
        });
    }
    if publication == run_admission::OriginalPublicationKind::Cancelled {
        return Err(CodeError::run_cancelled(pinned.run.id().to_owned()));
    }
    let mut answer = mapped.map_err(|error| CodeError::Session(format!("{error:#}")))?;
    if update_history {
        strip_attachment_annotation(&mut answer.messages);
    }
    Ok(Some(answer))
}
