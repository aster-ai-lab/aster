//! Running one prompt turn: streaming core events, draining, and settling.

use super::*;

impl AsterCodeAgent {
    pub(super) fn prompt_content(
        prompt: &[acp::ContentBlock],
    ) -> acp::Result<(String, Vec<aster_core::Attachment>)> {
        use aster_core::llm::MAX_ATTACHMENT_BYTES;
        use base64::Engine as _;

        let unsupported = |kind: &str| {
            acp::Error::invalid_params().data(format!(
                "unsupported prompt content block `{kind}`; this agent accepts text and images and did not send the request to the model"
            ))
        };
        let mut text = Vec::new();
        let mut attachments = Vec::new();
        for block in prompt {
            match block {
                acp::ContentBlock::Text(content) => {
                    if content
                        .meta
                        .as_ref()
                        .is_some_and(|meta| meta.contains_key("bash_command"))
                    {
                        return Err(acp::Error::invalid_params()
                            .data("Direct shell commands are unavailable with the Code backend."));
                    }
                    text.push(content.text.as_str());
                }
                acp::ContentBlock::Image(content) => {
                    if !matches!(
                        content.mime_type.as_str(),
                        "image/png" | "image/jpeg" | "image/gif" | "image/webp"
                    ) {
                        return Err(acp::Error::invalid_params()
                            .data("image MIME type must be PNG, JPEG, GIF or WebP"));
                    }
                    if content.data.len() > MAX_ATTACHMENT_BYTES.div_ceil(3) * 4 {
                        return Err(acp::Error::invalid_params()
                            .data("image exceeds the 16 MiB attachment limit"));
                    }
                    let data = base64::engine::general_purpose::STANDARD
                        .decode(&content.data)
                        .map_err(|_| {
                            acp::Error::invalid_params().data("image data must be valid base64")
                        })?;
                    if data.is_empty() || data.len() > MAX_ATTACHMENT_BYTES {
                        return Err(acp::Error::invalid_params()
                            .data("image must contain 1 byte to 16 MiB of data"));
                    }
                    attachments.push(aster_core::Attachment::new(data, content.mime_type.clone()));
                }
                acp::ContentBlock::Audio(_) => return Err(unsupported("audio")),
                acp::ContentBlock::Resource(_) => return Err(unsupported("resource")),
                acp::ContentBlock::ResourceLink(_) => return Err(unsupported("resource_link")),
                _ => return Err(unsupported("unknown")),
            }
        }
        Ok((text.join("\n"), attachments))
    }

    pub(super) async fn handle_event(
        &self,
        session_id: &acp::SessionId,
        session: &AgentSession,
        state: &mut TurnState,
        event: AgentEvent,
    ) {
        let observation = state
            .observer
            .as_mut()
            .and_then(|observer| observer.event(&event));
        self.emit_run_observation(observation).await;
        match event {
            AgentEvent::TurnStart { turn } => {
                if state.active_turn == Some(turn) {
                    // Repeated TurnStart with the same turn number marks an
                    // in-place retry of an interrupted model stream. Roll back
                    // provisional output from the failed attempt and notify
                    // the client in stream order before replacement deltas arrive.
                    state.turn_retry_attempt = state.turn_retry_attempt.saturating_add(1);
                    let response_started = state.delta_text.len() > state.turn_delta_start;
                    state.delta_text.truncate(state.turn_delta_start);
                    state.saw_text = state.turn_saw_text_start;
                    const DEFAULT_STREAM_RETRY_ATTEMPTS: u32 = 5;
                    let mut update =
                        super::emit::provider_retry_update(aster_core::llm::RetryNotice {
                            attempt: state.turn_retry_attempt,
                            max_attempts: state
                                .turn_retry_attempt
                                .max(DEFAULT_STREAM_RETRY_ATTEMPTS),
                            reason: if response_started {
                                "Response stream ended early; retrying"
                            } else {
                                "Retrying request"
                            }
                            .into(),
                        });
                    update["responseStarted"] = response_started.into();
                    self.emit_xai_session_update(session_id, update).await;
                } else {
                    state.active_turn = Some(turn);
                    state.turn_retry_attempt = 0;
                    state.turn_delta_start = state.delta_text.len();
                    state.turn_saw_text_start = state.saw_text;
                }
            }
            AgentEvent::TextDelta { text } => {
                if !text.is_empty() {
                    state.saw_text = true;
                }
                state.delta_text.push_str(&text);
                self.emit_text(session_id, text, true).await;
            }
            AgentEvent::ReasoningDelta { text } => {
                self.emit_thought(session_id, text).await;
            }
            AgentEvent::ToolStart { .. } => {
                // Streaming and the fact runner both announce a call before its
                // arguments exist. Painting that announcement opens a second
                // Run row for one execution, and it also paints a twin that
                // the same-response collapse never runs.
            }
            AgentEvent::ToolExecutionStart {
                id,
                name,
                args: tool_args,
            } => {
                state.pending_tools.insert(id.clone());
                if is_spawn_parent_tool(&name) {
                    state.open_spawn_tool_id = Some(id.clone());
                }
                match note_tool_row(&mut state.painted_tools, &id) {
                    ToolRowPaint::Open => {
                        self.emit_tool_call(session_id, &id, &name, Some(&tool_args))
                            .await;
                    }
                    ToolRowPaint::Update => {
                        self.emit_tool_call_started(session_id, &id, &name, &tool_args)
                            .await;
                    }
                }
            }
            AgentEvent::ToolOutputDelta { id, name, delta } => {
                self.emit_tool_call_output_delta(session_id, &id, &name, delta)
                    .await;
            }
            AgentEvent::ToolEnd {
                id,
                name,
                args: tool_args,
                output,
                exit_code,
                metadata,
                ..
            } => {
                let same_response_duplicate = metadata
                    .as_ref()
                    .and_then(|value| value.get("guard"))
                    .and_then(|value| value.as_str())
                    == Some("same_response_duplicate");
                if state.painted_tools.contains(&id) || !same_response_duplicate {
                    if state.painted_tools.insert(id.clone()) {
                        self.emit_tool_call(session_id, &id, &name, tool_args.as_ref())
                            .await;
                    }
                    self.emit_tool_call_completed(
                        session_id,
                        &id,
                        &name,
                        tool_args.as_ref(),
                        &output,
                        exit_code,
                        metadata.as_ref(),
                    )
                    .await;
                }
                state.pending_tools.remove(&id);
                if state.open_spawn_tool_id.as_deref() == Some(id.as_str()) {
                    state.open_spawn_tool_id = None;
                }
            }
            AgentEvent::ConfirmationRequired {
                tool_id,
                tool_name,
                args: tool_args,
                ..
            } => {
                // Yolo still parks bash, then auto-approves. That announcement
                // is the same id as ToolExecutionStart. Record it here or the
                // pager opens a second Run row for one fact.
                match note_tool_row(&mut state.painted_tools, &tool_id) {
                    ToolRowPaint::Open => {
                        self.emit_tool_call(session_id, &tool_id, &tool_name, Some(&tool_args))
                            .await;
                    }
                    ToolRowPaint::Update => {
                        self.emit_tool_call_started(session_id, &tool_id, &tool_name, &tool_args)
                            .await;
                    }
                }
                let answer = self
                    .request_tool_permission(
                        session_id,
                        &tool_id,
                        &tool_name,
                        &tool_args,
                        session.workspace(),
                    )
                    .await;
                let approved = answer == permission_ask::ToolPermissionAnswer::Approved;
                let reason = if answer == permission_ask::ToolPermissionAnswer::TimedOut {
                    let timeout = self.session_confirmation_timeout(session_id).await;
                    match timeout.timeout_secs() {
                        Some(secs) => Some(format!(
                            "permission request timed out after {} without an answer",
                            permission_ask::format_timeout_duration(secs)
                        )),
                        None => Some(answer.as_str().into()),
                    }
                } else {
                    Some(answer.as_str().into())
                };
                if let Err(error) = session.confirm_tool_use(&tool_id, approved, reason).await {
                    self.emit_text(
                        session_id,
                        &format!("confirm {tool_name} failed: {error}\n"),
                        false,
                    )
                    .await;
                }
            }
            AgentEvent::TaskUpdated { tasks, .. } => {
                self.emit_plan(session_id, &tasks, &mut state.last_emitted_plan)
                    .await;
            }
            AgentEvent::ScopeTreeUpdated { snapshot, .. } => {
                self.emit_scope_tree_update(session_id, &snapshot).await;
            }
            AgentEvent::PlanningEnd { plan, .. } => {
                self.emit_plan(session_id, &plan.steps, &mut state.last_emitted_plan)
                    .await;
            }
            AgentEvent::SubagentStart {
                task_id,
                session_id: child_session_id,
                parent_session_id,
                agent,
                description,
                started_ms,
            } => {
                state
                    .subagent_started_ms
                    .insert(task_id.clone(), started_ms);
                let tool_call_id = state.open_spawn_tool_id.clone();
                if let Some(parent) = tool_call_id.clone() {
                    state.subagent_parent_tool.insert(task_id.clone(), parent);
                }
                self.emit_subagent_start(
                    session_id,
                    &task_id,
                    &child_session_id,
                    &parent_session_id,
                    &agent,
                    &description,
                    started_ms,
                    tool_call_id.as_deref(),
                )
                .await;
            }
            AgentEvent::SubagentProgress {
                task_id,
                session_id: child_session_id,
                status,
                metadata,
            } => {
                let started_ms = state
                    .subagent_started_ms
                    .get(&task_id)
                    .copied()
                    .unwrap_or(0);
                let tool_call_id = state.subagent_parent_tool.get(&task_id).cloned();
                let progress = state.child_progress.entry(task_id.clone()).or_default();
                note_child_progress(progress, &status, &metadata);
                self.emit_subagent_progress(
                    session_id,
                    &task_id,
                    &child_session_id,
                    session.context_window_tokens() as u64,
                    &metadata,
                    started_ms,
                    progress,
                    tool_call_id.as_deref(),
                )
                .await;
            }
            AgentEvent::SubagentEnd {
                task_id,
                session_id: child_id,
                success,
                output,
                finished_ms,
                ..
            } => {
                let update = super::emit::observed_subagent_end(
                    session,
                    state,
                    &task_id,
                    &child_id,
                    success,
                    &output,
                    finished_ms,
                )
                .await;
                self.emit_xai_session_update(session_id, update).await;
                state.subagent_started_ms.remove(&task_id);
                state.child_progress.remove(&task_id);
                state.subagent_parent_tool.remove(&task_id);
            }
            AgentEvent::TurnEnd { usage, .. } => {
                state.active_turn = None;
                state.turn_retry_attempt = 0;
                state.model_calls = state.model_calls.saturating_add(1);
                state.last_turn_usage = Some(usage);
            }
            AgentEvent::End {
                text,
                usage,
                verification_summary,
                completion_terminal,
                forced_stop,
                meta,
                ..
            } => {
                let final_turn_usage = state
                    .last_turn_usage
                    .take()
                    .unwrap_or_else(|| usage.clone());
                let mut info = model_info_payload(&usage, &final_turn_usage, meta.as_ref());
                info["sessionTotalTokens"] = serde_json::json!(session.recorded_usage_tokens().2);
                self.emit_xai_session_update(session_id, info).await;
                state.end_usage = Some(usage);
                state.end_outcome = Some(turn_outcome_payload(
                    &completion_terminal,
                    &verification_summary,
                    forced_stop.as_ref(),
                ));
                state.stop_reason = forced_stop.map(|reason| match reason {
                    aster_core::harness_loop::ForcedStop::ResponseTruncated => {
                        acp::StopReason::MaxTokens
                    }
                    aster_core::harness_loop::ForcedStop::ToolBudget
                    | aster_core::harness_loop::ForcedStop::ReadOnlyEvidence => {
                        acp::StopReason::MaxTurnRequests
                    }
                });
                // Clone only when the host still needs a streamed copy; otherwise move.
                if should_emit_end_text(state.saw_text, &text) {
                    state.end_text = Some(text.clone());
                    self.emit_text(session_id, text, false).await;
                } else {
                    state.end_text = Some(text);
                }
            }
            AgentEvent::Error { message } => {
                state.turn_failure = Some(message);
            }
            AgentEvent::RunCloseBlocked { message } => {
                state.turn_failure = Some(message);
                state.run_close_blocked = true;
            }
            AgentEvent::PriorVerificationPending { message } => {
                state.turn_failure = Some(message);
                state.prior_verification_pending = true;
            }
            AgentEvent::ToolEffectUnresolved { error } => {
                state.turn_failure = Some(error.to_string());
                state.reconciliation = Some(error);
            }
            AgentEvent::FactStoreUnavailable { message } => {
                state.turn_failure = Some(message.clone());
                state.fact_store_unavailable = Some(message.clone());
                state.end_outcome = Some(fact_store_unavailable_outcome_payload(&message));
            }
            AgentEvent::FactLogByteLimit { message } => {
                state.turn_failure = Some(message);
            }
            AgentEvent::ModelUsageBound { snapshot } => {
                let used = snapshot.reported_prompt_tokens as u64;
                let size = session.context_window_tokens() as u64;
                if used > 0 && size > 0 {
                    let estimated_user_tokens = match state.cached_user_tokens {
                        Some(cached) => cached,
                        None => {
                            let live_session = self
                                .sessions
                                .lock()
                                .await
                                .get(session_id.0.as_ref())
                                .map(|live| Arc::clone(&live.session));
                            let computed = if let Some(live_session) = live_session {
                                tokio::task::spawn_blocking(move || {
                                    estimated_user_message_tokens(
                                        &live_session.durable_transcript(),
                                    )
                                })
                                .await
                                .unwrap_or_else(|_| {
                                    estimated_user_message_tokens(&session.history())
                                })
                            } else {
                                estimated_user_message_tokens(&session.history())
                            };
                            state.cached_user_tokens = Some(computed);
                            computed
                        }
                    };
                    let update = usage_update_with_user_tokens(
                        &snapshot,
                        size,
                        estimated_user_tokens,
                        session.recorded_usage_tokens().2,
                    );
                    self.emit(acp::SessionNotification::new(
                        session_id.clone(),
                        acp::SessionUpdate::UsageUpdate(update),
                    ))
                    .await;
                }
            }
            AgentEvent::CompletionGateContinued {
                turn,
                observation_digests,
                gate_continuation_count,
            } => {
                self.emit_xai_session_update(
                    session_id,
                    serde_json::json!({
                        "sessionUpdate": "completion_gate_continued",
                        "reason": "external_observation",
                        "turn": turn,
                        "observation_digests": observation_digests,
                        "gate_continuation_count": gate_continuation_count,
                    }),
                )
                .await;
            }
            AgentEvent::AutoCompact {
                phase,
                tokens_used,
                context_window,
                tokens_after,
            } => {
                let (_, percentage) = context_usage(context_window, tokens_used);
                let update = match phase.as_str() {
                    "started" => serde_json::json!({
                        "sessionUpdate": "auto_compact_started",
                        "tokens_used": tokens_used,
                        "context_window": context_window,
                        "percentage": percentage,
                        "reason": "threshold",
                    }),
                    "failed" => serde_json::json!({
                        "sessionUpdate": "auto_compact_failed",
                        "tokens_used": tokens_used,
                        "context_window": context_window,
                        "percentage": percentage,
                    }),
                    _ => serde_json::json!({
                        "sessionUpdate": "auto_compact_completed",
                        "tokens_before": tokens_used,
                        "tokens_after": tokens_after,
                    }),
                };
                self.emit_xai_session_update(session_id, update).await;
            }
            AgentEvent::PermissionDenied {
                tool_id,
                tool_name,
                args: tool_args,
                reason,
            } => {
                state.pending_tools.remove(&tool_id);
                state.denied_tools.push(tool_name.clone());
                if state.painted_tools.insert(tool_id.clone()) {
                    self.emit_tool_call(session_id, &tool_id, &tool_name, Some(&tool_args))
                        .await;
                }
                // P8: stable permission.denied code for hosts (not reason text alone).
                let denial_meta = serde_json::json!({
                    "permission_denial": { "code": "permission.denied" }
                });
                self.emit_tool_call_completed(
                    session_id,
                    &tool_id,
                    &tool_name,
                    Some(&tool_args),
                    &reason,
                    1,
                    Some(&denial_meta),
                )
                .await;
            }
            AgentEvent::UserQuestion {
                question_id,
                question,
                options,
                allow_free_text,
                form,
            } => {
                if !claim_question_prompt(&mut state.prompted_questions, &question_id) {
                    return;
                }
                if self.unattended.is_some() {
                    let answer = match form {
                        Some(_) => serde_json::Value::Null.to_string(),
                        None => crate::unattended::QUESTION_ANSWER.to_string(),
                    };
                    let _ = aster_core::ask_user::answer(&question_id, &answer);
                    return;
                }
                if let Some(form) = form.as_deref() {
                    // Closed-catalog form: the client renders it and answers
                    // with the submitted values JSON.
                    let client = self.client.borrow().clone();
                    let timeout = self.session_confirmation_timeout(session_id).await;
                    let values = match client {
                        Some(client) => {
                            let res = crate::form_request::request_form_in_session_with_timeout(
                                &client,
                                session_id.0.as_ref(),
                                &question_id,
                                &question,
                                form,
                                timeout.as_duration(),
                            )
                            .await;
                            if matches!(&res, Err(msg) if msg.starts_with("form request timed out"))
                            {
                                self.emit_confirmation_timed_out(
                                    session_id,
                                    &question_id,
                                    "ask_user_form",
                                    timeout.timeout_secs(),
                                    "form_timeout",
                                )
                                .await;
                            }
                            res
                        }
                        None => Err("form client is unavailable".into()),
                    };
                    let answer = values.unwrap_or_else(|message| {
                        serde_json::json!([aster_core::ask_user::USER_FORM_ERROR_SCHEMA, message])
                    });
                    let _ = aster_core::ask_user::answer(&question_id, &answer.to_string());
                    return;
                }
                if !question_has_choices(&options) {
                    self.emit_text(
                        session_id,
                        &format!("\nquestion {question_id}: {question}\n"),
                        false,
                    )
                    .await;
                }
                if let Some(text) = self
                    .request_question_answer(
                        session_id,
                        &question_id,
                        &question,
                        &options,
                        allow_free_text,
                    )
                    .await
                {
                    let _ = aster_core::ask_user::answer(&question_id, &text);
                } else {
                    // A dismissed question has no answer to wake the core's
                    // question wait. Cancel its owned turn instead of parking it.
                    let _ =
                        acp::Agent::cancel(self, acp::CancelNotification::new(session_id.clone()))
                            .await;
                }
            }
            AgentEvent::GoalAchieved {
                goal,
                total_steps,
                duration_ms,
            } => {
                state.achieved_goal = Some((goal, total_steps, duration_ms));
            }
            AgentEvent::StepStart { step_id, .. }
                if step_id.starts_with(aster_core::goal_control::GOAL_VERIFY_STEP_ID_PREFIX) =>
            {
                state.verifying_active = true;
                self.emit_goal_setup_activity(
                    session_id,
                    Some(crate::goal::GoalSetupPhase::Verifying),
                )
                .await;
            }
            AgentEvent::StepEnd { step_id, .. }
                if step_id.starts_with(aster_core::goal_control::GOAL_VERIFY_STEP_ID_PREFIX)
                    && state.verifying_active =>
            {
                state.verifying_active = false;
                self.emit_goal_setup_activity(session_id, None).await;
            }
            _ => {}
        }
    }

    pub(super) async fn stream_turn(
        &self,
        session_id: &acp::SessionId,
        session: &AgentSession,
        prompt: &str,
        attachments: &[aster_core::Attachment],
        generation: u64,
        turn_permit: OwnedMutexGuard<()>,
        observation: Option<&crate::run_observation::Binding>,
        mut research_gate: Option<ResearchGate>,
        requested_posture: Option<PermissionPosture>,
        output_schema: Option<&serde_json::Value>,
        resume_interrupted: bool,
        automatic_title: Option<(&Arc<AgentSession>, &str)>,
    ) -> (
        acp::Result<acp::PromptResponse>,
        Option<OwnedMutexGuard<()>>,
    ) {
        let governing_goal = self.goals.lock().await.get(session_id.0.as_ref()).cloned();
        let prompt = output_schema.map_or_else(
            || prompt.to_string(),
            |schema| {
                format!(
                    "{prompt}\n\nWhen you are ready to return the final answer, respond with only one JSON object satisfying this JSON Schema; do not add prose or Markdown fences. If the answer cites workspace source lines, first call output_check with action source_lines for every citation and copy exactCode verbatim; do not guess missing paths or line numbers:\n{schema}"
                )
            },
        );
        let prepared = {
            // Freeze this prompt's policy before yielding the registry to mode changes.
            let mut sessions = self.sessions.lock().await;
            if let Some(posture) = requested_posture {
                let Some(live) = sessions.get_mut(session_id.0.as_ref()) else {
                    return (
                        Err(acp::Error::invalid_params().data("unknown session id")),
                        Some(turn_permit),
                    );
                };
                if let Err(error) = live.set_posture(posture, Vec::new()) {
                    return (Err(error), Some(turn_permit));
                }
            }
            session.prepare_stream_with_run((!resume_interrupted).then_some((&prompt, attachments)))
        };
        // The captured input owns its research policy while the Run waits for a slot.
        if let Some(gate) = research_gate.as_mut() {
            if let Err(error) = gate.restore() {
                return (Err(error), Some(turn_permit));
            }
        }
        if let Some(posture) = requested_posture {
            // Publish the mode at capture time. A later client mode update
            // may already be visible when the scheduler grants this turn.
            self.emit_permission_mode(session_id.clone(), posture).await;
        }
        let admitted = match prepared {
            Ok((cancellation, admission)) => {
                tokio::pin!(admission);
                tokio::select! {
                    biased;
                    _ = self.wait_for_turn_cancel(session_id.0.as_ref(), generation) => {
                        cancellation.cancel();
                        // The worker may already be owned by its guardian. Observe the same
                        // admission future so the turn can settle that exact stream.
                        admission.await
                    }
                    result = &mut admission => result,
                }
            }
            Err(error) => Err(error),
        };
        let stream = match admitted {
            Ok(parts) => parts,
            Err(error) => {
                let language = self.goal_language(session_id).await;
                return (
                    Err(super::goal_ext::core_error_to_acp(&error, language)),
                    Some(turn_permit),
                );
            }
        };
        self.drain_turn_with_output(
            session_id,
            session,
            stream,
            governing_goal,
            generation,
            turn_permit,
            observation,
            &prompt,
            output_schema,
            automatic_title,
        )
        .await
    }

    /// Render one admitted Run's events, answer its confirmations and honour
    /// `cancel`, exactly as for a prompt turn.
    #[cfg(test)]
    pub(super) async fn drain_turn(
        &self,
        session_id: &acp::SessionId,
        session: &AgentSession,
        stream: aster_core::AgentRunStream,
        governing_goal: Option<crate::goal::DurableGoal>,
        generation: u64,
        turn_permit: OwnedMutexGuard<()>,
        observation: Option<&crate::run_observation::Binding>,
    ) -> acp::Result<acp::PromptResponse> {
        self.drain_turn_with_output(
            session_id,
            session,
            stream,
            governing_goal,
            generation,
            turn_permit,
            observation,
            "",
            None,
            None,
        )
        .await
        .0
    }

    #[allow(clippy::too_many_arguments)]
    pub(super) async fn drain_turn_with_output(
        &self,
        session_id: &acp::SessionId,
        session: &AgentSession,
        stream: aster_core::AgentRunStream,
        governing_goal: Option<crate::goal::DurableGoal>,
        generation: u64,
        turn_permit: OwnedMutexGuard<()>,
        observation: Option<&crate::run_observation::Binding>,
        prompt: &str,
        output_schema: Option<&serde_json::Value>,
        mut automatic_title: Option<(&Arc<AgentSession>, &str)>,
    ) -> (
        acp::Result<acp::PromptResponse>,
        Option<OwnedMutexGuard<()>>,
    ) {
        let run_id = stream.run.as_ref().map(|run| run.id().to_owned());
        let attempt::AttemptCompletion {
            mut state,
            turn_permit,
            events_drained,
            drain_started,
            ..
        } = match self
            .drive_attempt(
                session_id,
                session,
                stream,
                generation,
                turn_permit,
                observation,
                None,
                |event| {
                    // Launch first-turn title generation after Turn 1's own first
                    // model response begins so it cannot race Turn 1's LLM request.
                    if matches!(
                        event,
                        AgentEvent::TextDelta { .. }
                            | AgentEvent::ReasoningDelta { .. }
                            | AgentEvent::ToolStart { .. }
                            | AgentEvent::UserQuestion { .. }
                            | AgentEvent::ConfirmationRequired { .. }
                            | AgentEvent::TurnEnd { .. }
                            | AgentEvent::End { .. }
                    ) {
                        if let Some((title_session, user_text)) = automatic_title.take() {
                            self.start_automatic_title(title_session, user_text);
                        }
                    }
                },
            )
            .await
        {
            attempt::AttemptDrive::Ended(completion) => completion,
            attempt::AttemptDrive::Cancelled(response) => return (response, None),
            attempt::AttemptDrive::DeadlineExceeded => {
                return (Err(agent_failure_error("run deadline exceeded")), None);
            }
        };
        tracing::info!(
            target: "perf_probe",
            delta_chars = state.delta_text.chars().count(),
            delta_preview = %state.delta_text.chars().take(120).collect::<String>(),
            end_preview = %state.end_text.as_deref().unwrap_or("").chars().take(120).collect::<String>(),
            "turn_text_assembly"
        );
        if state.turn_failure.is_none()
            && !self
                .turn_was_cancelled(session_id.0.as_ref(), generation)
                .await
        {
            if let Some((_goal, total_steps, duration_ms)) = state.achieved_goal.take() {
                match crate::goal::retire_achieved_durable_goal(session, governing_goal.as_ref())
                    .await
                {
                    Ok(true) => {
                        self.goals.lock().await.remove(session_id.0.as_ref());
                        tracing::debug!(total_steps, duration_ms, "Goal completed");
                        let reply = match self.goal_language(session_id).await {
                            crate::goal::GoalLanguage::Chinese => "\n目标已完成。\n",
                            crate::goal::GoalLanguage::English
                            | crate::goal::GoalLanguage::UiEnglish => "\nGoal complete.\n",
                        };
                        self.emit_text(session_id, reply, false).await;
                    }
                    Ok(false) => {}
                    Err(error) => state.turn_failure = Some(error.to_string()),
                }
            }
        }
        if state.verifying_active {
            state.verifying_active = false;
            self.emit_goal_setup_activity(session_id, None).await;
        }
        // Emit the outcome BEFORE the response resolves: the client reads
        // the same FIFO wire, so the terminal marker it builds on the
        // response can carry this outcome.
        self.publish_attempt_outcome(session_id, &mut state).await;
        self.close_run_observation(&mut state).await;
        tracing::info!(
            target: "perf_probe",
            events_drained_ms = events_drained.as_millis() as u64,
            join_ms = (drain_started.elapsed() - events_drained).as_millis() as u64,
            "stream_turn_tail"
        );
        if let Some(message) = state.turn_failure {
            let error = if state.run_close_blocked {
                acp::Error::internal_error().data(serde_json::json!({
                    "error_kind": "run_close_blocked",
                    "message": message,
                    "retryable": false,
                }))
            } else if let Some(error) = state.reconciliation {
                reconciliation_error(&error)
            } else if let Some(detail) = state.fact_store_unavailable {
                fact_store_unavailable_error(&detail)
            } else if state.prior_verification_pending {
                acp::Error::new(-32041, "Previous workspace changes await verification").data(
                    serde_json::json!({
                        "error_kind": "prior_verification_pending",
                        "message": message,
                    }),
                )
            } else {
                if let Some(id) = run_id {
                    let failure = if let Some(status) = session.run_provider_rejection(&id).await {
                        Some(("provider_request_rejected", status))
                    } else {
                        session
                            .run_provider_failure(&id)
                            .await
                            .map(|failure| ("provider_unavailable", failure.status_code()))
                    };
                    if let Some((kind, status)) = failure {
                        return (
                            Err(acp::Error::internal_error().data(serde_json::json!({
                                "code": kind,
                                "error_kind": kind,
                                "http_status": status,
                                "phase": "model_request",
                                "retryable": false,
                                "message": format!("Model request failed (HTTP {status})."),
                            }))),
                            Some(turn_permit),
                        );
                    }
                }
                let language = self.goal_language(session_id).await;
                super::goal_ext::turn_failure_to_acp(&message, language)
            };
            return (Err(error), Some(turn_permit));
        }
        let mut response =
            acp::PromptResponse::new(state.stop_reason.unwrap_or(acp::StopReason::EndTurn));
        if response.stop_reason == acp::StopReason::EndTurn {
            let text = state.end_text.as_deref().unwrap_or(&state.delta_text);
            if let Some(context) = self
                .turn_generation
                .lock()
                .await
                .get_mut(session_id.0.as_ref())
                .filter(|turn| turn.number == generation)
                .and_then(|turn| turn.follow_up.as_mut())
            {
                context.response =
                    (!text.trim().is_empty()).then(|| text.chars().take(6_000).collect());
            }
        }
        if let Some(usage) = &state.end_usage {
            let mut meta = acp::Meta::new();
            meta.insert(
                "usage".into(),
                prompt_usage_payload(usage, state.model_calls),
            );
            response.meta = Some(meta);
        }
        if let Some(schema) = output_schema {
            let mut meta = response.meta.take().unwrap_or_default();
            if response.stop_reason != acp::StopReason::EndTurn {
                meta.insert(
                    "structuredOutputError".into(),
                    "structured output requires a completed model turn".into(),
                );
            } else if !state.denied_tools.is_empty() {
                meta.insert(
                    "structuredOutputError".into(),
                    format!(
                        "structured output requires a turn without denied tool calls; denied: {}",
                        state.denied_tools.join(", ")
                    )
                    .into(),
                );
            } else {
                let text = state.end_text.as_deref().unwrap_or(&state.delta_text);
                match session
                    .structured_output_from_response(prompt, text, schema.clone())
                    .await
                {
                    Ok(value) => {
                        meta.insert("structuredOutput".into(), value);
                    }
                    Err(error) => {
                        meta.insert("structuredOutputError".into(), error.to_string().into());
                    }
                }
            }
            response.meta = Some(meta);
        }
        (Ok(response), Some(turn_permit))
    }

    pub(super) async fn turn_was_cancelled(&self, session_key: &str, generation: u64) -> bool {
        let recorded = self
            .cancelled_generation
            .lock()
            .await
            .get(session_key)
            .copied();
        crate::turn_cancel::generation_was_cancelled(recorded, generation)
    }

    pub(super) async fn wait_for_turn_cancel(&self, session_key: &str, generation: u64) {
        loop {
            let notified = self.turn_cancel.notified();
            tokio::pin!(notified);
            notified.as_mut().enable();
            if self.turn_was_cancelled(session_key, generation).await {
                return;
            }
            notified.await;
        }
    }

    /// Prove original-run cleanup and flush foreground tool terminals before acknowledging cancel.
    /// Detached child tasks keep their existing observer and cleanup lifecycle.
    pub(super) async fn leave_cancelled_turn(
        &self,
        session_id: &acp::SessionId,
        session: &AgentSession,
        state: &mut TurnState,
        mut rx: tokio::sync::mpsc::Receiver<AgentEvent>,
        join: JoinHandle<()>,
        turn_permit: OwnedMutexGuard<()>,
    ) -> acp::Result<acp::PromptResponse> {
        let cancel_started = tokio::time::Instant::now();
        let deadline = cancel_started
            + crate::turn_cancel::CANCEL_SETTLE_GRACE
            + crate::turn_cancel::CANCEL_ABORT_GRACE
            + std::time::Duration::from_millis(500);
        let mut settlement = Box::pin(session.cancel_and_settle(
            crate::turn_cancel::CANCEL_SETTLE_GRACE,
            crate::turn_cancel::CANCEL_ABORT_GRACE,
        ));
        let mut settled = false;
        let mut events_open = true;
        let drained = loop {
            // Once Core has settled and closed its event stream, no further
            // foreground `ToolEnd` can ever arrive; exit immediately instead
            // of burning the full cancel deadline on orphaned `pending_tools`.
            if settled && (!events_open || (state.pending_tools.is_empty() && rx.is_empty())) {
                break true;
            }
            tokio::select! {
                biased;
                result = &mut settlement, if !settled => {
                    if !result {
                        break false;
                    }
                    settled = true;
                }
                _ = tokio::time::sleep_until(deadline) => break false,
                event = rx.recv(), if events_open => {
                    match event {
                        Some(event) => {
                            if matches!(
                                event,
                                AgentEvent::ConfirmationRequired { .. } | AgentEvent::UserQuestion { .. }
                            ) {
                                continue;
                            }
                            // A slow client must not outlive the cancelled
                            // turn's drain deadline.
                            if tokio::time::timeout_at(
                                deadline,
                                self.handle_event(session_id, session, state, event),
                            )
                            .await
                            .is_err()
                            {
                                break false;
                            }
                        }
                        None => events_open = false,
                    }
                }
            }
        };
        if !drained {
            let remaining_hold = crate::turn_cancel::CANCEL_JOIN_HOLD
                .saturating_sub(cancel_started.elapsed())
                .max(std::time::Duration::from_secs(1));
            crate::turn_cancel::detach_turn_permit_for(turn_permit, join, remaining_hold);
            return Err(agent_failure_error(
                "cancelled run cleanup or foreground tool results are still pending",
            ));
        }
        if state.verifying_active {
            state.verifying_active = false;
            self.emit_goal_setup_activity(session_id, None).await;
        }
        self.settle_public_join(join, turn_permit).await;
        self.close_run_observation(state).await;
        let tracked_session = self
            .sessions
            .lock()
            .await
            .get(session_id.0.as_ref())
            .map(|live| Arc::clone(&live.session));
        if let Some(session) = tracked_session {
            self.continue_subagent_events(session_id.clone(), session, std::mem::take(state), rx);
        }
        tracing::info!(target: "perf_probe", "turn_cancel_return");
        Ok(acp::PromptResponse::new(acp::StopReason::Cancelled))
    }

    pub(super) async fn settle_public_join(
        &self,
        mut join: JoinHandle<()>,
        turn_permit: OwnedMutexGuard<()>,
    ) {
        tokio::select! {
            biased;
            result = &mut join => {
                let _ = result;
                drop(turn_permit);
            }
            _ = tokio::time::sleep(std::time::Duration::from_millis(200)) => {
                crate::turn_cancel::detach_turn_permit(turn_permit, join);
            }
        }
    }

    /// A cancel for this generation wins over both a normal end and a stream error.
    /// The word "cancel" inside an unrelated error is not a cancellation.
    pub(super) async fn finish_prompt(
        &self,
        session_key: &str,
        generation: u64,
        prompt_id: Option<&str>,
        response: acp::Result<acp::PromptResponse>,
    ) -> acp::Result<acp::PromptResponse> {
        let cancelled = {
            let recorded = self
                .cancelled_generation
                .lock()
                .await
                .get(session_key)
                .copied();
            crate::turn_cancel::generation_was_cancelled(recorded, generation)
        };
        let pending_cancel_cleanup = matches!(
            &response,
            Err(error)
                if error
                    .data
                    .as_ref()
                    .and_then(|data| data.as_str())
                    .is_some_and(|text| {
                        text.contains(
                            "cancelled run cleanup or foreground tool results are still pending",
                        )
                    })
                    || error.message.contains(
                        "cancelled run cleanup or foreground tool results are still pending"
                    )
        );
        let mut response = if cancelled && !pending_cancel_cleanup {
            Ok(acp::PromptResponse::new(acp::StopReason::Cancelled))
        } else {
            response
        };
        if let (Ok(reply), Some(prompt_id)) = (&mut response, prompt_id) {
            reply
                .meta
                .get_or_insert_with(acp::Meta::new)
                .insert("promptId".into(), prompt_id.into());
        }
        // Record the terminal completion receipt unconditionally (not only for
        // terminal-markdown clients) inside the same `turn_generation` lock that
        // clears `turn.prompt_id`, closing the cancel-vs-complete race window
        // and keeping `prompt_status/v1` authoritative for every ACP host.
        let completion_payload = prompt_id
            .filter(|id| !id.is_empty())
            .map(|id| Self::build_prompt_complete_payload(session_key, id, &response));
        let elapsed = {
            let sessions = self.sessions.lock().await;
            let mut generations = self.turn_generation.lock().await;
            let current = if let Some(turn) = generations.get_mut(session_key) {
                let is_current = turn.number == generation;
                if is_current {
                    turn.prompt_id = None;
                    if !matches!(&response, Ok(reply) if reply.stop_reason == acp::StopReason::EndTurn)
                    {
                        turn.follow_up = None;
                    }
                }
                if let (Some(pid), Some(payload)) = (
                    prompt_id.filter(|id| !id.is_empty() && id.len() <= 4096),
                    &completion_payload,
                ) {
                    if is_current || turn.prompt_id.as_deref() != Some(pid) {
                        const COMPLETED_PROMPT_LIMIT: usize = MAX_QUEUED_PROMPTS + 1;
                        turn.completed_prompts
                            .push_back((pid.to_owned(), payload.clone()));
                        if turn.completed_prompts.len() > COMPLETED_PROMPT_LIMIT {
                            turn.completed_prompts.pop_front();
                        }
                    }
                }
                is_current
            } else {
                false
            };
            if let Some(live) = sessions.get(session_key).filter(|_| current) {
                *live
                    .turn_started_ms
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner) = None;
                live.turn_started
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .take()
                    .map(|started| started.elapsed())
            } else {
                None
            }
        };
        if let Some(payload) = completion_payload.filter(|_| self.client_terminal_markdown.get()) {
            // The terminal can recover this turn if its prompt RPC response is lost.
            self.send_prompt_complete_notification(&payload).await;
        }
        if cancelled {
            return response;
        }
        // WC-NOTIFY1: the completion signal the agent itself can emit —
        // a terminal bell on stderr when the configured floor elapsed.
        // Focus detection and OS-level notifications stay with the
        // terminal host; the payload never carries content.
        if let Some(elapsed) = elapsed {
            if let Some(notifications) = &self.launch.config.notifications {
                if completion_bell_due(notifications, elapsed) {
                    eprint!("\x07");
                    tracing::info!(seconds = elapsed.as_secs_f32(), "run completion bell");
                }
            }
        }
        response
    }
}

/// Parent tools that own a Studio board row and must bind `toolCallId` onto subagent wire.
fn is_spawn_parent_tool(name: &str) -> bool {
    matches!(name, "task" | "background")
}

/// End restates a reply that already streamed. Emit it only when no deltas arrived.
pub(super) fn should_emit_end_text(saw_text: bool, text: &str) -> bool {
    !saw_text && !text.is_empty()
}

/// End-of-turn truth for the transcript. Token counters cover the whole run; measured TPS
/// belongs only to the final invocation whose response timing produced them.
pub(super) fn prompt_usage_payload(
    usage: &aster_core::llm::TokenUsage,
    model_calls: u64,
) -> serde_json::Value {
    // Core reports tokens here; per-model, reasoning and cost ledgers are not on this event.
    serde_json::json!({
        "inputTokens": usage.prompt_tokens,
        "outputTokens": usage.completion_tokens,
        "totalTokens": usage.total_tokens,
        "cachedReadTokens": usage.cache_read_tokens.unwrap_or(0),
        "cacheCreationTokens": usage.cache_write_tokens.unwrap_or(0),
        "modelCalls": model_calls,
        "costIsPartial": true,
        "numTurns": model_calls,
        "usageIsIncomplete": true,
    })
}

fn model_info_payload(
    usage: &aster_core::llm::TokenUsage,
    final_turn_usage: &aster_core::llm::TokenUsage,
    meta: Option<&aster_core::llm::LlmResponseMeta>,
) -> serde_json::Value {
    let mut payload = serde_json::json!({
        "sessionUpdate": "model_info",
        "inputTokens": usage.prompt_tokens,
        "outputTokens": usage.completion_tokens,
        "totalTokens": usage.total_tokens,
        "measuredOutputTokens": final_turn_usage.completion_tokens,
    });
    if let Some(model) = meta
        .and_then(|meta| meta.response_model.as_deref())
        .map(str::trim)
        .filter(|model| !model.is_empty())
    {
        payload["responseModel"] = serde_json::json!(model);
    }
    if let Some((first_token_ms, duration_ms)) = meta
        .and_then(|meta| meta.first_token_ms.zip(meta.duration_ms))
        .filter(|(first, duration)| duration > first)
    {
        payload["generationDurationMs"] = serde_json::json!(duration_ms - first_token_ms);
    }
    payload
}

/// The `aster/turn/outcome` notification payload carrying how the run closed
/// at the completion gate, so the client's terminal marker can say more than
/// a duration. Fields are additive; clients ignore unknown keys.
pub(super) fn turn_outcome_payload(
    terminal: &aster_core::harness_loop::CompletionTerminal,
    summary: &aster_core::verification::VerificationSummary,
    forced_stop: Option<&aster_core::harness_loop::ForcedStop>,
) -> serde_json::Value {
    let mut payload = serde_json::json!({
        "sessionUpdate": "turn_outcome",
        "terminal": terminal_kind(terminal),
        "status": format!("{:?}", summary.status).to_lowercase(),
        "requiredChecks": summary.required_check_count,
        "failedChecks": summary.failed_check_count,
    });
    if let Some(forced) = forced_stop {
        payload["forced"] =
            serde_json::json!(aster_core::harness_loop::ForcedStop::as_str(*forced));
    }
    payload
}

pub(super) fn terminal_kind(
    terminal: &aster_core::harness_loop::CompletionTerminal,
) -> &'static str {
    match terminal {
        aster_core::harness_loop::CompletionTerminal::Narrative => "narrative",
        aster_core::harness_loop::CompletionTerminal::Verified { .. } => "verified",
        aster_core::harness_loop::CompletionTerminal::Waived { .. } => "waived",
        aster_core::harness_loop::CompletionTerminal::Unverified { .. } => "unverified",
        aster_core::harness_loop::CompletionTerminal::Distinct => "distinct",
    }
}

/// A Core `AgentEvent::Error` is a failed turn. The pager already renders
/// `Err` as TurnFailed; `Ok(EndTurn)` would say the turn completed.
pub(super) fn agent_failure_error(message: &str) -> acp::Error {
    acp::Error::internal_error().data(message.to_string())
}

pub(super) fn fact_store_unavailable_outcome_payload(message: &str) -> serde_json::Value {
    serde_json::json!({
        "sessionUpdate": "turn_outcome",
        "terminal": "fact_store_unavailable",
        "status": "failed",
        "message": message,
        "retryable": false,
    })
}

pub(super) fn fact_store_unavailable_error(message: &str) -> acp::Error {
    acp::Error::new(-32042, "Durable fact store unavailable").data(serde_json::json!({
        "kind": "fact_store_unavailable",
        "code": "fact_store_unavailable",
        "error_kind": "fact_store_unavailable",
        "message": message,
        "retryable": false,
    }))
}

pub(super) fn reconciliation_error(
    error: &aster_core::harness_loop::ToolEffectUnresolved,
) -> acp::Error {
    acp::Error::internal_error().data(serde_json::json!({
        "kind": "tool_effect_unresolved",
        "code": "tool_effect_unresolved",
        "message": error.to_string(),
        "retryable": false,
        "recovery": {
            "action": "manual_review",
            "sameSession": true,
            "automaticRecovery": false,
            "obligationIds": error.obligation_ids,
            "reconcileMethod": "aster/session/reconcile_effects/v1",
            "instructions": "There is no reconcile_tool_effects RPC. In this session, use the read tool on paths affected by the original call and compare their bytes with its arguments. Reading alone does not clear an obligation when completion evidence is missing; after review, either invoke aster/session/reconcile_effects/v1 (/reconcile) to record explicit workspace reconciliation in place or start a new session instead of retrying an unchanged prompt."
        },
    }))
}

/// The failure text for a turn worker that died without a terminal event:
/// a panic names its payload, anything else is reported as an abort. This
/// is the difference between a visible failed turn and a silent clean one.
pub(super) fn worker_join_failure(join_error: tokio::task::JoinError) -> String {
    let detail = match join_error.try_into_panic() {
        Ok(payload) => payload
            .downcast_ref::<&str>()
            .map(|text| (*text).to_string())
            .or_else(|| payload.downcast_ref::<String>().cloned())
            .unwrap_or_else(|| "unknown panic payload".to_string()),
        Err(join_error) => format!("worker aborted: {join_error}"),
    };
    format!("turn worker died: {detail}")
}

fn estimated_user_message_tokens(messages: &[aster_core::Message]) -> usize {
    let bytes = messages
        .iter()
        .filter(|message| message.role == "user" && message.transcript_visibility.is_product())
        .map(|message| {
            message.role.len()
                + 4
                + message
                    .content
                    .iter()
                    .map(|block| match block {
                        aster_core::llm::ContentBlock::Text { text } => text.len(),
                        _ => 0,
                    })
                    .sum::<usize>()
        })
        .sum::<usize>();
    bytes.saturating_add(3) / 4
}

#[cfg(test)]
fn usage_update(
    snapshot: &aster_core::harness_evidence::ModelUsageSnapshotV1,
    size: u64,
    transcript: &[aster_core::Message],
    session_total_tokens: u64,
) -> acp::UsageUpdate {
    usage_update_with_user_tokens(
        snapshot,
        size,
        estimated_user_message_tokens(transcript),
        session_total_tokens,
    )
}

fn usage_update_with_user_tokens(
    snapshot: &aster_core::harness_evidence::ModelUsageSnapshotV1,
    size: u64,
    estimated_user_tokens: usize,
    session_total_tokens: u64,
) -> acp::UsageUpdate {
    // The wire struct has no output/cache fields, so the complete accounting
    // rides _meta. Context composition is explicitly an estimate, not billing.
    let mut update = acp::UsageUpdate::new(snapshot.reported_prompt_tokens as u64, size);
    update.meta = Some(serde_json::Map::from_iter([
        (
            "sessionTotalTokens".to_string(),
            serde_json::json!(session_total_tokens),
        ),
        (
            "completionTokens".to_string(),
            serde_json::json!(snapshot.reported_completion_tokens),
        ),
        (
            "totalTokens".to_string(),
            serde_json::json!(snapshot.reported_total_tokens),
        ),
        (
            "cacheReadTokens".to_string(),
            serde_json::json!(snapshot.reported_cache_read_tokens),
        ),
        (
            "cacheWriteTokens".to_string(),
            serde_json::json!(snapshot.reported_cache_write_tokens),
        ),
        (
            "callSequence".to_string(),
            serde_json::json!(snapshot.call_sequence),
        ),
        (
            "estimatedPromptTokens".to_string(),
            serde_json::json!(snapshot.estimated_prompt_tokens),
        ),
        (
            "estimatedUserTokens".to_string(),
            serde_json::json!(estimated_user_tokens),
        ),
        (
            "estimatedOtherContextTokens".to_string(),
            serde_json::json!(snapshot
                .estimated_prompt_tokens
                .saturating_sub(estimated_user_tokens)),
        ),
    ]));
    update
}

#[cfg(test)]
mod usage_meta_tests {
    use super::*;

    #[test]
    fn prompt_usage_keeps_reported_buckets_and_marks_missing_ledger_information() {
        let usage = aster_core::llm::TokenUsage {
            prompt_tokens: 53,
            completion_tokens: 17,
            total_tokens: 70,
            cache_read_tokens: Some(11),
            cache_write_tokens: Some(7),
        };
        let projected = prompt_usage_payload(&usage, 3);
        assert_eq!(projected["inputTokens"], 53);
        assert_eq!(projected["outputTokens"], 17);
        assert_eq!(projected["totalTokens"], 70);
        assert_eq!(projected["cachedReadTokens"], 11);
        assert_eq!(projected["cacheCreationTokens"], 7);
        assert_eq!(projected["modelCalls"], 3);
        assert_eq!(projected["numTurns"], 3);
        assert_eq!(projected["usageIsIncomplete"], true);
        assert_eq!(projected["costIsPartial"], true);
        assert!(projected.get("costUsdTicks").is_none());
    }

    fn snapshot() -> aster_core::harness_evidence::ModelUsageSnapshotV1 {
        aster_core::harness_evidence::ModelUsageSnapshotV1 {
            schema: "test".into(),
            call_sequence: 7,
            input_snapshot_digest: "input-digest".into(),
            estimated_prompt_tokens: 100,
            reported_prompt_tokens: 90,
            reported_completion_tokens: 40,
            reported_total_tokens: 130,
            reported_cache_read_tokens: Some(10),
            reported_cache_write_tokens: Some(5),
            tool_results: aster_core::harness_evidence::ToolResultContextUsageV1 {
                total_count: 0,
                unique_count: 0,
                repeated_count: 0,
                content_bytes: 0,
                repeated_content_bytes: 0,
                estimated_tokens: 0,
                repeated_estimated_tokens: 0,
                contents_digest: None,
                repeated_contents_digest: None,
            },
            snapshot_digest: "digest".into(),
        }
    }

    #[test]
    fn the_usage_update_carries_the_full_accounting_in_meta() {
        let transcript = vec![
            aster_core::Message::user("你好"),
            aster_core::Message::user_wire("runtime steering is not a user bubble"),
        ];
        let wire =
            serde_json::to_value(usage_update(&snapshot(), 32_768, &transcript, 1_300)).unwrap();
        assert_eq!(wire["used"], 90);
        assert_eq!(wire["size"], 32_768);
        assert_eq!(wire["_meta"]["completionTokens"], 40);
        assert_eq!(wire["_meta"]["totalTokens"], 130);
        assert_eq!(wire["_meta"]["sessionTotalTokens"], 1_300);
        assert_eq!(wire["_meta"]["cacheReadTokens"], 10);
        assert_eq!(wire["_meta"]["cacheWriteTokens"], 5);
        assert_eq!(wire["_meta"]["callSequence"], 7);
        assert_eq!(wire["_meta"]["estimatedPromptTokens"], 100);
        assert_eq!(wire["_meta"]["estimatedUserTokens"], 4);
        assert_eq!(wire["_meta"]["estimatedOtherContextTokens"], 96);
    }

    /// HG2 token freeze grader: fixed snapshot+transcript → exact wire token fields.
    /// This is the measurable **token** surface for near-term hard goal 高效; not product Pass.
    #[test]
    fn hg2_token_freeze_grader_usage_update_wire() {
        let transcript = vec![aster_core::Message::user("你好")];
        let wire =
            serde_json::to_value(usage_update(&snapshot(), 16_384, &transcript, 2_048)).unwrap();
        assert_eq!(wire["used"], 90);
        assert_eq!(wire["size"], 16_384);
        assert_eq!(wire["_meta"]["sessionTotalTokens"], 2_048);
        assert_eq!(wire["_meta"]["totalTokens"], 130);
        assert_eq!(wire["_meta"]["completionTokens"], 40);
        // "user" + pad + UTF-8「你好」→ (4+4+6+3)/4 = 4
        assert_eq!(wire["_meta"]["estimatedUserTokens"], 4);
        assert_eq!(wire["_meta"]["estimatedOtherContextTokens"], 96);
    }

    fn usage(prompt: usize, completion: usize) -> aster_core::llm::TokenUsage {
        aster_core::llm::TokenUsage {
            prompt_tokens: prompt,
            completion_tokens: completion,
            total_tokens: prompt + completion,
            cache_read_tokens: None,
            cache_write_tokens: None,
        }
    }

    #[test]
    fn model_info_uses_the_real_response_model_and_measured_generation_window() {
        let total = usage(1_000, 200);
        let final_call = usage(300, 80);
        let meta = aster_core::llm::LlmResponseMeta {
            request_model: Some("auto".into()),
            response_model: Some("real-upstream-model".into()),
            first_token_ms: Some(250),
            duration_ms: Some(4_250),
            ..Default::default()
        };

        let payload = model_info_payload(&total, &final_call, Some(&meta));
        assert_eq!(payload["responseModel"], "real-upstream-model");
        assert_eq!(payload["inputTokens"], 1_000);
        assert_eq!(payload["outputTokens"], 200);
        assert_eq!(payload["totalTokens"], 1_200);
        assert_eq!(payload["measuredOutputTokens"], 80);
        assert_eq!(payload["generationDurationMs"], 4_000);
        assert!(payload.get("requestModel").is_none());
    }

    #[test]
    fn spawn_parent_tools_are_task_and_background_only() {
        assert!(super::is_spawn_parent_tool("task"));
        assert!(super::is_spawn_parent_tool("background"));
        assert!(!super::is_spawn_parent_tool("bash"));
        assert!(!super::is_spawn_parent_tool("read"));
    }

    #[test]
    fn model_info_never_invents_identity_or_speed() {
        let payload = model_info_payload(
            &usage(10, 0),
            &usage(5, 0),
            Some(&aster_core::llm::LlmResponseMeta {
                request_model: Some("auto".into()),
                response_model: None,
                first_token_ms: Some(500),
                duration_ms: Some(500),
                ..Default::default()
            }),
        );
        assert!(payload.get("responseModel").is_none());
        assert!(payload.get("generationDurationMs").is_none());
    }
}
