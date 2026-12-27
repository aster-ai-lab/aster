//! Drive one admitted Core Run for either interactive or unattended attendance.
//! Admission, host retries and response mapping stay with the caller.

use super::*;

pub(super) const PUBLIC_JOIN_GRACE: std::time::Duration = std::time::Duration::from_millis(200);

pub(super) struct AttemptCompletion {
    pub(super) state: TurnState,
    pub(super) join_failure: Option<String>,
    pub(super) turn_permit: OwnedMutexGuard<()>,
    pub(super) events_drained: std::time::Duration,
    pub(super) drain_started: std::time::Instant,
}

pub(super) enum AttemptDrive {
    Ended(AttemptCompletion),
    Cancelled(acp::Result<acp::PromptResponse>),
    DeadlineExceeded,
}

impl AsterCodeAgent {
    /// Drain and join an already admitted Run. The synchronous event hook is
    /// for attendance-specific accounting; event delivery itself stays shared.
    #[allow(clippy::too_many_arguments)]
    pub(super) async fn drive_attempt<F>(
        &self,
        session_id: &acp::SessionId,
        session: &AgentSession,
        stream: aster_core::AgentRunStream,
        generation: u64,
        turn_permit: OwnedMutexGuard<()>,
        observation: Option<&crate::run_observation::Binding>,
        remaining: Option<std::time::Duration>,
        mut note_event: F,
    ) -> AttemptDrive
    where
        F: FnMut(&AgentEvent),
    {
        let run = stream.run;
        let mut state = TurnState {
            observer: run.clone().and_then(|run| {
                observation.map(|binding| {
                    crate::run_observation::Observer::new(run, session_id.0.to_string(), binding)
                })
            }),
            ..TurnState::default()
        };
        let mut rx = stream.events;
        let mut join = stream.worker;
        let session_key = session_id.0.to_string();
        let drain_started = std::time::Instant::now();
        let deadline = remaining.map(|duration| tokio::time::Instant::now() + duration);
        let drain = async {
            self.emit_run_observation(
                state
                    .observer
                    .as_mut()
                    .and_then(|observer| observer.opened()),
            )
            .await;
            let mut completed_join: Option<Result<(), tokio::task::JoinError>> = None;
            loop {
                if let Some(res) = completed_join.take() {
                    while let Ok(ev) = rx.try_recv() {
                        if matches!(
                            ev,
                            AgentEvent::ConfirmationRequired { .. }
                                | AgentEvent::UserQuestion { .. }
                        ) {
                            continue;
                        }
                        note_event(&ev);
                        self.handle_event(session_id, session, &mut state, ev).await;
                    }
                    if self.turn_was_cancelled(&session_key, generation).await {
                        return None;
                    }
                    return Some((res, drain_started.elapsed()));
                }
                tokio::select! {
                    biased;
                    event = rx.recv() => match event {
                        Some(event) => {
                            note_event(&event);
                            let interactive_tool = match &event {
                                AgentEvent::ConfirmationRequired {
                                    tool_id, tool_name, ..
                                } => Some((tool_id.clone(), tool_name.clone())),
                                _ => None,
                            };
                            let interactive = matches!(
                                event,
                                AgentEvent::ConfirmationRequired { .. }
                                    | AgentEvent::UserQuestion { .. }
                            );
                            if interactive && run.is_some() {
                                // Interactive waits (permission/question/form) can block
                                // while Core times out or the session closes. Only abort the
                                // wait once Core's worker has exited AND the event stream
                                // drains briefly or delivers a terminal event.
                                let exited_trailing = tokio::select! {
                                    biased;
                                    _ = self.handle_event(session_id, session, &mut state, event) => None,
                                    trailing = async {
                                        if completed_join.is_none() {
                                            completed_join = Some((&mut join).await);
                                        }
                                        let mut buffered = Vec::new();
                                        // Bounded trailing drain so a detached subagent holding
                                        // `tx` open cannot hang after the parent worker exits.
                                        let drain_deadline = tokio::time::Instant::now()
                                            + std::time::Duration::from_millis(50);
                                        loop {
                                            let next = tokio::time::timeout_at(
                                                drain_deadline,
                                                rx.recv(),
                                            )
                                            .await;
                                            let Ok(Some(ev)) = next else {
                                                break;
                                            };
                                            let is_terminal = matches!(
                                                ev,
                                                AgentEvent::End { .. }
                                                    | AgentEvent::Error { .. }
                                                    | AgentEvent::RunCloseBlocked { .. }
                                                    | AgentEvent::PriorVerificationPending { .. }
                                                    | AgentEvent::FactLogByteLimit { .. }
                                                    | AgentEvent::FactStoreUnavailable { .. }
                                                    | AgentEvent::ToolEffectUnresolved { .. }
                                            );
                                            buffered.push(ev);
                                            if is_terminal {
                                                break;
                                            }
                                        }
                                        buffered
                                    } => Some(trailing),
                                };
                                if let Some(trailing) = exited_trailing {
                                    let mut closed_interactive_tool = false;
                                    for ev in trailing {
                                        if matches!(
                                            ev,
                                            AgentEvent::ConfirmationRequired { .. }
                                                | AgentEvent::UserQuestion { .. }
                                        ) {
                                            continue;
                                        }
                                        if let Some((ref tid, _)) = interactive_tool {
                                            if matches!(
                                                &ev,
                                                AgentEvent::ToolEnd { id, .. } if id == tid
                                            ) || matches!(
                                                &ev,
                                                AgentEvent::PermissionDenied { tool_id, .. } if tool_id == tid
                                            ) {
                                                closed_interactive_tool = true;
                                            }
                                        }
                                        note_event(&ev);
                                        self.handle_event(session_id, session, &mut state, ev).await;
                                    }
                                    // Close any in-progress tool card opened for an aborted
                                    // ConfirmationRequired so the host UI does not keep a zombie row.
                                    if let Some((tid, tname)) =
                                        interactive_tool.filter(|_| !closed_interactive_tool)
                                    {
                                        self.emit_tool_call_completed(
                                            session_id,
                                            &tid,
                                            &tname,
                                            None,
                                            "cancelled before confirmation",
                                            1,
                                            None,
                                        )
                                        .await;
                                    }
                                    if self.turn_was_cancelled(&session_key, generation).await {
                                        return None;
                                    }
                                    let res = completed_join.take().unwrap_or(Ok(()));
                                    return Some((res, drain_started.elapsed()));
                                }
                            } else {
                                self.handle_event(session_id, session, &mut state, event).await;
                            }
                            // A question handler can cancel this generation
                            // before this drain yields back to select.
                            if self.turn_was_cancelled(&session_key, generation).await {
                                return None;
                            }
                        }
                        None => {
                            let events_drained = drain_started.elapsed();
                            if state.run_close_blocked {
                                // A blocked close deliberately retains the session lease.
                                return Some((Ok(()), events_drained));
                            }
                            let res = match completed_join.take() {
                                Some(res) => res,
                                // Error delivery can precede lease retirement. Allow the
                                // guardian to settle before admitting a follow-up prompt,
                                // without waiting indefinitely on a retained owner.
                                None if state.turn_failure.is_some() => {
                                    tokio::time::timeout(PUBLIC_JOIN_GRACE, &mut join)
                                        .await
                                        .unwrap_or(Ok(()))
                                }
                                None => (&mut join).await,
                            };
                            return Some((res, events_drained));
                        }
                    },
                    result = &mut join, if completed_join.is_none() => {
                        return Some((result, drain_started.elapsed()));
                    }
                }
            }
        };
        let session_cancel = session.session_cancel_token();
        let result = tokio::select! {
            biased;
            _ = self.wait_for_turn_cancel(&session_key, generation) => None,
            _ = session_cancel.cancelled() => None,
            _ = async {
                match deadline {
                    Some(deadline) if deadline > tokio::time::Instant::now() => {
                        tokio::time::sleep_until(deadline).await;
                    }
                    Some(_) => {}
                    None => std::future::pending::<()>().await,
                }
            } => {
                tracing::warn!("unattended deadline reached; cancelling the original run");
                if let Some(run) = run.clone() {
                    // The exact Run can finish its cooperative cleanup after the
                    // host publishes the deadline, with the turn permit still held.
                    tokio::spawn(async move { run.cancel().await });
                } else {
                    let _ = tokio::time::timeout(
                        crate::turn_cancel::CANCEL_ABORT_GRACE,
                        session.cancel(),
                    )
                    .await;
                }
                self.settle_public_join(join, turn_permit).await;
                return AttemptDrive::DeadlineExceeded;
            }
            result = drain => result,
        };
        let Some((joined, events_drained)) = result else {
            if let Some(run) = &run {
                run.cancel().await;
            }
            return AttemptDrive::Cancelled(
                self.leave_cancelled_turn(session_id, session, &mut state, rx, join, turn_permit)
                    .await,
            );
        };
        let join_failure = joined.err().map(worker_join_failure);
        if let (Some(message), None) = (&join_failure, &state.turn_failure) {
            tracing::error!(
                session = %session_id.0,
                detail = %message,
                "turn worker died without a terminal event"
            );
        }
        settle_attempt_state(&mut state, join_failure.as_deref());
        if !state.subagent_started_ms.is_empty() {
            let tracked_session = self
                .sessions
                .lock()
                .await
                .get(&session_key)
                .map(|live| Arc::clone(&live.session));
            if let Some(session) = tracked_session {
                let child_state = TurnState {
                    subagent_started_ms: std::mem::take(&mut state.subagent_started_ms),
                    child_progress: std::mem::take(&mut state.child_progress),
                    subagent_parent_tool: std::mem::take(&mut state.subagent_parent_tool),
                    ..TurnState::default()
                };
                self.continue_subagent_events(session_id.clone(), session, child_state, rx);
            }
        }
        AttemptDrive::Ended(AttemptCompletion {
            state,
            join_failure,
            turn_permit,
            events_drained,
            drain_started,
        })
    }

    /// Publish the terminal payload at the caller's existing ordering point.
    pub(super) async fn publish_attempt_outcome(
        &self,
        session_id: &acp::SessionId,
        state: &mut TurnState,
    ) {
        if let Some(outcome) = state.end_outcome.take() {
            self.emit_turn_outcome(session_id, outcome).await;
        }
    }
}

/// Settle EOF and worker failure without treating either as a clean EndTurn.
/// An explicit Core error remains more specific than the subsequent join error.
pub(super) fn settle_attempt_state(state: &mut TurnState, join_failure: Option<&str>) {
    if let (Some(message), None) = (join_failure, &state.turn_failure) {
        state.turn_failure = Some(message.to_owned());
    }
    if state.turn_failure.is_none() && state.end_text.is_none() {
        state.turn_failure = Some("turn worker exited without a terminal event".into());
    }
}
