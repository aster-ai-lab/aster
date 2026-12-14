//! Model calls for one fact-log turn: governed response, framing, waits, and usage.

use super::*;

pub(super) fn run_execution_control(
    surface: &SessionSurface,
    facts: &[aster_effect::Fact],
) -> Result<Option<receipts::ExecutionControl>, ActorError> {
    let threshold = surface.agent.duplicate_tool_threshold();
    if surface.agent.is_child_run() {
        return Ok(receipts::child_execution_control(facts, threshold));
    }
    let Some(run_id) = surface.run_id.as_deref() else {
        return Ok(None);
    };
    let binding = surface
        .agent
        .checkpoint_capability_binding()
        .ok_or_else(|| {
            ActorError::Schema(
                "tool_effect_admission_missing: original Run has no capability binding".into(),
            )
        })?;
    let digest =
        crate::content_digest::digest_json("aster.code.tool-admission-binding.v1", binding)
            .map_err(|error| ActorError::Schema(error.to_string()))?;
    Ok(receipts::execution_control(
        facts,
        &thread_for_session(&surface.session_id),
        run_id,
        &digest,
        threshold,
    ))
}

pub(super) fn interrupted_response() -> crate::llm::LlmResponse {
    crate::llm::LlmResponse {
        message: Message::assistant("(Response interrupted by the user.)"),
        usage: crate::llm::TokenUsage::default(),
        stop_reason: Some("cancelled".to_string()),
        token_logprobs: Vec::new(),
        meta: None,
    }
}

pub(super) async fn complete_detached(
    client: Arc<dyn LlmClient>,
    messages: &[Message],
    system: Option<&str>,
    tools: &[ToolDefinition],
    cancel: tokio_util::sync::CancellationToken,
) -> Result<crate::llm::LlmResponse, ActorError> {
    if cancel.is_cancelled() {
        return Ok(interrupted_response());
    }
    let attempt = cancel.child_token();
    let _request_on_drop = attempt.clone().drop_guard();
    let stream = tokio::select! {
        biased;
        _ = cancel.cancelled() => return Ok(interrupted_response()),
        result = client.complete_streaming(messages, system, tools, attempt.clone()) => result,
    };
    match stream {
        Ok(mut events) => {
            loop {
                let event = tokio::select! {
                    biased;
                    _ = cancel.cancelled() => return Ok(interrupted_response()),
                    _ = attempt.cancelled() => {
                        return Err(ActorError::Handler {
                            key: "infer".into(),
                            message: "LLM call timed out".into(),
                        });
                    }
                    event = events.recv() => match event {
                        Some(event) => event,
                        None => break,
                    },
                };
                if let crate::llm::StreamEvent::Done(response) = event {
                    return Ok(response);
                }
            }
            if cancel.is_cancelled() {
                return Ok(interrupted_response());
            }
            if let Some(error) = client.take_last_stream_error() {
                return Err(model_error(error));
            }
            Err(ActorError::Handler {
                key: "infer".into(),
                message: "stream ended before a response".into(),
            })
        }
        Err(error) => {
            let failure = model_error(error);
            if matches!(
                failure,
                ActorError::Defect(_)
                    | ActorError::ContextOverflow(_)
                    | ActorError::TokenizationFailure(_)
            ) || !client.has_distinct_non_streaming_fallback()
            {
                return Err(failure);
            }
            tokio::select! {
                biased;
                _ = cancel.cancelled() => Ok(interrupted_response()),
                result = client.complete_cancellable(messages, system, tools, attempt.clone()) => {
                    result.map_err(model_error)
                }
            }
        }
    }
}

pub(crate) fn model_error(error: anyhow::Error) -> ActorError {
    // Frozen presentation and evidence invariants cannot recover by asking
    // the same provider again with the same request.
    if error.is::<crate::tools::ToolPresentationError>()
        || error.is::<crate::harness_evidence::HarnessEvidenceError>()
    {
        return ActorError::Defect(error.to_string());
    }
    // Host admission refusal is terminal for this attempt. Preserve the
    // existing fold policy: only the typed denial uses its non-retryable lane.
    if let Some(denial @ crate::error::CodeError::BudgetExhausted { .. }) =
        error.downcast_ref::<crate::error::CodeError>()
    {
        return ActorError::Defect(denial.to_string());
    }
    if let Some(message) = crate::llm::context_overflow_llm_error_message(&error) {
        return ActorError::ContextOverflow(message.to_string());
    }
    if let Some(message) = crate::llm::tokenization_failure_llm_error_message(&error) {
        return ActorError::TokenizationFailure(message.to_string());
    }
    if let Some(message) = crate::llm::non_retryable_llm_error_message(&error) {
        return ActorError::Defect(message.to_string());
    }
    ActorError::Handler {
        key: "infer".into(),
        message: error.to_string(),
    }
}

pub(super) struct PresentedTools {
    pub(super) definitions: Vec<ToolDefinition>,
    pub(super) application: crate::harness_evidence::ModelPresentationApplicationV1,
}

#[derive(Clone, Copy)]
pub(super) struct ExecutionDeadline {
    pub(super) at: tokio::time::Instant,
    pub(super) started_at: std::time::Instant,
    pub(super) limit: Option<std::time::Duration>,
}

#[expect(
    clippy::too_many_arguments,
    reason = "internal helper threads execution deadline alongside call context"
)]
pub(super) async fn model_response(
    client: Arc<dyn LlmClient>,
    messages: Vec<Message>,
    system: Option<String>,
    tools: PresentedTools,
    surface: Option<SessionSurface>,
    host_cancel: tokio_util::sync::CancellationToken,
    original_model: Option<crate::agent_api::OriginalModelCallPort>,
    execution_deadline: Option<ExecutionDeadline>,
) -> Result<crate::llm::LlmResponse, ActorError> {
    if let Some(original) = original_model {
        let surface = surface.as_ref().ok_or_else(|| {
            ActorError::Defect("original model requires its original parent surface".into())
        })?;
        return governed_model_response(
            client,
            messages,
            system,
            tools,
            surface,
            original,
            execution_deadline,
        )
        .await;
    }
    let work = async {
        let tools = tools.definitions;
        let Some(surface) = surface else {
            return complete_detached(client, &messages, system.as_deref(), &tools, host_cancel)
                .await;
        };
        // A child run's scoped client admits each call against the parent
        // session's budget.
        if !surface.agent.is_child_run() {
            surface
                .agent
                .fact_budget_gate(&surface.session_id, &surface.cancel)
                .await
                .map_err(|error| ActorError::Defect(error.to_string()))?;
        }
        if surface.cancel.is_cancelled() {
            return Ok(interrupted_response());
        }
        // The provider read runs on its own task. A stalled socket poll must not
        // pin the deadline to that worker: aborting the task is what lets the
        // fold retry the attempt. Host cancellation aborts that task immediately
        // and is not a retryable provider failure.
        //
        // The configured API timeout is the quiet gap, not a wall clock around a
        // live stream. Each stream event starts that gap over. Silence, including
        // a non-streaming read that never returns, still aborts the worker.
        let idle = surface.agent.llm_api_timeout();
        let cancel = surface.cancel.clone();
        let attempt = surface.cancel.child_token();
        let attempt_for_task = attempt.clone();
        let activity = Arc::new(tokio::sync::Notify::new());
        let activity_for_task = Arc::clone(&activity);
        let retry_observer = crate::retry::current_retry_observer();
        let handle = tokio::spawn(crate::retry::maybe_with_retry_observer(
            retry_observer,
            async move {
                read_model_response(
                    client.as_ref(),
                    &messages,
                    system.as_deref(),
                    &tools,
                    &surface,
                    &attempt_for_task,
                    activity_for_task.as_ref(),
                )
                .await
            },
        ));
        // A caller may drop this future (the run deadline does); the provider
        // read must not outlive it.
        let _abort_on_drop = AbortOnDrop(handle.abort_handle());
        await_model_task_with_idle(handle, &cancel, &attempt, activity.as_ref(), idle).await
    };
    match execution_deadline {
        Some(deadline) => tokio::time::timeout_at(deadline.at, work)
            .await
            .unwrap_or_else(|_| Err(execution_timeout(deadline.started_at, deadline.limit))),
        None => work.await,
    }
}

async fn governed_model_response(
    client: Arc<dyn LlmClient>,
    messages: Vec<Message>,
    system: Option<String>,
    tools: PresentedTools,
    surface: &SessionSurface,
    original: crate::agent_api::OriginalModelCallPort,
    execution_deadline: Option<ExecutionDeadline>,
) -> Result<LlmResponse, ActorError> {
    // This parent marker belongs to this response, including Done-only replies.
    surface.streamed_text.store(false, Ordering::Relaxed);
    // All fallible preparation, actual runtime lookup and owner checks occur
    // before the existing child is spawned. No fallback owner is constructed.
    let prepared = surface
        .agent
        .prepare_profiled_fact_model_call(
            &surface.session_id,
            client,
            messages,
            system,
            tools.definitions,
            tools.application,
        )
        .map_err(|error| ActorError::Defect(error.to_string()))?;
    let runtime = tokio::runtime::Handle::try_current()
        .map_err(|error| ActorError::Defect(error.to_string()))?;
    let reserve = original.reserve_same_original_call(&surface.session_id);
    let reservation = match execution_deadline {
        Some(deadline) => tokio::time::timeout_at(deadline.at, reserve)
            .await
            .map_err(|_| execution_timeout(deadline.started_at, deadline.limit))?
            .map_err(|error| ActorError::Defect(error.to_string()))?,
        None => reserve
            .await
            .map_err(|error| ActorError::Defect(error.to_string()))?,
    };
    let attempt = surface.cancel.child_token();
    let _request_on_drop = attempt.clone().drop_guard();
    let accounting = Arc::new(crate::agent::FactModelAccountingObservation::default());
    let child_accounting = Arc::clone(&accounting);
    let child_attempt = attempt.clone();
    let (sender, mut frames) = tokio::sync::mpsc::channel(64);
    let (start, started) = tokio::sync::oneshot::channel();
    let retry_observer = crate::retry::current_retry_observer();
    let actual = runtime.spawn(crate::retry::maybe_with_retry_observer(
        retry_observer,
        async move {
            if started.await.is_err() {
                return Err(ActorError::Defect(
                    "original model start channel closed".into(),
                ));
            }
            prepared.run(sender, child_attempt, child_accounting).await
        },
    ));
    // No await between actual spawn, infallible install and original start.
    reservation.install_and_start(actual, attempt.clone(), Arc::clone(&accounting), start);

    let idle_limit = surface.agent.llm_api_timeout();
    let joined = original.wait_same_original_call();
    tokio::pin!(joined);
    let mut settled = None;
    let mut response = None;
    let mut closed = false;
    // The configured API timeout is the quiet gap between frames. A live
    // original call keeps its gap open. Dropping this parent receiver still
    // requests the same attempt; it does not abort the child.
    loop {
        if surface.cancel.is_cancelled() {
            return Ok(interrupted_response());
        }
        if closed && settled.is_some() {
            let result = settled
                .take()
                .ok_or_else(|| ActorError::Defect("missing actual model result".into()))?;
            result?;
            return response.ok_or_else(|| ActorError::Handler {
                key: "infer".into(),
                message: "stream ended before a response".into(),
            });
        }
        tokio::select! {
            biased;
            _ = surface.cancel.cancelled() => return Ok(interrupted_response()),
            frame = frames.recv(), if !closed => match frame {
                Some(frame) => {
                    if let Some(done) = project_model_frame(surface, frame, &accounting).await? {
                        response = Some(done);
                    }
                }
                None => closed = true,
            },
            result = &mut joined, if settled.is_none() => settled = Some(result),
            _ = async {
                match execution_deadline {
                    Some(deadline) => tokio::time::sleep_until(deadline.at).await,
                    None => std::future::pending().await,
                }
            }, if execution_deadline.is_some() => {
                // Checking max_execution_time_ms between frames avoids dropping
                // `project_model_frame` mid-await, which would leave projection
                // observation stuck in `Entered` -> `ModelCallJoin::Unproved`.
                if let Some(deadline) = execution_deadline {
                    return Err(execution_timeout(deadline.started_at, deadline.limit));
                }
            }
            _ = model_idle_sleep(idle_limit) => {
                let Some(idle_limit) = idle_limit else {
                    continue;
                };
                if let (Some(store), Some(run_id)) = (&surface.run_store, &surface.run_id) {
                    store
                        .record_provider_failure(
                            run_id,
                            crate::llm::RetryableProviderFailure::timeout(),
                        )
                        .await;
                }
                return Err(llm_idle_timeout_error(idle_limit));
            }
        }
    }
}

pub(super) async fn project_model_frame(
    surface: &SessionSurface,
    frame: crate::agent::FactModelFrame,
    accounting: &crate::agent::FactModelAccountingObservation,
) -> Result<Option<LlmResponse>, ActorError> {
    use crate::agent::{AgentEvent, FactModelFrame};
    let mut capability_digest = None;
    let mut usage = false;
    let event = match frame {
        FactModelFrame::ProviderFailure(failure) => {
            if let (Some(store), Some(run_id)) = (&surface.run_store, &surface.run_id) {
                match failure {
                    Some(failure) => store.record_provider_failure(run_id, failure).await,
                    None => store.clear_provider_failure(run_id).await,
                }
            }
            return Ok(None);
        }
        FactModelFrame::RawStream(crate::llm::StreamEvent::Done(response)) => {
            if let (Some(store), Some(run_id)) = (&surface.run_store, &surface.run_id) {
                store.clear_provider_failure(run_id).await;
            }
            record_usage(surface, &response);
            return Ok(Some(response));
        }
        FactModelFrame::RawStream(crate::llm::StreamEvent::TextDelta(text)) => {
            if !text.is_empty() {
                surface.streamed_text.store(true, Ordering::Relaxed);
            }
            AgentEvent::TextDelta { text }
        }
        FactModelFrame::RawStream(crate::llm::StreamEvent::ReasoningDelta(text))
            if !text.is_empty() =>
        {
            AgentEvent::ReasoningDelta { text }
        }
        FactModelFrame::RawStream(_) => return Ok(None),
        FactModelFrame::Capability {
            call_sequence,
            snapshot,
        } => {
            if surface
                .agent
                .fact_capability_is_current(&snapshot.snapshot_digest)
                .await
            {
                return Ok(None);
            }
            capability_digest = Some(snapshot.snapshot_digest.clone());
            AgentEvent::RunCapabilityBound {
                call_sequence,
                snapshot,
            }
        }
        FactModelFrame::Presentation(snapshot) => AgentEvent::ModelPresentationBound { snapshot },
        FactModelFrame::Input(snapshot) => AgentEvent::ModelInputBound { snapshot },
        FactModelFrame::Usage(snapshot) => {
            usage = true;
            AgentEvent::ModelUsageBound { snapshot }
        }
        FactModelFrame::Threshold(crate::budget::BudgetDecision::SoftLimit {
            resource,
            consumed,
            limit,
            message,
        }) => AgentEvent::BudgetThresholdHit {
            resource,
            kind: "soft".into(),
            consumed,
            limit,
            message,
        },
        FactModelFrame::Threshold(crate::budget::BudgetDecision::Deny { resource, reason }) => {
            AgentEvent::BudgetThresholdHit {
                resource,
                kind: "hard".into(),
                consumed: 0.0,
                limit: 0.0,
                message: Some(reason),
            }
        }
        FactModelFrame::Threshold(crate::budget::BudgetDecision::Allow) => return Ok(None),
    };
    let observed = if usage {
        &accounting.usage_projection
    } else {
        &accounting.last_projection
    };
    {
        let mut state = observed
            .lock()
            .map_err(|_| ActorError::Defect("poisoned model projection observation".into()))?;
        *state = crate::agent::FactProjectionObservation {
            _queued: true,
            ..Default::default()
        };
    }
    record_run_event_observed(surface, event, observed).await?;
    {
        let state = observed
            .lock()
            .map_err(|_| ActorError::Defect("poisoned model projection observation".into()))?;
        if !matches!(
            &state.store,
            crate::agent::FactStoreObservation::Returned(Some(_))
        ) {
            return Err(ActorError::Defect(
                "original model RunStore projection did not return Some".into(),
            ));
        }
        if matches!(
            &state.output,
            crate::agent::FactOutputObservation::Returned(Err(_))
        ) {
            return Err(ActorError::Defect(
                "original model public observation receiver closed".into(),
            ));
        }
    }
    if let Some(digest) = capability_digest {
        surface.agent.fact_capability_projected(digest).await;
    }
    Ok(None)
}

pub(super) async fn record_run_event_observed(
    surface: &SessionSurface,
    event: crate::agent::AgentEvent,
    observation: &Mutex<crate::agent::FactProjectionObservation>,
) -> Result<(), ActorError> {
    use crate::agent::{FactOutputObservation, FactStoreObservation};
    if let (Some(store), Some(run_id)) = (&surface.run_store, &surface.run_id) {
        observation
            .lock()
            .map_err(|_| ActorError::Defect("poisoned model projection observation".into()))?
            .store = FactStoreObservation::Entered;
        let returned = store.record_event(run_id, event.clone()).await;
        observation
            .lock()
            .map_err(|_| ActorError::Defect("poisoned model projection observation".into()))?
            .store = FactStoreObservation::Returned(returned.map(Box::new));
    } else {
        observation
            .lock()
            .map_err(|_| ActorError::Defect("poisoned model projection observation".into()))?
            .store = FactStoreObservation::NotConfigured;
    }
    if let Some(sender) = &surface.events {
        observation
            .lock()
            .map_err(|_| ActorError::Defect("poisoned model projection observation".into()))?
            .output = FactOutputObservation::Entered;
        // A losing send in select! has not enqueued the event. That differs
        // from dropping this projection without observing how the send ended.
        let output = tokio::select! {
            biased;
            returned = sender.send(event) => FactOutputObservation::Returned(returned.map_err(Box::new)),
            _ = surface.cancel.cancelled() => FactOutputObservation::CancelledBeforeEnqueue,
        };
        observation
            .lock()
            .map_err(|_| ActorError::Defect("poisoned model projection observation".into()))?
            .output = output;
    } else {
        observation
            .lock()
            .map_err(|_| ActorError::Defect("poisoned model projection observation".into()))?
            .output = FactOutputObservation::NotConfigured;
    }
    Ok(())
}

pub(super) async fn read_model_response(
    client: &dyn LlmClient,
    messages: &[Message],
    system: Option<&str>,
    tools: &[ToolDefinition],
    surface: &SessionSurface,
    attempt: &tokio_util::sync::CancellationToken,
    activity: &tokio::sync::Notify,
) -> Result<crate::llm::LlmResponse, ActorError> {
    // Delivery belongs to this response, including a non-streaming fallback.
    surface.streamed_text.store(false, Ordering::Relaxed);
    let (evidence_events, usage_binding) = surface
        .agent
        .fact_profiled_model_evidence(messages, system, tools)
        .await
        .map_err(model_error)?;
    for event in evidence_events {
        record_run_event(surface, event).await;
    }
    // A child run nobody listens to does not stream: a refused stream setup
    // would admit the same call twice through the fallback.
    if surface.agent.is_child_run() && surface.events.is_none() {
        let response = client
            .complete_cancellable(messages, system, tools, attempt.clone())
            .await
            .map_err(model_error)?;
        record_usage(surface, &response);
        record_model_usage_event(surface, usage_binding.as_ref(), &response).await;
        return Ok(response);
    }
    match client
        .complete_streaming(messages, system, tools, attempt.clone())
        .await
    {
        Ok(mut events) => {
            loop {
                let event = tokio::select! {
                    biased;
                    // Host cancellation is the parent of the attempt token, so
                    // it must win over the deadline branch.
                    _ = surface.cancel.cancelled() => return Ok(interrupted_response()),
                    _ = attempt.cancelled() => {
                        if let (Some(store), Some(run_id)) = (&surface.run_store, &surface.run_id) {
                            store
                                .record_provider_failure(
                                    run_id,
                                    crate::llm::RetryableProviderFailure::timeout(),
                                )
                                .await;
                        }
                        return Err(ActorError::Handler {
                            key: "infer".into(),
                            message: "LLM call timed out".into(),
                        });
                    }
                    event = events.recv() => event,
                };
                let Some(event) = event else {
                    break;
                };
                // Any frame, including an empty reasoning heartbeat, is proof
                // the provider is still sending. The outer quiet gap starts over.
                activity.notify_one();
                match event {
                    crate::llm::StreamEvent::TextDelta(text) => {
                        // This is the streaming path to the host: forward each
                        // delta and mark the surface so the settled replay does
                        // not re-send the full assistant text.
                        if !text.is_empty() {
                            surface.streamed_text.store(true, Ordering::Relaxed);
                        }
                        let event = crate::agent::AgentEvent::TextDelta { text };
                        if let (Some(store), Some(run_id)) = (&surface.run_store, &surface.run_id) {
                            store.record_event(run_id, event.clone()).await;
                        }
                        if let Some(sender) = &surface.events {
                            tokio::select! {
                                biased;
                                _ = surface.cancel.cancelled() => return Ok(interrupted_response()),
                                _ = attempt.cancelled() => {
                                    return Err(ActorError::Handler {
                                        key: "infer".into(),
                                        message: "LLM call timed out".into(),
                                    });
                                }
                                _ = sender.send(event) => {}
                            }
                        }
                    }
                    crate::llm::StreamEvent::ReasoningDelta(text) => {
                        if text.is_empty() {
                            continue;
                        }
                        let event = crate::agent::AgentEvent::ReasoningDelta { text };
                        if let (Some(store), Some(run_id)) = (&surface.run_store, &surface.run_id) {
                            store.record_event(run_id, event.clone()).await;
                        }
                        if let Some(sender) = &surface.events {
                            tokio::select! {
                                biased;
                                _ = surface.cancel.cancelled() => return Ok(interrupted_response()),
                                _ = attempt.cancelled() => {
                                    return Err(ActorError::Handler {
                                        key: "infer".into(),
                                        message: "LLM call timed out".into(),
                                    });
                                }
                                _ = sender.send(event) => {}
                            }
                        }
                    }
                    crate::llm::StreamEvent::Done(response) => {
                        if let (Some(store), Some(run_id)) = (&surface.run_store, &surface.run_id) {
                            store.clear_provider_failure(run_id).await;
                        }
                        record_usage(surface, &response);
                        record_model_usage_event(surface, usage_binding.as_ref(), &response).await;
                        return Ok(response);
                    }
                    _ => {}
                }
            }
            if surface.cancel.is_cancelled() || attempt.is_cancelled() {
                return Ok(interrupted_response());
            }
            if let Some(error) = client.take_last_stream_error() {
                return Err(model_error(error));
            }
            Err(ActorError::Handler {
                key: "infer".into(),
                message: "stream ended before a response".into(),
            })
        }
        Err(error) => {
            if surface.cancel.is_cancelled() {
                return Ok(interrupted_response());
            }
            let failure = model_error(error);
            if matches!(
                failure,
                ActorError::Defect(_)
                    | ActorError::ContextOverflow(_)
                    | ActorError::TokenizationFailure(_)
            ) || !client.has_distinct_non_streaming_fallback()
            {
                return Err(failure);
            }
            let response = client
                .complete_cancellable(messages, system, tools, attempt.clone())
                .await
                .map_err(model_error)?;
            record_usage(surface, &response);
            record_model_usage_event(surface, usage_binding.as_ref(), &response).await;
            Ok(response)
        }
    }
}

pub(super) async fn record_run_event(surface: &SessionSurface, event: crate::agent::AgentEvent) {
    // Preserve old unit callers through the one actual store/public writer.
    let observation = Mutex::new(crate::agent::FactProjectionObservation::default());
    let _ = record_run_event_observed(surface, event, &observation).await;
}

pub(super) async fn record_model_usage_event(
    surface: &SessionSurface,
    binding: Option<&crate::harness_evidence::ModelUsageBinding>,
    response: &crate::llm::LlmResponse,
) {
    let Some(binding) = binding else {
        return;
    };
    let Some(event) = crate::agent::AgentLoop::fact_model_usage_event(binding, &response.usage)
    else {
        return;
    };
    record_run_event(surface, event).await;
}

pub(super) fn record_usage(surface: &SessionSurface, response: &crate::llm::LlmResponse) {
    *surface
        .response_meta
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner) = response.meta.clone();
    let mut usage = response.usage.clone();
    // Some providers return the assistant text and omit the usage object.
    // A real turn still has to move the carried-forward totals.
    if usage.total_tokens == 0 {
        let reply = response.text();
        if !reply.is_empty() {
            let estimated = reply.len().div_ceil(4).max(1);
            usage.completion_tokens = usage.completion_tokens.max(estimated);
            usage.total_tokens = estimated;
        }
    }
    surface
        .usage
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .accumulate(&usage);
}

/// Bound context setup so a stalled provider cannot consume the whole turn
/// before the model is asked for a tool call. A timeout keeps the original
/// prompt and continues. A real context error still fails the attempt.
pub(super) async fn model_context_excluding(
    surface: &SessionSurface,
    prompt: &str,
    message_count: usize,
    excluded_memory_ids: &std::collections::HashSet<String>,
) -> Result<(String, Option<String>, Vec<String>), ActorError> {
    let work = surface.agent.fact_model_context_with_excluded_memories(
        prompt,
        &surface.session_id,
        message_count,
        excluded_memory_ids,
    );
    let assembled = match surface.agent.llm_api_timeout() {
        None => work
            .await
            .map_err(|error| ActorError::Defect(error.to_string()))?,
        Some(timeout) => {
            let limit = timeout.min(std::time::Duration::from_secs(20));
            match tokio::time::timeout(limit, work).await {
                Ok(Ok(value)) => value,
                Ok(Err(error)) => return Err(ActorError::Defect(error.to_string())),
                Err(_) => {
                    return Ok((
                        prompt.to_string(),
                        Some(surface.agent.required_environment_context()),
                        Vec::new(),
                    ));
                }
            }
        }
    };
    let recalled_ids: Vec<String> = assembled
        .recalled_memories
        .iter()
        .map(|(id, _, _)| id.clone())
        .collect();
    // Park the recall telemetry where the stream worker can emit it before
    // End — the actor itself never sends into the host channel.
    if !assembled.recalled_memories.is_empty() {
        surface
            .pending_memory_telemetry
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .push(MemoryTelemetryBatch {
                query: prompt.to_string(),
                items: assembled.recalled_memories,
            });
    }
    append_context_sections_fact(surface, &assembled.section_digests);
    Ok((
        assembled.effective_prompt,
        assembled.augmented_system,
        recalled_ids,
    ))
}
