use super::*;

pub(super) fn admit_settled_memory(
    parts: &FactSession,
    prompt: &str,
    mapped: &std::result::Result<AgentResult, anyhow::Error>,
) -> Option<crate::memory::MemoryExtractionTicket> {
    let result = mapped.as_ref().ok()?;
    let surface = parts.surface.as_ref()?;
    surface.agent.admit_fact_memory_extraction(
        prompt,
        &result.text,
        &surface.session_id,
        &surface.cancel,
    )
}

pub(super) async fn extract_admitted_memory(
    parts: &FactSession,
    prompt: &str,
    mapped: &std::result::Result<AgentResult, anyhow::Error>,
    ticket: crate::memory::MemoryExtractionTicket,
    save_usage: bool,
) {
    let Ok(result) = mapped else {
        return;
    };
    extract_admitted_memory_text(parts, prompt, &result.text, ticket, save_usage).await;
}

pub(super) async fn extract_admitted_memory_text(
    parts: &FactSession,
    prompt: &str,
    response_text: &str,
    mut ticket: crate::memory::MemoryExtractionTicket,
    save_usage: bool,
) {
    let Some(surface) = parts.surface.as_ref() else {
        return;
    };
    let previous_usage = if save_usage {
        surface
            .persistence
            .as_ref()
            .map(|persistence| (persistence, persistence.usage_total()))
    } else {
        None
    };
    surface
        .agent
        .finish_admitted_fact_extraction(
            prompt,
            response_text,
            &surface.session_id,
            &surface.cancel,
            &mut ticket,
        )
        .await;
    if let Some((persistence, previous)) = previous_usage {
        if persistence.usage_total() != previous {
            // A reported call still counts when later retention is cancelled.
            persistence.auto_save_if_enabled().await;
        }
    }
}

/// Drain the recall telemetry the actor parked on the surface and emit it
/// while the worker owns the host channel — always before `End`, never from
/// inside the state machine. Returns the drained batches so post-turn usage
/// telemetry can consume the same recalled set.
pub(super) async fn emit_memory_telemetry(
    tx: &mpsc::Sender<AgentEvent>,
    parts: &FactSession,
    cancellation: Option<&tokio_util::sync::CancellationToken>,
) -> Vec<crate::fact_control::MemoryTelemetryBatch> {
    let Some(surface) = parts.surface.as_ref() else {
        return Vec::new();
    };
    let batches = std::mem::take(
        &mut *surface
            .pending_memory_telemetry
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner),
    );
    for batch in &batches {
        let result_count = batch.items.len();
        for (memory_id, content, relevance) in batch.items.clone() {
            send_host_event(
                tx,
                AgentEvent::MemoryRecalled {
                    memory_id,
                    content,
                    relevance,
                },
                cancellation,
            )
            .await;
        }
        send_host_event(
            tx,
            AgentEvent::MemoriesSearched {
                query: Some(batch.query.clone()),
                tags: Vec::new(),
                result_count,
            },
            cancellation,
        )
        .await;
    }
    batches
}

/// Fire-and-forget lexical usage telemetry for the turn's recalled memories.
///
/// Runs on a detached task after the turn settled: store round-trips never
/// delay `End`, and the recorder itself traces every error.
pub(super) fn spawn_recalled_memory_usage(
    parts: &FactSession,
    batches: Vec<crate::fact_control::MemoryTelemetryBatch>,
    mapped: &std::result::Result<AgentResult, anyhow::Error>,
) {
    let Some(surface) = parts.surface.as_ref() else {
        return;
    };
    let Ok(result) = mapped else {
        return;
    };
    let recalled: Vec<(String, String, f32)> = batches
        .iter()
        .flat_map(|batch| batch.items.iter().cloned())
        .collect();
    if recalled.is_empty() || result.text.trim().is_empty() {
        return;
    }
    let agent = surface.agent.clone();
    let final_text = result.text.clone();
    tokio::spawn(async move {
        agent
            .record_recalled_memory_usage(&recalled, &final_text)
            .await;
    });
}

// Cancellation ends host observation, never original execution ownership.
// A ready send keeps its place in the bounded FIFO; a full send is abandoned
// only after the same Run cancellation. Authoritative terminal/control events
// are retained by their caller before this best-effort host projection.
pub(super) async fn send_host_event(
    tx: &mpsc::Sender<AgentEvent>,
    event: AgentEvent,
    cancellation: Option<&tokio_util::sync::CancellationToken>,
) -> bool {
    if let Some(cancellation) = cancellation {
        tokio::select! {
            biased;
            sent = tx.send(event) => sent.is_ok(),
            _ = cancellation.cancelled() => false,
        }
    } else {
        tx.send(event).await.is_ok()
    }
}

pub(super) async fn emit_interactive_host_event(
    surface: &crate::fact_control::SessionSurface,
    event: AgentEvent,
) -> bool {
    // A host can wait indefinitely for input after the confirmed generation.
    if matches!(
        &event,
        AgentEvent::ConfirmationRequired { .. } | AgentEvent::UserQuestion { .. }
    ) {
        if let Some(persistence) = surface
            .persistence
            .as_ref()
            .filter(|persistence| persistence.has_unsaved_usage())
        {
            persistence.auto_save_if_enabled().await;
        }
    }
    if let AgentEvent::TaskUpdated { tasks, .. } = &event {
        if let Some(persistence) = &surface.persistence {
            persistence.replace_tasks(tasks.clone());
        }
    }
    if let (Some(store), Some(run_id)) = (&surface.run_store, &surface.run_id) {
        store.record_event(run_id, event.clone()).await;
    }
    if let Some(sender) = &surface.events {
        send_host_event(sender, event, Some(&surface.cancel)).await
    } else {
        false
    }
}

pub(super) fn published_event(finish: Option<&TurnFinish>, event: AgentEvent) -> AgentEvent {
    match finish.and_then(|turn| turn.security.as_deref()) {
        Some(provider) => crate::security::sanitize_agent_event(provider, &event),
        None => event,
    }
}

pub(super) async fn emit_gated(
    tx: &mpsc::Sender<AgentEvent>,
    settled: &anyhow::Result<aster_effect::Settlement<aster_effect::CodingView>>,
    mapped: &std::result::Result<AgentResult, anyhow::Error>,
    streamed_text: bool,
    publication: run_admission::OriginalPublicationKind,
    run_id: &str,
    cancellation: Option<&tokio_util::sync::CancellationToken>,
    finish: Option<&TurnFinish>,
) {
    if let Err(error) = mapped {
        let event = published_event(finish, AgentEvent::execution_error(error));
        if !streamed_text && matches!(event, AgentEvent::PriorVerificationPending { .. }) {
            if let Some(text) = settled
                .as_ref()
                .ok()
                .and_then(|settlement| settlement.view.assistant.clone())
            {
                send_host_event(
                    tx,
                    published_event(finish, AgentEvent::TextDelta { text }),
                    cancellation,
                )
                .await;
            }
        }
        send_host_event(tx, event, cancellation).await;
        return;
    }
    // Only the original sealed publication can authorize a successful End.
    // Cancellation is an existing Error-frame diagnostic; RunStatus remains
    // the typed status authority. Preserve a real mapped error above rather
    // than replacing it with this clean-cancellation diagnostic.
    let error = match publication {
        run_admission::OriginalPublicationKind::End => {
            emit_settled_to_host(
                tx,
                settled,
                mapped.as_ref().ok(),
                streamed_text,
                cancellation,
                finish,
            )
            .await;
            return;
        }
        run_admission::OriginalPublicationKind::Cancelled => {
            CodeError::run_cancelled(run_id.to_owned())
        }
        _ => CodeError::Session(format!(
            "Original publication for Run '{run_id}' does not authorize successful End"
        )),
    };
    send_host_event(
        tx,
        published_event(
            finish,
            AgentEvent::Error {
                message: error.to_string(),
            },
        ),
        cancellation,
    )
    .await;
}

#[cfg(test)]
pub(super) async fn emit_settled(
    tx: &mpsc::Sender<AgentEvent>,
    settled: &anyhow::Result<aster_effect::Settlement<aster_effect::CodingView>>,
    mapped: Option<&AgentResult>,
    streamed_text: bool,
) {
    emit_settled_to_host(tx, settled, mapped, streamed_text, None, None).await;
}

pub(super) async fn emit_settled_to_host(
    tx: &mpsc::Sender<AgentEvent>,
    settled: &anyhow::Result<aster_effect::Settlement<aster_effect::CodingView>>,
    mapped: Option<&AgentResult>,
    streamed_text: bool,
    cancellation: Option<&tokio_util::sync::CancellationToken>,
    finish: Option<&TurnFinish>,
) {
    match settled {
        Ok(settled) => {
            let text = settled.view.assistant.clone().unwrap_or_default();
            // The streamed deltas already carried this text to the host; the
            // settled replay only adds the End marker. Re-sending the full
            // text as another delta duplicated every message.
            if !streamed_text {
                send_host_event(
                    tx,
                    published_event(finish, AgentEvent::TextDelta { text: text.clone() }),
                    cancellation,
                )
                .await;
            }
            // The gate already merged the turn's real verification reports
            // into the mapped result; the End marker must carry them (an
            // empty summary hid Verified/Waived outcomes from every client).
            let verification_summary = match mapped {
                Some(result) => crate::verification::VerificationSummary::from_reports(
                    &result.verification_reports,
                ),
                None => crate::verification::VerificationSummary::from_reports(&[]),
            };
            send_host_event(
                tx,
                published_event(
                    finish,
                    AgentEvent::End {
                        text,
                        usage: mapped
                            .map(|result| result.usage.clone())
                            .unwrap_or_default(),
                        verification_summary: Box::new(verification_summary),
                        completion_terminal: mapped
                            .map(|result| result.completion.clone())
                            .unwrap_or_default(),
                        forced_stop: mapped.and_then(|result| result.forced_stop),
                        meta: finish.and_then(TurnFinish::response_meta),
                    },
                ),
                cancellation,
            )
            .await;
        }
        Err(error) => {
            send_host_event(
                tx,
                published_event(
                    finish,
                    AgentEvent::Error {
                        message: error.to_string(),
                    },
                ),
                cancellation,
            )
            .await;
        }
    }
}
