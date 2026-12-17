//! Host goal commands: `/goal`, its extension method, and resume.

use super::{emit::GoalStatusPresentation, *};
use crate::goal::{GoalLanguage, GoalSetupPhase};
use std::sync::{Arc, Mutex as StdMutex};
use std::time::{Duration, Instant};

const DEFAULT_GOAL_COMPACT_TIMEOUT_MS: u64 = 180_000;
const DEFAULT_GOAL_PLANNING_IDLE_TIMEOUT_MS: u64 = 300_000;
const DEFAULT_GOAL_PLANNING_HARD_CEILING_MS: u64 = 600_000;

fn env_timeout_ms(var: &str) -> Option<u64> {
    std::env::var(var)
        .ok()
        .and_then(|value| value.trim().parse::<u64>().ok())
}

fn bounded_timeout_duration(ms: u64) -> Duration {
    const MAX_BOUNDED_MS: u64 = 365 * 24 * 3600 * 1_000;
    if ms == 0 || ms > MAX_BOUNDED_MS {
        Duration::from_millis(MAX_BOUNDED_MS)
    } else {
        Duration::from_millis(ms)
    }
}

fn goal_compact_timeout() -> Duration {
    bounded_timeout_duration(
        env_timeout_ms("ASTER_GOAL_COMPACT_TIMEOUT_MS").unwrap_or(DEFAULT_GOAL_COMPACT_TIMEOUT_MS),
    )
}

fn goal_planning_idle_timeout() -> Duration {
    let ms = env_timeout_ms("ASTER_GOAL_PLANNING_IDLE_TIMEOUT_MS")
        .or_else(|| env_timeout_ms("ASTER_LLM_STREAM_IDLE_TIMEOUT_MS"))
        .unwrap_or(DEFAULT_GOAL_PLANNING_IDLE_TIMEOUT_MS);
    bounded_timeout_duration(ms)
}

fn goal_planning_hard_ceiling() -> Duration {
    bounded_timeout_duration(
        env_timeout_ms("ASTER_GOAL_PLANNING_MAX_TIMEOUT_MS")
            .unwrap_or(DEFAULT_GOAL_PLANNING_HARD_CEILING_MS),
    )
}

async fn wait_for_goal_setup_timeout(
    phase: Arc<StdMutex<Option<GoalSetupPhase>>>,
    activity: Arc<tokio::sync::Notify>,
    compact_timeout: Duration,
    idle_timeout: Duration,
    hard_ceiling: Duration,
) -> Option<GoalSetupPhase> {
    let compact_deadline = tokio::time::Instant::now() + compact_timeout;
    loop {
        let current_phase = *phase
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if matches!(current_phase, Some(GoalSetupPhase::Planning)) {
            break;
        }
        tokio::select! {
            biased;
            _ = tokio::time::sleep_until(compact_deadline) => {
                return *phase.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            }
            _ = activity.notified() => {}
        }
    }
    let hard_deadline = tokio::time::Instant::now() + hard_ceiling;
    let mut idle_deadline = (tokio::time::Instant::now() + idle_timeout).min(hard_deadline);
    loop {
        tokio::select! {
            biased;
            _ = tokio::time::sleep_until(idle_deadline) => return Some(GoalSetupPhase::Planning),
            _ = activity.notified() => {
                idle_deadline = (tokio::time::Instant::now() + idle_timeout).min(hard_deadline);
            }
        }
    }
}

pub(super) fn goal_plan_required_error(language: GoalLanguage) -> acp::Error {
    let message = match language {
        GoalLanguage::Chinese => {
            "当前会话有未确认计划的目标，无法直接执行普通对话。发送 /goal resume 生成并确认计划，或发送 /goal clear 取消目标。"
        }
        GoalLanguage::English | GoalLanguage::UiEnglish => {
            "This session has a bound goal without an accepted plan. Run /goal resume to generate and accept a plan, or /goal clear to cancel it."
        }
    };
    acp::Error::invalid_params().data(serde_json::json!({
        "error_kind": "goal_plan_required",
        "kind": "goal_plan_required",
        "code": aster_core::goal_control::GoalRefusal::HostDriverConflict.as_str(),
        "message": message,
        "retryable": false,
        "recovery": {
            "actions": ["/goal resume", "/goal clear"],
        },
    }))
}

pub(super) fn goal_paused_error(language: GoalLanguage) -> acp::Error {
    let message = match language {
        GoalLanguage::Chinese => {
            "当前目标已暂停。发送 /goal resume 继续执行目标，或发送 /goal clear 取消目标。"
        }
        GoalLanguage::English | GoalLanguage::UiEnglish => {
            "The bound goal is paused. Run /goal resume to continue, or /goal clear to cancel it."
        }
    };
    acp::Error::invalid_params().data(serde_json::json!({
        "error_kind": "goal_paused",
        "kind": "goal_paused",
        "code": aster_core::goal_control::GoalRefusal::Paused.as_str(),
        "message": message,
        "retryable": false,
        "recovery": {
            "actions": ["/goal resume", "/goal clear"],
        },
    }))
}

pub(super) fn goal_refusal_acp_error(
    refusal: aster_core::goal_control::GoalRefusal,
    reason: &str,
    language: GoalLanguage,
) -> acp::Error {
    use aster_core::goal_control::GoalRefusal as R;
    match refusal {
        R::HostDriverConflict => goal_plan_required_error(language),
        R::Paused => goal_paused_error(language),
        other => {
            let error_kind = match other {
                R::Waiting => "goal_waiting",
                _ => "goal_refused",
            };
            let recovery = match other {
                R::BudgetExhausted | R::DeadlineExpired => {
                    Some(vec!["/goal status", "/goal clear"])
                }
                R::Waiting => Some(vec!["/goal status"]),
                R::ConditionUnsupported => Some(vec!["/goal status", "/goal clear"]),
                _ => None,
            };
            let mut payload = serde_json::Map::new();
            payload.insert("error_kind".into(), serde_json::json!(error_kind));
            payload.insert("kind".into(), serde_json::json!(error_kind));
            payload.insert("code".into(), serde_json::json!(other.as_str()));
            payload.insert(
                "message".into(),
                serde_json::json!(format!("{}: {reason}", other.as_str())),
            );
            payload.insert("retryable".into(), serde_json::json!(false));
            if let Some(actions) = recovery {
                payload.insert("recovery".into(), serde_json::json!({ "actions": actions }));
            }
            acp::Error::invalid_params().data(serde_json::Value::Object(payload))
        }
    }
}

fn goal_control_error_to_acp(
    error: &aster_core::goal_control::GoalControlError,
    language: GoalLanguage,
) -> acp::Error {
    match error {
        aster_core::goal_control::GoalControlError::Refused { refusal, reason } => {
            goal_refusal_acp_error(*refusal, reason, language)
        }
        other => acp::Error::invalid_params().data(serde_json::json!({
            "error_kind": "goal_refused",
            "kind": "goal_refused",
            "code": "goal.refused",
            "message": other.to_string(),
            "retryable": false,
        })),
    }
}

fn planning_timeout_acp_error(
    language: GoalLanguage,
    stage: Option<GoalSetupPhase>,
    goal_saved: bool,
) -> acp::Error {
    let message = match (language, stage, goal_saved) {
        (GoalLanguage::English | GoalLanguage::UiEnglish, Some(GoalSetupPhase::Planning), true) => {
            "Goal planning timed out. The goal is saved. Run /goal resume to retry."
        }
        (
            GoalLanguage::English | GoalLanguage::UiEnglish,
            Some(GoalSetupPhase::Planning),
            false,
        ) => "Goal planning timed out before saving the goal. Retry your /goal command.",
        (GoalLanguage::English | GoalLanguage::UiEnglish, _, _) => {
            "Goal setup timed out. Retry the goal command."
        }
        (GoalLanguage::Chinese, Some(GoalSetupPhase::Planning), true) => {
            "目标计划生成超时。目标已保存，发送 /goal resume 可重试。"
        }
        (GoalLanguage::Chinese, Some(GoalSetupPhase::Planning), false) => {
            "目标计划生成超时，未保存目标，请重试 /goal 命令。"
        }
        (GoalLanguage::Chinese, _, _) => "目标初始化超时，请重试目标命令。",
    };
    let action = if goal_saved { "/goal resume" } else { "/goal" };
    acp::Error::internal_error().data(serde_json::json!({
        "error_kind": "goal_planning_timeout",
        "kind": "goal_planning_timeout",
        "code": "goal.planning_timeout",
        "message": message,
        "retryable": true,
        "recovery": {
            "actions": [action],
            "goalSaved": goal_saved,
        },
    }))
}

pub(super) fn goal_anyhow_to_acp(error: &anyhow::Error, language: GoalLanguage) -> acp::Error {
    if let Some(conflict) = error.downcast_ref::<crate::goal::DifferentGoal>() {
        let message = match (language, conflict.terminal) {
            (GoalLanguage::Chinese, false) => "当前会话已有其他目标。发送 /goal resume 继续原目标，或用 /new 新建会话后设置新目标。",
            (GoalLanguage::Chinese, true) => "当前会话的目标已结束。请用 /new 新建会话后设置新目标。",
            (_, false) => "This session has a different goal. Use /goal resume to continue it or /new to start a new goal.",
            (_, true) => "This session's goal has ended. Use /new to start a new goal.",
        };
        let actions = if conflict.terminal {
            vec!["/goal status", "/new"]
        } else {
            vec!["/goal status", "/goal resume", "/new"]
        };
        return acp::Error::invalid_params().data(serde_json::json!({
            "error_kind": "goal_refused",
            "kind": "goal_refused",
            "code": aster_core::goal_control::GoalRefusal::ConditionUnsupported.as_str(),
            "message": message,
            "retryable": false,
            "recovery": { "actions": actions },
        }));
    }
    if let Some(goal_error) = error
        .chain()
        .find_map(|cause| cause.downcast_ref::<aster_core::goal_control::GoalControlError>())
    {
        return goal_control_error_to_acp(goal_error, language);
    }
    let detail = format!("{error:#}");
    if let Some((prefix, reason)) = detail.split_once(':') {
        let trimmed = prefix.trim();
        // Strip leading "Session error: " if wrapped by CodeError::Session.
        let code = trimmed.strip_prefix("Session error: ").unwrap_or(trimmed);
        if let Ok(refusal) = aster_core::goal_control::GoalRefusal::parse(code) {
            return goal_refusal_acp_error(refusal, reason.trim(), language);
        }
    }
    if detail.contains("goal.scope_too_large:") {
        let message = match language {
            GoalLanguage::Chinese => {
                "当前对话历史过长，超出目标规划范围。请先执行 /compact 整理上下文，或发送 /new 新建会话后再试。"
            }
            GoalLanguage::English | GoalLanguage::UiEnglish => {
                "Conversation scope is too large for goal planning. Run /compact or start a /new session and retry."
            }
        };
        return acp::Error::invalid_params().data(serde_json::json!({
            "error_kind": "goal_refused",
            "kind": "goal_refused",
            "code": "goal.scope_too_large",
            "message": message,
            "retryable": false,
            "recovery": { "actions": ["/compact", "/new"] },
        }));
    }
    acp::Error::internal_error().data(detail)
}

pub(super) fn turn_failure_to_acp(message: &str, language: GoalLanguage) -> acp::Error {
    let trimmed = message.trim();
    if let Some((kind, code)) = if trimmed.starts_with("tool_effect_unresolved:") {
        Some(("tool_effect_unresolved", "tool_effect_unresolved"))
    } else if trimmed.starts_with("completion gate:") {
        Some(("completion_gate", "completion_gate"))
    } else {
        None
    } {
        return acp::Error::internal_error().data(serde_json::json!({
            "error_kind": kind,
            "kind": kind,
            "code": code,
            "message": trimmed,
            "retryable": false,
        }));
    }
    if let Some((prefix, reason)) = trimmed.split_once(':') {
        let code = prefix
            .trim()
            .strip_prefix("Session error: ")
            .unwrap_or(prefix.trim());
        if let Ok(refusal) = aster_core::goal_control::GoalRefusal::parse(code) {
            return goal_refusal_acp_error(refusal, reason.trim(), language);
        }
        if code.starts_with("work_policy.") {
            return acp::Error::invalid_params().data(serde_json::json!({
                "error_kind": "work_policy_invalid",
                "kind": "work_policy_invalid",
                "code": code,
                "message": trimmed,
                "retryable": false,
            }));
        }
    }
    acp::Error::internal_error().data(trimmed.to_string())
}

pub(super) fn core_error_to_acp(
    error: &aster_core::CodeError,
    language: GoalLanguage,
) -> acp::Error {
    use std::error::Error as _;
    if matches!(error, aster_core::CodeError::SessionBusy { .. }) {
        return acp::Error::internal_error().data(serde_json::json!({
            "error_kind": "session_busy",
            "message": error.to_string(),
            "retryable": false,
        }));
    }
    let mut source = error.source();
    while let Some(cause) = source {
        if let Some(goal_error) = cause.downcast_ref::<aster_core::goal_control::GoalControlError>()
        {
            return goal_control_error_to_acp(goal_error, language);
        }
        if cause.is::<aster_core::llm::structured::StructuredStreamIdleTimeout>() {
            return planning_timeout_acp_error(language, Some(GoalSetupPhase::Planning), false);
        }
        source = cause.source();
    }
    turn_failure_to_acp(&error.to_string(), language)
}

impl AsterCodeAgent {
    pub(super) async fn goal_language(
        &self,
        session_id: &acp::SessionId,
    ) -> crate::goal::GoalLanguage {
        if self.client_english_ui.get() {
            return GoalLanguage::UiEnglish;
        }
        self.sessions
            .lock()
            .await
            .get(session_id.0.as_ref())
            .map(|live| {
                crate::goal::GoalLanguage::from_host(
                    live.session
                        .reply_language()
                        .as_deref()
                        .or(live.host.output_language.as_deref()),
                )
            })
            .unwrap_or_default()
    }

    /// Restore planning after a session rebuild while a goal is still active.
    pub(super) async fn reapply_active_goal(&self, session_key: &str) {
        let active = self
            .goals
            .lock()
            .await
            .get(session_key)
            .map(|goal| !goal.paused);
        let Some(active) = active else {
            return;
        };
        let session = self
            .sessions
            .lock()
            .await
            .get(session_key)
            .map(|live| Arc::clone(&live.session));
        let Some(session) = session else {
            return;
        };
        match session.goal_definition() {
            Ok(None) => {}
            source => {
                self.goals.lock().await.remove(session_key);
                if let Err(error) = source {
                    tracing::error!(%error, "Goal source unavailable; legacy projection disabled");
                }
                return;
            }
        }
        let mode = if active {
            aster_core::PlanningMode::Enabled
        } else {
            aster_core::PlanningMode::Disabled
        };
        let _ = session.set_planning_mode(mode);
    }

    pub(super) async fn emit_goal_setup_activity(
        &self,
        session_id: &acp::SessionId,
        stage: Option<GoalSetupPhase>,
    ) {
        let Some(client) = self.client.borrow().clone() else {
            return;
        };
        let Ok(params) = serde_json::value::to_raw_value(&serde_json::json!({
            "sessionId": session_id.0.as_ref(),
            "stage": stage,
        })) else {
            return;
        };
        if let Err(error) = client
            .ext_notification(acp::ExtNotification::new(
                "aster/goal/setup_activity",
                params.into(),
            ))
            .await
        {
            tracing::warn!(%error, "Goal setup activity notification failed");
        }
    }

    pub(super) async fn handle_goal(
        &self,
        session_id: &acp::SessionId,
        session: &AgentSession,
        op: crate::goal::GoalOp,
        generation: u64,
        turn_permit: &mut Option<OwnedMutexGuard<()>>,
        observation: Option<&crate::run_observation::Binding>,
    ) -> acp::Result<acp::PromptResponse> {
        let key = session_id.0.to_string();
        let language = match &op {
            crate::goal::GoalOp::Set(text) => {
                self.goal_language(session_id).await.for_user_text(text)
            }
            _ => self.goal_language(session_id).await,
        };
        let goal_error = |error: anyhow::Error| goal_anyhow_to_acp(&error, language);
        let phase = Arc::new(StdMutex::new(None));
        let activity = Arc::new(tokio::sync::Notify::new());
        let phase_cb = Arc::clone(&phase);
        let activity_cb = Arc::clone(&activity);
        let activity_stream = Arc::clone(&activity);
        let phase_key = key.clone();
        let started = Instant::now();
        let setup = crate::goal::apply_bound_goal_with_activity(
            session,
            &op,
            language,
            async move |stage| {
                *phase_cb
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner) = Some(stage);
                activity_cb.notify_one();
                tracing::info!(session_id = %phase_key, ?stage, elapsed_ms = started.elapsed().as_millis(), "Goal setup phase started");
                self.emit_goal_setup_activity(session_id, Some(stage)).await;
            },
            move || {
                activity_stream.notify_one();
            },
        );
        #[cfg(test)]
        let planning_idle_timeout = self
            .goal_planning_idle_timeout_override
            .unwrap_or_else(goal_planning_idle_timeout);
        #[cfg(not(test))]
        let planning_idle_timeout = goal_planning_idle_timeout();
        let timeout_watch = wait_for_goal_setup_timeout(
            Arc::clone(&phase),
            Arc::clone(&activity),
            goal_compact_timeout(),
            planning_idle_timeout,
            goal_planning_hard_ceiling(),
        );
        enum SetupRace {
            Cancelled,
            Finished(anyhow::Result<Option<crate::goal::BoundGoalReply>>),
            TimedOut(Option<GoalSetupPhase>),
        }
        let outcome = tokio::select! {
            biased;
            _ = self.wait_for_turn_cancel(&key, generation) => SetupRace::Cancelled,
            stage = timeout_watch => SetupRace::TimedOut(stage),
            result = setup => SetupRace::Finished(result),
        };
        self.emit_goal_setup_activity(session_id, None).await;
        let bound = match outcome {
            SetupRace::Cancelled => {
                return Ok(acp::PromptResponse::new(acp::StopReason::Cancelled));
            }
            SetupRace::TimedOut(stage) => {
                tracing::warn!(session_id = %key, ?stage, elapsed_ms = started.elapsed().as_millis(), "Goal setup timed out");
                let goal_saved = session.goal_definition().ok().flatten().is_some();
                return Err(planning_timeout_acp_error(language, stage, goal_saved));
            }
            SetupRace::Finished(Err(error))
                if error.chain().any(|cause| {
                    cause.is::<aster_core::llm::structured::StructuredStreamIdleTimeout>()
                }) =>
            {
                let stage = *phase
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                tracing::warn!(session_id = %key, ?stage, elapsed_ms = started.elapsed().as_millis(), "Goal setup stream idle timed out");
                let goal_saved = session.goal_definition().ok().flatten().is_some();
                return Err(planning_timeout_acp_error(language, stage, goal_saved));
            }
            SetupRace::Finished(result) => result.map_err(goal_error)?,
        };
        if let Some(bound) = bound {
            self.goals.lock().await.remove(&key);
            let initial_active = bound.tick && bound.can_advance;
            self.emit_goal_plan(session_id, session, initial_active)
                .await;
            let presentation = if matches!(op, crate::goal::GoalOp::Status) {
                GoalStatusPresentation::Checklist
            } else if initial_active {
                GoalStatusPresentation::Progress
            } else {
                GoalStatusPresentation::Summary
            };
            self.emit_goal_status_for_session(
                session_id,
                session,
                &bound.reply,
                initial_active,
                presentation,
            )
            .await;
            if !bound.tick {
                return Ok(acp::PromptResponse::new(acp::StopReason::EndTurn));
            }
            let mut last_report = bound.reply;
            let mut consecutive_transient_recoveries: u32 = 0;
            loop {
                if self.turn_was_cancelled(&key, generation).await {
                    return Ok(acp::PromptResponse::new(acp::StopReason::Cancelled));
                }
                let language = self.goal_language(session_id).await;
                let command = match crate::goal::bound_goal_step(session)
                    .await
                    .map_err(goal_error)?
                {
                    crate::goal::BoundGoalStep::Advance(command) => command,
                    crate::goal::BoundGoalStep::Finished
                    | crate::goal::BoundGoalStep::Stopped(_) => {
                        self.emit_goal_plan(session_id, session, false).await;
                        let report = crate::goal::bound_slice_report(session, None, language)
                            .await
                            .map_err(goal_error)?;
                        self.emit_goal_report(
                            session_id,
                            session,
                            report.text,
                            false,
                            false,
                            &mut last_report,
                        )
                        .await;
                        return Ok(acp::PromptResponse::new(acp::StopReason::EndTurn));
                    }
                };
                if self.turn_was_cancelled(&key, generation).await {
                    return Ok(acp::PromptResponse::new(acp::StopReason::Cancelled));
                }
                if turn_permit.is_none() {
                    return Err(
                        acp::Error::invalid_params().data("goal slice lost its turn permit")
                    );
                }
                let (run_id, response, returned_permit) = match session
                    .stream_goal_tick(&command)
                    .await
                    .map_err(|error| core_error_to_acp(&error, language))?
                {
                    aster_core::GoalTickStream::Decided(decision) => {
                        self.emit_goal_plan(session_id, session, false).await;
                        self.emit_goal_status_for_session(
                            session_id,
                            session,
                            language.decision(decision),
                            false,
                            GoalStatusPresentation::Summary,
                        )
                        .await;
                        return Ok(acp::PromptResponse::new(acp::StopReason::EndTurn));
                    }
                    aster_core::GoalTickStream::Replayed(snapshot) => {
                        self.emit_goal_plan(session_id, session, false).await;
                        let report =
                            crate::goal::bound_slice_report(session, Some(&snapshot.id), language)
                                .await
                                .map_err(goal_error)?;
                        self.emit_goal_status_for_session(
                            session_id,
                            session,
                            report.text,
                            false,
                            GoalStatusPresentation::Summary,
                        )
                        .await;
                        return Ok(acp::PromptResponse::new(acp::StopReason::EndTurn));
                    }
                    aster_core::GoalTickStream::Started(stream) => {
                        let permit = turn_permit.take().ok_or_else(|| {
                            acp::Error::invalid_params().data("goal slice lost its turn permit")
                        })?;
                        self.emit_goal_plan(session_id, session, true).await;
                        self.emit_text(session_id, "\n\n", false).await;
                        let run_id = stream.run.as_ref().map(|run| run.id().to_string());
                        let (response, returned_permit) = self
                            .drain_turn_with_output(
                                session_id,
                                session,
                                stream,
                                None,
                                generation,
                                permit,
                                observation,
                                "",
                                None,
                                None,
                            )
                            .await;
                        (run_id, response, returned_permit)
                    }
                };
                // Restore `turn_permit` immediately BEFORE any fallible `?`
                // return so `protocol.rs` always holds the permit through `finish_prompt()`.
                *turn_permit = returned_permit;
                // Close a known-outcome orphan before inspecting goal status so
                // neither automatic recovery nor a user-visible report stalls on
                // "review the execution record". An unknown tool outcome fails
                // closed and disables automatic recovery.
                let reconciled_clean = if response.is_err() {
                    match session.reconcile_goal_slices() {
                        Ok(_) => true,
                        Err(error) => {
                            tracing::warn!(
                                session_id = %key,
                                %error,
                                "goal slice failure left an open slice and reconciliation failed closed"
                            );
                            false
                        }
                    }
                } else {
                    consecutive_transient_recoveries = 0;
                    true
                };
                let transient_failure = if response.is_err() && reconciled_clean {
                    match run_id.as_deref() {
                        Some(id) => session.run_provider_failure(id).await,
                        None => None,
                    }
                } else {
                    None
                };
                let report = crate::goal::bound_slice_report(session, run_id.as_deref(), language)
                    .await
                    .map_err(goal_error)?;
                let should_auto_recover = response.is_err()
                    && reconciled_clean
                    && transient_failure.is_some()
                    && turn_permit.is_some()
                    && report.can_advance
                    && consecutive_transient_recoveries < GOAL_TRANSIENT_RECOVERY_MAX
                    && !self.turn_was_cancelled(&key, generation).await
                    && self.sessions.lock().await.contains_key(&key);
                if should_auto_recover {
                    consecutive_transient_recoveries += 1;
                    #[cfg(test)]
                    let delay = self
                        .goal_transient_recovery_delay_override
                        .unwrap_or_else(|| {
                            goal_transient_recovery_delay(consecutive_transient_recoveries)
                        });
                    #[cfg(not(test))]
                    let delay = goal_transient_recovery_delay(consecutive_transient_recoveries);
                    tracing::warn!(
                        session_id = %key,
                        attempt = consecutive_transient_recoveries,
                        max_attempts = GOAL_TRANSIENT_RECOVERY_MAX,
                        delay_ms = delay.as_millis() as u64,
                        ?transient_failure,
                        "goal slice hit transient provider/transport failure; scheduling automatic recovery"
                    );
                    self.emit_goal_plan(session_id, session, true).await;
                    self.emit_text(
                        session_id,
                        goal_transient_recovery_notice(
                            language,
                            consecutive_transient_recoveries,
                            GOAL_TRANSIENT_RECOVERY_MAX,
                            delay,
                        ),
                        false,
                    )
                    .await;
                    let cancelled = tokio::select! {
                        biased;
                        _ = self.wait_for_turn_cancel(&key, generation) => true,
                        _ = tokio::time::sleep(delay) => false,
                    };
                    if cancelled || self.turn_was_cancelled(&key, generation).await {
                        self.emit_goal_plan(session_id, session, false).await;
                        return Ok(acp::PromptResponse::new(acp::StopReason::Cancelled));
                    }
                    continue;
                }
                let will_continue = response.is_ok()
                    && response
                        .as_ref()
                        .is_ok_and(|r| r.stop_reason != acp::StopReason::Cancelled)
                    && turn_permit.is_some()
                    && report.can_advance;
                self.emit_goal_plan(session_id, session, will_continue)
                    .await;
                self.emit_goal_report(
                    session_id,
                    session,
                    report.text,
                    will_continue,
                    will_continue && report.routine_progress,
                    &mut last_report,
                )
                .await;
                let response = response?;
                if response.stop_reason == acp::StopReason::Cancelled
                    || self.turn_was_cancelled(&key, generation).await
                {
                    return Ok(acp::PromptResponse::new(acp::StopReason::Cancelled));
                }
                if !self.sessions.lock().await.contains_key(&key) {
                    return Ok(response);
                }
                if turn_permit.is_none() {
                    return Ok(response);
                }
            }
        }
        let applied = crate::goal::apply_session_goal(session, op)
            .await
            .map_err(|error| acp::Error::internal_error().data(error.to_string()))?;
        {
            let mut goals = self.goals.lock().await;
            if let Some(goal) = applied.next.clone() {
                goals.insert(key.clone(), goal);
            } else {
                goals.remove(&key);
            }
        }
        if let Some(reply) = applied.reply {
            self.emit_goal_status(
                session_id,
                language.legacy_reply(applied.next.as_ref(), &reply),
            )
            .await;
        }
        if let Some(model_prompt) = applied.model_prompt {
            let permit = turn_permit
                .take()
                .ok_or_else(|| acp::Error::invalid_params().data("goal turn lost its permit"))?;
            let (result, returned) = self
                .stream_turn(
                    session_id,
                    session,
                    &model_prompt,
                    &[],
                    generation,
                    permit,
                    observation,
                    None,
                    None,
                    None,
                    false,
                    None,
                )
                .await;
            *turn_permit = returned;
            return result;
        }
        Ok(acp::PromptResponse::new(acp::StopReason::EndTurn))
    }

    async fn emit_goal_report(
        &self,
        session_id: &acp::SessionId,
        session: &AgentSession,
        report: String,
        mark_active_in_progress: bool,
        routine_progress: bool,
        previous: &mut String,
    ) {
        if report != *previous {
            self.emit_goal_status_for_session(
                session_id,
                session,
                &report,
                mark_active_in_progress,
                if routine_progress {
                    GoalStatusPresentation::Progress
                } else {
                    GoalStatusPresentation::Summary
                },
            )
            .await;
            *previous = report;
        }
    }

    /// Typed goal commands are the Core DTOs; writes wait behind the turn queue.
    /// No method here ticks: a slice starts only from the user's `/goal resume`.
    pub(super) async fn handle_goal_command(
        &self,
        args: &acp::ExtRequest,
    ) -> acp::Result<acp::ExtResponse> {
        use aster_core::goal_control as goal;
        enum Command {
            Definition(goal::GoalDefinitionCommandV1),
            Plan(goal::GoalPlanCommandV1),
            Control(goal::GoalControlCommandV1),
            Wait(goal::GoalWaitCommandV1),
            State,
        }
        fn parse<T: serde::de::DeserializeOwned>(params: &str) -> acp::Result<T> {
            serde_json::from_str(params)
                .map_err(|error| acp::Error::invalid_params().data(error.to_string()))
        }
        let params = args.params.get();
        let (session_id, command) = match args.method.as_ref() {
            "aster/goal/definition" => {
                let command: goal::GoalDefinitionCommandV1 = parse(params)?;
                (command.session_id.clone(), Command::Definition(command))
            }
            "aster/goal/plan" => {
                let command: goal::GoalPlanCommandV1 = parse(params)?;
                (command.session_id.clone(), Command::Plan(command))
            }
            "aster/goal/control" => {
                let command: goal::GoalControlCommandV1 = parse(params)?;
                (command.session_id.clone(), Command::Control(command))
            }
            "aster/goal/wait" => {
                let command: goal::GoalWaitCommandV1 = parse(params)?;
                (command.session_id.clone(), Command::Wait(command))
            }
            _ => {
                let request: crate::goal::GoalStateRequest = parse(params)?;
                (request.session_id, Command::State)
            }
        };
        let (session, turn_queue) = self
            .sessions
            .lock()
            .await
            .get(&session_id)
            .map(|live| (Arc::clone(&live.session), Arc::clone(&live.turn_queue)))
            .ok_or_else(|| acp::Error::resource_not_found(None))?;
        if session.is_closed() {
            return Err(acp::Error::resource_not_found(None));
        }
        fn reply<T: serde::Serialize>(
            result: aster_core::error::Result<T>,
        ) -> acp::Result<Box<serde_json::value::RawValue>> {
            let value = result.map_err(|error| core_error_to_acp(&error, GoalLanguage::English))?;
            serde_json::value::to_raw_value(&value)
                .map_err(|error| acp::Error::internal_error().data(error.to_string()))
        }
        let writes = !matches!(command, Command::State);
        let _turn_permit = if writes {
            Some(
                turn_queue
                    .acquire_owned()
                    .await
                    .ok_or_else(|| acp::Error::invalid_params().data("goal queue is full"))?,
            )
        } else {
            None
        };
        let raw = match command {
            Command::Definition(command) => reply(session.apply_goal_definition(command)),
            Command::Plan(command) => reply(session.apply_goal_plan(command)),
            Command::Control(command) => reply(session.apply_goal_control(command)),
            Command::Wait(command) => reply(session.apply_goal_wait(command)),
            // A policy session's create command needs the digest its Run admitted.
            Command::State => {
                let definition = session
                    .goal_definition()
                    .map_err(|error| acp::Error::invalid_params().data(error.to_string()))?;
                let tick = match definition.as_ref() {
                    Some(definition) if definition.state != goal::GoalState::Cancelled => {
                        // Preview the exact captured revision. Concurrent writes cause refusal, not a mixed snapshot.
                        let command = goal::GoalControlCommandV1 {
                            kind: goal::GoalCommandKindV1::Tick,
                            operation_id: format!("state-preview-{}", uuid::Uuid::new_v4()),
                            goal_id: definition.binding.goal_id.clone(),
                            session_id: definition.binding.session_id.clone(),
                            workspace: definition.binding.workspace.clone(),
                            work_policy_digest: definition.binding.work_policy_digest.clone(),
                            expected_goal_revision: definition.binding.goal_revision,
                            expected_plan_revision: definition.plan_revision,
                            expected_goal_sequence: definition.goal_sequence,
                        };
                        Some(session.preview_goal_tick(&command).await.map_err(|error| {
                            acp::Error::invalid_params().data(error.to_string())
                        })?)
                    }
                    _ => None,
                };
                reply(Ok(serde_json::json!({
                    "definition": definition,
                    "work_policy_digest": session.work_policy_digest().map_err(|error| acp::Error::invalid_params().data(error.to_string()))?,
                    "tick": tick,
                })))
            }
        }?;
        if writes {
            self.goals.lock().await.remove(&session_id);
            let acp_session_id = acp::SessionId::new(session_id);
            self.emit_goal_plan(&acp_session_id, &session, false).await;
        }
        Ok(acp::ExtResponse::new(raw.into()))
    }
}

const GOAL_TRANSIENT_RECOVERY_MAX: u32 = 3;

fn goal_transient_recovery_delay(attempt: u32) -> Duration {
    let shift = attempt.saturating_sub(1).min(2);
    Duration::from_secs(5_u64.saturating_mul(1_u64 << shift))
}

fn goal_transient_recovery_notice(
    language: GoalLanguage,
    attempt: u32,
    max_attempts: u32,
    delay: Duration,
) -> String {
    let secs = delay.as_secs().max(1);
    match language {
        GoalLanguage::Chinese => format!(
            "\n遇到瞬时网络或模型服务中断，{secs} 秒后自动续跑（第 {attempt}/{max_attempts} 次）…\n"
        ),
        GoalLanguage::English | GoalLanguage::UiEnglish => format!(
            "\nTransient network or provider error interrupted this step; retrying automatically ({attempt}/{max_attempts}) in {secs}s…\n"
        ),
    }
}
