use super::*;

pub(super) async fn prepare_pre_analysis(
    parts: &FactSession,
    prompt: &str,
    current_goal: Option<&crate::goal_control::DurableGoalDefinitionV1>,
) -> anyhow::Result<()> {
    let Some(surface) = &parts.surface else {
        return Ok(());
    };
    // `Auto` plans only when pre-analysis returns `requires_planning`. `Disabled`
    // skips plan execution, but an interactive synthesis policy still needs the
    // structured intent to avoid classifying coding work from tool names.
    surface
        .agent
        .fact_publish_plan(
            prompt,
            &surface.session_id,
            &surface.events,
            &surface.cancel,
            (surface.run_store.as_deref(), surface.run_id.as_deref()),
            current_goal,
        )
        .await
        .map_err(pre_analysis_error)
}

pub(super) fn pre_analysis_error(error: anyhow::Error) -> anyhow::Error {
    if let Some(message) = crate::llm::non_retryable_llm_error_message(&error) {
        anyhow::anyhow!(message.to_string())
    } else {
        error
    }
}

pub(super) async fn settle_confirmations(
    run: &crate::fact_control::FactRun,
    settled: aster_effect::Settlement<aster_effect::CodingView>,
    parts: &FactSession,
) -> anyhow::Result<aster_effect::Settlement<aster_effect::CodingView>> {
    match &parts.surface {
        Some(surface) => settle_host_input(run, settled, surface).await,
        None => Ok(settled),
    }
}

/// Answer pending confirmations and questions until the run leaves both phases.
pub(crate) async fn settle_host_input(
    run: &crate::fact_control::FactRun,
    mut settled: aster_effect::Settlement<aster_effect::CodingView>,
    surface: &crate::fact_control::SessionSurface,
) -> anyhow::Result<aster_effect::Settlement<aster_effect::CodingView>> {
    loop {
        if settled.view.phase == aster_effect::CodingPhase::Confirm {
            let Some(pending) = settled.view.pending_confirmation.clone() else {
                break;
            };
            let response = await_host_confirmation(surface, &pending).await;
            if surface.cancel.is_cancelled() {
                let _ = run.confirm(&pending.tool_call_id, false).await;
                break;
            }
            settled = run
                .confirm(&pending.tool_call_id, response.approved)
                .await?;
            if !response.approved {
                emit_interactive_host_event(
                    surface,
                    AgentEvent::PermissionDenied {
                        tool_id: pending.tool_call_id,
                        tool_name: pending.name,
                        args: pending.args,
                        reason: response.reason.unwrap_or_else(|| {
                            "Tool execution was rejected by the host confirmation.".into()
                        }),
                    },
                )
                .await;
            }
            continue;
        }
        if settled.view.phase != aster_effect::CodingPhase::Question {
            break;
        }
        let Some(pending) = settled.view.pending_question.clone() else {
            break;
        };
        if surface.events.is_none() {
            let _ = crate::ask_user::cancel(&pending.question_id);
            break;
        }
        if !emit_interactive_host_event(
            surface,
            crate::agent::AgentEvent::UserQuestion {
                question_id: pending.question_id.clone(),
                question: pending.question.clone(),
                options: pending.options.clone(),
                allow_free_text: pending.allow_free_text,
                form: None,
            },
        )
        .await
        {
            let _ = crate::ask_user::cancel(&pending.question_id);
            break;
        }
        let Some(text) =
            crate::ask_user::wait_for_answer(&pending.question_id, &surface.cancel).await
        else {
            break;
        };
        let output = serde_json::json!({
            "schema": crate::ask_user::USER_ANSWER_SCHEMA,
            "question_id": pending.question_id,
            "status": "answered",
            "answer": text,
            "permission_grant": false,
            "wrote_files": false,
        })
        .to_string();
        emit_interactive_host_event(
            surface,
            crate::agent::AgentEvent::ToolEnd {
                id: pending.question_id.clone(),
                name: "ask_user".into(),
                args: Some(serde_json::json!({
                    "question": pending.question,
                    "options": pending.options,
                    "allow_free_text": pending.allow_free_text,
                })),
                output: output.clone(),
                exit_code: 0,
                metadata: Some(serde_json::json!({
                    "permission_grant": false,
                    "wrote_files": false,
                })),
                error_kind: None,
            },
        )
        .await;
        settled = run.answer(&output).await?;
    }
    Ok(settled)
}

async fn await_host_confirmation(
    surface: &crate::fact_control::SessionSurface,
    pending: &aster_effect::PendingConfirmation,
) -> crate::hitl::ConfirmationResponse {
    let Some(manager) = &surface.confirmation else {
        return crate::hitl::ConfirmationResponse {
            approved: false,
            reason: Some("No interactive confirmation authority is available.".into()),
        };
    };
    let mut requested = false;
    let mut announced = false;
    let response = {
        let protocol = async {
            requested = true;
            let receiver = manager
                .request_confirmation(&pending.tool_call_id, &pending.name, &pending.args)
                .await;
            let delivered = emit_interactive_host_event(
                surface,
                AgentEvent::ConfirmationRequired {
                    tool_id: pending.tool_call_id.clone(),
                    tool_name: pending.name.clone(),
                    args: pending.args.clone(),
                    timeout_ms: 0,
                },
            )
            .await;
            if surface.events.is_some() && !delivered {
                return None;
            }
            announced = delivered;
            Some(receiver.await)
        };
        let deadline =
            tokio::time::Instant::now() + crate::ask_user::DEFAULT_INTERACTIVE_WAIT_TIMEOUT;
        tokio::select! {
            biased;
            _ = surface.cancel.cancelled() => None,
            _ = tokio::time::sleep_until(deadline) => None,
            response = protocol => response,
        }
    };
    let reason = Some(
        if surface.cancel.is_cancelled() {
            "Confirmation cancelled"
        } else {
            "Confirmation timed out"
        }
        .to_string(),
    );
    match response {
        Some(response) => {
            let response = response.unwrap_or(crate::hitl::ConfirmationResponse {
                approved: false,
                reason: reason.clone(),
            });
            emit_interactive_host_event(
                surface,
                AgentEvent::ConfirmationReceived {
                    tool_id: pending.tool_call_id.clone(),
                    approved: response.approved,
                    reason: response.reason.clone(),
                },
            )
            .await;
            response
        }
        None => {
            let cleanup = if requested {
                crate::tool_confirmation::cancel_confirmation(
                    manager.as_ref(),
                    &pending.tool_call_id,
                )
                .await
            } else {
                Some(false)
            };
            if cleanup.is_none() {
                emit_interactive_host_event(
                    surface,
                    crate::tool_confirmation::cancellation_unresolved_event(&pending.tool_call_id),
                )
                .await;
            } else if announced {
                emit_interactive_host_event(
                    surface,
                    AgentEvent::ConfirmationReceived {
                        tool_id: pending.tool_call_id.clone(),
                        approved: false,
                        reason: reason.clone(),
                    },
                )
                .await;
            }
            crate::hitl::ConfirmationResponse {
                approved: false,
                reason,
            }
        }
    }
}

#[cfg(test)]
pub(super) fn seed_exact_recovery(pinned: &PinnedFact, history: &[Message]) -> anyhow::Result<()> {
    seed_exact_recovery_parts(&pinned.parts, history)
}

pub(super) fn seed_exact_recovery_parts(
    parts: &FactSession,
    history: &[Message],
) -> anyhow::Result<()> {
    let run = parts.open()?;
    let mut seed = history.to_vec();
    if seed
        .last()
        .is_some_and(|message| message.role == "assistant")
    {
        seed.pop();
    }
    let prompt = history
        .iter()
        .rev()
        .find(|message| message.role == "user")
        .map(Message::text)
        .unwrap_or_default();
    run.seed_recovery_history(&seed, &prompt)?;
    Ok(())
}

pub(super) fn exact_recovery_prompt(checkpoint_identity: &str) -> String {
    format!("<resume exact checkpoint={checkpoint_identity}>")
}

pub(super) fn ensure_distinct_recovery_target(
    source_run_id: &str,
    target_run_id: &str,
) -> Result<()> {
    if source_run_id == target_run_id {
        return Err(CodeError::RunIdentityConflict {
            run_id: target_run_id.to_string(),
        });
    }
    Ok(())
}

#[cfg(test)]
pub(super) fn drain_detached_events(
    events: mpsc::Receiver<AgentEvent>,
    worker: JoinHandle<()>,
) -> JoinHandle<()> {
    drain_detached_events_with_confirmation(events, worker, None)
}

pub(super) fn drain_detached_events_with_confirmation(
    mut events: mpsc::Receiver<AgentEvent>,
    worker: JoinHandle<()>,
    confirmation_manager: Option<Arc<dyn crate::hitl::ConfirmationProvider>>,
) -> JoinHandle<()> {
    tokio::spawn(async move {
        while let Some(event) = events.recv().await {
            match event {
                AgentEvent::UserQuestion { question_id, .. } => {
                    // No interactive UI is attached to a detached event drain; fail
                    // fast instead of parking the run until the safety timeout.
                    let _ = crate::ask_user::cancel(&question_id);
                }
                AgentEvent::ConfirmationRequired { tool_id, .. } => {
                    if let Some(manager) = &confirmation_manager {
                        let _ = manager
                            .confirm(
                                &tool_id,
                                false,
                                Some("No interactive host attached to detached run".into()),
                            )
                            .await;
                    }
                }
                _ => {}
            }
        }
        let _ = worker.await;
    })
}

pub(crate) async fn exact_run_replay(
    session: &AgentSession,
    run_id: &str,
    prompt: &str,
) -> Result<Option<AgentRunSpawn>> {
    let Some(snapshot) = session.run_snapshot(run_id).await else {
        return Ok(None);
    };
    if snapshot.session_id != session.session_id || snapshot.prompt != prompt {
        return Err(CodeError::RunIdentityConflict {
            run_id: run_id.to_string(),
        });
    }
    Ok(Some(AgentRunSpawn::Replayed { snapshot }))
}
