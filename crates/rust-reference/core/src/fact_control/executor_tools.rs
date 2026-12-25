//! The tool runner FactRun drives: execution, host events, and batching.

use super::*;

#[derive(Clone)]
pub(super) struct ExecutorTools {
    pub(super) desktop_frame: DesktopFrame,
    pub(super) executor: Arc<ToolExecutor>,
    pub(super) capability_operation: Option<Arc<crate::capability::AgentCapabilityOperation>>,
    pub(super) checkpoint: Option<CheckpointState>,
    pub(super) events: Option<tokio::sync::mpsc::Sender<crate::agent::AgentEvent>>,
    pub(super) persistence: Option<crate::agent_api::SessionPersistenceContext>,
    pub(super) context: crate::tools::ToolContext,
    pub(super) permission: PermissionPolicy,
    pub(super) checker: Option<Arc<dyn crate::permissions::PermissionChecker>>,
    pub(super) agent: Option<crate::agent::AgentLoop>,
    /// The model and tools spend the same original Run wall-clock budget.
    pub(super) execution_started: Option<std::time::Instant>,
    pub(super) run_store: Option<Arc<crate::run::InMemoryRunStore>>,
    pub(super) run_id: Option<String>,
    pub(super) ledger: Option<Arc<Mutex<crate::harness_loop::MutationLedger>>>,
    pub(super) reports: Option<Arc<Mutex<Vec<crate::verification::VerificationReport>>>>,
    /// Session-shared targeted-path log feeding path instruction injection.
    pub(super) targeted_paths: Option<Arc<Mutex<Vec<String>>>>,
    /// Set only by the preparation adapter after resolving input hooks once.
    pub(super) pre_tool_hook_resolved: bool,
    /// Effect/session directory for durable tool-image storage.
    pub(super) effect_dir: PathBuf,
}

#[derive(Clone)]
pub(super) struct CheckpointState {
    pub(super) sink: Arc<dyn crate::loop_checkpoint::LoopCheckpointSink>,
    pub(super) run_id: String,
    pub(super) session_id: String,
    pub(super) capability_binding: Option<crate::capability::RunCapabilityBindingV1>,
    pub(super) standing_context_digest: Option<String>,
    pub(super) durable_source: Option<crate::store::SessionFactSourceV1>,
    pub(super) turns: Arc<AtomicUsize>,
}

impl ExecutorTools {
    pub(super) async fn emit(&self, event: crate::agent::AgentEvent) {
        if let crate::agent::AgentEvent::TaskUpdated { tasks, .. } = &event {
            if let Some(persistence) = &self.persistence {
                persistence.replace_tasks(tasks.clone());
            }
        }
        if let (Some(store), Some(run_id)) = (&self.run_store, &self.run_id) {
            store.record_event(run_id, event.clone()).await;
        }
        if let Some(events) = &self.events {
            let cancellation = self.context.cancellation_token();
            tokio::select! {
                biased;
                _ = events.send(event) => {},
                _ = cancellation.cancelled() => {},
            }
        }
    }

    pub(super) async fn forward_host_events(
        &self,
        bridged: &mut Option<tokio::sync::broadcast::Receiver<crate::agent::AgentEvent>>,
    ) {
        let Some(receiver) = bridged.as_mut() else {
            return;
        };
        loop {
            match receiver.try_recv() {
                Ok(event) if host_bridge_event(&event) => self.emit(event).await,
                Ok(_) => {}
                Err(tokio::sync::broadcast::error::TryRecvError::Lagged(_)) => {}
                Err(_) => break,
            }
        }
    }

    pub(super) async fn save_checkpoint(
        &self,
        call: &ToolCall,
        output: &str,
        is_error: bool,
        images: &[crate::llm::Attachment],
    ) -> Result<(), ActorError> {
        // The prepared route exports from committed receipts before the next
        // inference. Exporting here would precede byte observation and the
        // actor's terminal append. Keep this adapter only for legacy callers.
        if self.pre_tool_hook_resolved {
            return Ok(());
        }
        if let Some(operation) = &self.capability_operation {
            operation
                .close()
                .await
                .map_err(|error| ActorError::Defect(error.to_string()))?;
        }
        let Some(checkpoint) = &self.checkpoint else {
            return Ok(());
        };
        let turn = checkpoint.turns.fetch_add(1, Ordering::SeqCst) + 1;
        let checkpoint_ms = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|elapsed| u64::try_from(elapsed.as_millis()).unwrap_or(u64::MAX))
            .unwrap_or(0);
        // The durable boundary carries the mutation state settled so far.
        // A resumed surface starts fresh; without this the resumed run's
        // completion gate is blind to the mutations the interrupted run
        // already landed.
        // E6: never drop poisoned ledger/report state to empty defaults — that
        // would checkpoint a blind completion gate. Recover the poisoned lock.
        let mutations = self
            .ledger
            .as_ref()
            .map(|ledger| ledger.lock().unwrap_or_else(|err| err.into_inner()).clone())
            .unwrap_or_default();
        let reports = self
            .reports
            .as_ref()
            .map(|reports| {
                reports
                    .lock()
                    .unwrap_or_else(|err| err.into_inner())
                    .clone()
            })
            .unwrap_or_default();
        checkpoint
            .sink
            .save_checkpoint(&crate::loop_checkpoint::LoopCheckpoint {
                schema_version: crate::loop_checkpoint::LoopCheckpoint::schema_for(
                    checkpoint.durable_source.as_ref(),
                ),
                run_id: checkpoint.run_id.clone(),
                session_id: checkpoint.session_id.clone(),
                capability_binding: checkpoint.capability_binding.clone(),
                standing_context_digest: checkpoint.standing_context_digest.clone(),
                durable_source: checkpoint.durable_source.clone(),
                turn,
                messages: vec![
                    Message {
                        role: "assistant".into(),
                        content: vec![crate::llm::ContentBlock::ToolUse {
                            id: call.id.clone(),
                            name: call.name.clone(),
                            input: call.args.clone(),
                        }],
                        reasoning_content: None,
                        transcript_text: None,
                        transcript_visibility: Default::default(),
                    },
                    if images.is_empty() {
                        Message::tool_result(&call.id, output, is_error)
                    } else {
                        Message::tool_result_with_images(&call.id, output, images, is_error)
                    },
                ],
                total_usage: crate::llm::TokenUsage::default(),
                tool_calls_count: turn,
                verification_reports: reports,
                convergence: {
                    let mut convergence = self
                        .agent
                        .as_ref()
                        .map(|agent| agent.fact_convergence_snapshot())
                        .unwrap_or_default();
                    convergence.mutations = mutations;
                    convergence
                },
                checkpoint_ms,
            })
            .await;
        Ok(())
    }
}

/// Wait for the next host-bridged event; never resolves without a receiver.
pub(super) async fn next_host_event(
    bridged: &mut Option<tokio::sync::broadcast::Receiver<crate::agent::AgentEvent>>,
) -> crate::agent::AgentEvent {
    let Some(receiver) = bridged.as_mut() else {
        return std::future::pending().await;
    };
    loop {
        match receiver.recv().await {
            Ok(event) if host_bridge_event(&event) => return event,
            Ok(_) | Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => {}
            Err(tokio::sync::broadcast::error::RecvError::Closed) => {
                return std::future::pending().await;
            }
        }
    }
}

pub(crate) fn host_bridge_event(event: &crate::agent::AgentEvent) -> bool {
    matches!(
        event,
        crate::agent::AgentEvent::SubagentStart { .. }
            | crate::agent::AgentEvent::SubagentProgress { .. }
            | crate::agent::AgentEvent::SubagentEnd { .. }
            | crate::agent::AgentEvent::TaskUpdated { .. }
            | crate::agent::AgentEvent::ScopeTreeUpdated { .. }
            | crate::agent::AgentEvent::ConfirmationRequired { .. }
            | crate::agent::AgentEvent::ConfirmationReceived { .. }
            | crate::agent::AgentEvent::ConfirmationTimeout { .. }
            | crate::agent::AgentEvent::UserQuestion { .. }
            | crate::agent::AgentEvent::ToolExecutionStart { .. }
            | crate::agent::AgentEvent::ToolOutputDelta { .. }
            | crate::agent::AgentEvent::ToolEnd { .. }
            | crate::agent::AgentEvent::PermissionDenied { .. }
    )
}

/// Record a tool call's file target for path instruction injection.
/// Mirrors the legacy loop's `targeted_paths` collection (`file_path` /
/// `path` argument keys); bounded to the most recent 32 targets.
pub(super) fn record_targeted_path(
    args: &serde_json::Value,
    targeted: Option<&Arc<Mutex<Vec<String>>>>,
) {
    let Some(targeted) = targeted else { return };
    let Some(path) = args
        .get("file_path")
        .or_else(|| args.get("path"))
        .and_then(|value| value.as_str())
    else {
        return;
    };
    let mut paths = targeted
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    if paths.iter().any(|existing| existing == path) {
        return;
    }
    paths.push(path.to_string());
    let overflow = paths.len().saturating_sub(32);
    if overflow > 0 {
        paths.drain(0..overflow);
    }
}

/// Open the capability turn for a model round, closing the previous round's
/// turn first so its run-owned effects settle before the next inference.
/// Open the round's capability turn on the first tool call and reuse it for
/// the rest of the round. The next model call closes it.
async fn capability_turn(
    agent: &Option<crate::agent::AgentLoop>,
    host_cancel: &tokio_util::sync::CancellationToken,
    context: crate::tools::ToolContext,
) -> Result<crate::tools::ToolContext, ActorError> {
    let Some(agent) = agent else {
        return Ok(context);
    };
    let mut held = agent.fact_turn.lock().await;
    if let Some(operation) = held.as_ref() {
        return Ok(operation.bind_tool_context(context));
    }
    let operation = agent
        .begin_capability_operation(0, host_cancel, "fact model round")
        .map_err(|error| ActorError::Defect(error.to_string()))?;
    let context = operation.bind_tool_context(context);
    *held = Some(operation);
    Ok(context)
}

impl ToolRunner for ExecutorTools {
    fn prepare_with_refusal(
        self: Arc<Self>,
        request: aster_effect::ToolPreparationRequest,
        refusal: Option<String>,
        cancel: tokio_util::sync::CancellationToken,
    ) -> aster_effect::coding::BoxFuture<Result<aster_effect::PreparedToolExecution, ActorError>>
    {
        Box::pin(receipts::prepare_tools_with_refusal(
            self, request, refusal, cancel,
        ))
    }

    fn information_identity(
        &self,
        prepared: &aster_effect::ToolPreparedV1,
        result: &aster_effect::ToolExecutionResultV1,
    ) -> Result<Option<String>, ActorError> {
        receipts::information_identity(&prepared.tool_name, result, &prepared.effective_args_digest)
    }

    fn prepare(
        self: Arc<Self>,
        request: aster_effect::ToolPreparationRequest,
        cancel: tokio_util::sync::CancellationToken,
    ) -> aster_effect::coding::BoxFuture<Result<aster_effect::PreparedToolExecution, ActorError>>
    {
        Box::pin(receipts::prepare_tools(self, request, cancel))
    }

    fn run(
        &self,
        call: ToolCall,
        host_cancel: tokio_util::sync::CancellationToken,
    ) -> aster_effect::coding::BoxFuture<Result<serde_json::Value, ActorError>> {
        record_targeted_path(&call.args, self.targeted_paths.as_ref());
        let desktop_frame = self.desktop_frame.clone();
        let executor = Arc::clone(&self.executor);
        let context = self.context.clone();
        let events = self.events.clone();
        let persistence = self.persistence.clone();
        let permission = self.permission.clone();
        let checker = self.checker.clone();
        let agent = self.agent.clone();
        let execution_started = self.execution_started;
        let checkpoint = self.checkpoint.clone();
        let run_store = self.run_store.clone();
        let run_id = self.run_id.clone();
        let ledger = self.ledger.clone();
        let reports = self.reports.clone();
        let targeted_paths = self.targeted_paths.clone();
        let pre_tool_hook_resolved = self.pre_tool_hook_resolved;
        let effect_dir = self.effect_dir.clone();
        Box::pin(async move {
            let context = capability_turn(&agent, &host_cancel, context).await?;
            // A `batch` or `program` call dispatches its nested calls through
            // the context's invoker. Without the run's own governed invoker
            // they fall back to the bare registry and skip the permission,
            // budget and hook gates the top-level call crossed.
            let context = match &agent {
                Some(agent) => {
                    let invoker = agent.scoped_tool_invoker(context.session_id.as_deref(), &events);
                    context.with_tool_invoker(invoker)
                }
                None => context,
            };
            let result = async {
            let tools = ExecutorTools {
                desktop_frame,
                capability_operation: None,
                executor,
                checkpoint,
                events,
                persistence,
                context,
                permission,
                checker,
                agent,
                execution_started,
                run_store,
                run_id,
                ledger,
                reports,
                targeted_paths,
                pre_tool_hook_resolved,
                effect_dir,
            };
            emit_tool_request_bound(&tools, &call).await;
            if let Some(agent) = &tools.agent {
                if let Some((output, reason)) = skill_denial(agent, &call.name) {
                    tools
                        .emit(crate::agent::AgentEvent::PermissionDenied {
                            tool_id: call.id.clone(),
                            tool_name: call.name.clone(),
                            args: call.args.clone(),
                            reason,
                        })
                        .await;
                    tools.save_checkpoint(&call, &output, true, &[]).await?;
                    return Ok(serde_json::Value::String(output));
                }
            }
            if run_permission(
                &tools.permission,
                tools.checker.as_deref(),
                tools.agent.as_ref(),
                &call.name,
                &call.args,
            ) == PermissionDecision::Deny
            {
                let output = format!(
                    "Permission denied: Tool '{}' is blocked by permission policy.",
                    call.name
                );
                tools
                    .emit(crate::agent::AgentEvent::PermissionDenied {
                        tool_id: call.id.clone(),
                        tool_name: call.name.clone(),
                        args: call.args.clone(),
                        reason: "Blocked by deny rule in permission policy".into(),
                    })
                    .await;
                tools.save_checkpoint(&call, &output, true, &[]).await?;
                return Ok(serde_json::Value::String(output));
            }
            tools
                .emit(crate::agent::AgentEvent::ToolStart {
                    id: call.id.clone(),
                    name: call.name.clone(),
                })
                .await;
            let mut args = call.args.clone();
            if let Some(agent) = tools.agent.as_ref().filter(|_| !tools.pre_tool_hook_resolved) {
                let session_id = tools.context.session_id.clone().unwrap_or_default();
                let (decision, _) = agent
                    .fire_pre_tool_use(&session_id, &call.name, &args, Vec::new())
                    .await;
                if let Some(denial) = decision.denial {
                    let output = format!("Hook denied {}: {}", call.name, denial.reason);
                    tools
                        .emit(crate::agent::AgentEvent::PermissionDenied {
                            tool_id: call.id.clone(),
                            tool_name: call.name.clone(),
                            args: args.clone(),
                            reason: denial.reason,
                        })
                        .await;
                    return Ok(serde_json::Value::String(output));
                }
                if let Some(updated) = decision.updated_args {
                    args = updated;
                }
            }
            // Preparation binds actor approval to these exact arguments. Only
            // calls without that approval still need tool-owned confirmation.
            if !(tools.pre_tool_hook_resolved && call.needs_confirmation)
                && tools
                .executor
                .registry()
                .requires_confirmation(&call.name, &call.args)
            {
                let settlement: Result<(), String> = async {
                    let agent = tools.agent.as_ref().ok_or_else(|| {
                        format!(
                            "Tool '{}' requires confirmation but no confirmation authority is configured in this run.",
                            call.name
                        )
                    })?;
                    let cancellation = tools.context.cancellation_token();
                    let gate = agent.tool_safety_gate();
                    let decision = tokio::select! {
                        biased;
                        _ = cancellation.cancelled() => return Err("Operation cancelled before confirmation policy resolved.".into()),
                        _ = host_cancel.cancelled() => return Err("Operation cancelled before confirmation policy resolved.".into()),
                        decision = gate.confirmation_decision(&call.name, &call.args, true) => decision,
                    };
                    match decision {
                        crate::safety_gate::ToolGateDecision::Confirm {
                            timeout_ms,
                            timeout_action,
                        } => {
                            let manager = agent.confirmation_provider().ok_or_else(|| {
                                format!(
                                    "Tool '{}' requires confirmation but no HITL confirmation manager is configured.",
                                    call.name
                                )
                            })?;
                            let runtime = crate::tool_confirmation::ToolConfirmationRuntime::new(
                                manager.as_ref(),
                                tools.events.as_ref(),
                            );
                            // 9.1.0 moved timer settlement to the host, so an
                            // absent host would wait forever on the fact-log
                            // path. Bound the wait by the policy timeout and
                            // settle fail-closed (Reject never manufactures
                            // consent).
                            let cancellation = tools.context.cancellation_token();
                            let settlement_future = runtime.resolve_with_cancellation(
                                crate::tool_confirmation::ToolConfirmationRequest {
                                    tool_id: &call.id,
                                    tool_name: &call.name,
                                    args: &call.args,
                                    timeout_ms,
                                    timeout_action,
                                },
                                &cancellation,
                            );
                            let settle = async {
                                if timeout_ms == crate::ask_user::NO_INTERACTIVE_WAIT_TIMEOUT_MS {
                                    settlement_future.await
                                } else {
                                    let timeout = std::time::Duration::from_millis(
                                        timeout_ms.max(1),
                                    );
                                    match tokio::time::timeout(timeout, settlement_future).await {
                                        Ok(resolution) => resolution,
                                        Err(_) => {
                                            if crate::tool_confirmation::cancel_confirmation(manager.as_ref(), &call.id).await.is_none() {
                                                tools.emit(crate::tool_confirmation::cancellation_unresolved_event(&call.id)).await;
                                            }
                                            crate::tool_confirmation::ToolConfirmationResolution::Rejected {
                                                output: format!(
                                                    "Tool '{}' confirmation timed out after {}s; execution rejected.",
                                                    call.name,
                                                    timeout.as_secs()
                                                ),
                                            }
                                        }
                                    }
                                }
                            };
                            match settle.await {
                                crate::tool_confirmation::ToolConfirmationResolution::Approved => {
                                    Ok(())
                                }
                                crate::tool_confirmation::ToolConfirmationResolution::Rejected {
                                    output,
                                } => Err(output),
                            }
                        }
                        crate::safety_gate::ToolGateDecision::Deny { output, .. } => Err(output),
                        crate::safety_gate::ToolGateDecision::Execute { .. } => Ok(()),
                    }
                }
                .await;
                if let Err(output) = settlement {
                    tools
                        .emit(crate::agent::AgentEvent::PermissionDenied {
                            tool_id: call.id.clone(),
                            tool_name: call.name.clone(),
                            args: call.args.clone(),
                            reason: output.clone(),
                        })
                        .await;
                    tools.save_checkpoint(&call, &output, true, &[]).await?;
                    return Ok(serde_json::Value::String(output));
                }
            }
            tools
                .emit(crate::agent::AgentEvent::ToolExecutionStart {
                    id: call.id.clone(),
                    name: call.name.clone(),
                    args: args.clone(),
                })
                .await;
            let mut bridged = if tools.context.has_agent_event_barrier() {
                None
            } else {
                tools
                    .context
                    .agent_event_tx
                    .as_ref()
                    .map(|sender| sender.subscribe())
            };
            let cancel = tools.context.cancellation_token();
            let host_cancel = host_cancel.clone();
            let started = std::time::Instant::now();
            let execution_limit = tools.agent.as_ref().and_then(|agent| agent.max_execution_time());
            let remaining = tools.execution_started
                .map(|started| execution_time_left(started, execution_limit))
                .transpose()?.flatten();
            let deadline = async {
                match remaining {
                    Some(left) => tokio::time::sleep(left).await,
                    None => std::future::pending::<()>().await,
                }
            };
            tokio::pin!(deadline);
            let invocation_cancel = cancel.child_token();
            let invocation_context = tools
                .context
                .clone()
                .with_cancellation(invocation_cancel.clone())
                .with_execution_deadline(remaining.map(|left| std::time::Instant::now() + left));
            let execution = async {
                match &tools.agent {
                    Some(agent) => {
                        let registry = tools.executor.registry();
                        // Projected tools can retain a context through Run cleanup.
                        // The Bash observer returns its writer with the invocation.
                        let stream_context = registry.get(&call.name)
                            .filter(|tool| tool.name() == "bash" && registry.is_builtin(tool.name()))
                            .map(|tool| agent.streaming_tool_context(
                                &invocation_context,
                                &tools.events,
                                &call.id,
                                tool.name(),
                            ));
                        let context = stream_context.as_ref().unwrap_or(&invocation_context);
                        agent.execute_tool_queued_or_direct(&tools.executor, &call.name, &args, context).await
                    }
                    None => crate::agent::execute_tool_with_deadline(&tools.executor, &call.name, &args, &invocation_context, None).await,
                }
            };
            tokio::pin!(execution);
            // Forward host events while the tool runs: a tool that waits on the
            // host (ask_user_form) needs its question delivered before it returns.
            let executed = loop {
                tokio::select! {
                    biased;
                    result = &mut execution => break result,
                    _ = &mut deadline => {
                        invocation_cancel.cancel();
                        // Match the monotonic cancellation settlement ladder
                        // (7.5s > 7.25s outer_grace > 7s TOOL_CANCELLATION_SETTLE_GRACE)
                        // so a deadline-cancelled tool finishes process teardown
                        // cleanly instead of being dropped mid-cleanup at 2s.
                        let _ = tokio::time::timeout(
                            std::time::Duration::from_millis(7_500),
                            &mut execution,
                        )
                        .await;
                        return Err(execution_timeout(tools.execution_started.unwrap_or(started), execution_limit));
                    }
                    _ = async {
                        tokio::select! {
                            _ = cancel.cancelled() => {},
                            _ = host_cancel.cancelled() => {},
                        }
                    } => {
                        invocation_cancel.cancel();
                        // Strictly > queued `outer_grace` (7.25s) > `TOOL_CANCELLATION_SETTLE_GRACE` (7s)
                        // > `parallel_execution::SETTLEMENT_GRACE` (6.5s), and < `RUN_CANCEL_GRACE` (8s).
                        match tokio::time::timeout(
                            std::time::Duration::from_millis(7_500),
                            &mut execution,
                        )
                        .await
                        {
                            Ok(result) => break result,
                            Err(_) => break Err(anyhow::anyhow!("tool execution did not settle after cancellation")),
                        }
                    }
                    event = next_host_event(&mut bridged) => tools.emit(event).await,
                }
            };
            if executed.as_ref().is_ok_and(|result| {
                matches!(
                    result.error_kind,
                    Some(crate::tools::ToolErrorKind::Cancelled { .. })
                ) && !(result
                    .metadata
                    .as_ref()
                    .is_some_and(|metadata| metadata["command_started"] == false))
                    && !(result
                        .metadata
                        .as_ref()
                        .is_some_and(|metadata| metadata["command_cancelled"] == true)
                        && tools.context.cancellation_settled(Some(result.exit_code)))
            }) {
                if tools.context.has_agent_event_barrier() {
                    tools.context.flush_agent_events_cancellable(&cancel).await;
                } else {
                    tools.forward_host_events(&mut bridged).await;
                }
                let message = "cancelled".to_string();
                tools.emit(crate::agent::AgentEvent::ToolEnd {
                    id: call.id.clone(), name: call.name.clone(), args: Some(args.clone()),
                    output: message.clone(), exit_code: 1, metadata: None,
                    error_kind: Some(crate::tools::ToolErrorKind::Cancelled { op: call.name.clone() }),
                }).await;
                return Ok(if tools.pre_tool_hook_resolved {
                    receipts::runner_interrupted_value(&message)
                } else {
                    serde_json::Value::String(message)
                });
            }
            if tools.context.has_agent_event_barrier() {
                tools.context.flush_agent_events_cancellable(&cancel).await;
            } else {
                tools.forward_host_events(&mut bridged).await;
            }
            let mut result = match executed {
                Ok(result) => result,
                Err(error) => {
                    let message = visible_tool_output(tools.agent.as_ref(), error.to_string());
                    tools
                        .emit(crate::agent::AgentEvent::ToolEnd {
                            id: call.id.clone(),
                            name: call.name.clone(),
                            args: Some(call.args.clone()),
                            output: message.clone(),
                            exit_code: 1,
                            metadata: None,
                            error_kind: None,
                        })
                        .await;
                    if !tools.pre_tool_hook_resolved && workspace_boundary_error(&message) {
                        return Ok(serde_json::Value::String(message));
                    }
                    return Err(ActorError::Handler {
                        key: call.name.clone(),
                        message,
                    });
                }
            };
            let mut output = visible_tool_output(tools.agent.as_ref(), result.output);
            if let Some(agent) = &tools.agent {
                let session_id = tools.context.session_id.clone().unwrap_or_default();
                agent
                    .fire_post_tool_use(
                        &session_id,
                        &call.name,
                        &args,
                        &output,
                        result.exit_code == 0,
                        u64::try_from(started.elapsed().as_millis()).unwrap_or(u64::MAX),
                    )
                    .await;
            }
            let mut metadata = result.metadata;
            if tools.pre_tool_hook_resolved {
                if let Some(ledger) = &tools.ledger {
                    receipts::observe_live_child(ledger, metadata.as_ref(), &call.name);
                }
            } else if let Some(agent) = &tools.agent {
                let mut bound = tools
                    .reports
                    .as_ref()
                    .map(|reports| {
                        reports
                            .lock()
                            .unwrap_or_else(std::sync::PoisonError::into_inner)
                            .clone()
                    })
                    .unwrap_or_default();
                if let Some(ledger) = &tools.ledger {
                    let mut ledger_value = ledger
                        .lock()
                        .unwrap_or_else(std::sync::PoisonError::into_inner)
                        .clone();
                    agent
                        .record_fact_tool_effect(
                            &call.name,
                            &call.args,
                            result.exit_code,
                            &mut output,
                            &mut metadata,
                            &mut ledger_value,
                            &mut bound,
                        )
                        .await;
                    *ledger
                        .lock()
                        .unwrap_or_else(std::sync::PoisonError::into_inner) = ledger_value;
                }
                if let Some(reports) = &tools.reports {
                    let mut current = reports
                        .lock()
                        .unwrap_or_else(std::sync::PoisonError::into_inner);
                    for report in bound {
                        if !current.contains(&report) {
                            current.push(report);
                        }
                    }
                }
            } else if let Some(ledger) = &tools.ledger {
                ledger
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .observe_tool(&call.name, result.exit_code, metadata.as_ref());
            }
            if call.name == "computer_use" && !result.images.is_empty() {
                tools.desktop_frame.stage(&call.id, std::mem::take(&mut result.images));
            }
            let observation_digest = crate::content_digest::digest_json(
                "aster.code.tool-observation.v1",
                &super::tool_results::message_from_tool_observation("observation", &output, result.exit_code != 0,
                    &result.images, Some(result.exit_code)),
            ).map_err(|error| ActorError::Schema(format!("tool_observation_digest: {error}")))?;
            tools
                .emit(crate::agent::AgentEvent::ToolEnd {
                    id: call.id.clone(),
                    name: call.name.clone(),
                    args: Some(call.args.clone()),
                    output: output.clone(),
                    exit_code: result.exit_code,
                    metadata: metadata.clone(),
                    error_kind: result.error_kind.clone(),
                })
                .await;
            tools
                .save_checkpoint(&call, &output, result.exit_code != 0, &result.images)
                .await?;
            Ok(receipts::runner_result_value(
                &output,
                result.exit_code != 0,
                &result.images,
                result.exit_code,
                metadata.as_ref(),
                Some(&observation_digest),
                Some(tools.effect_dir.as_path()),
            ))
            }.await;
            // The turn stays open: a run-owned effect closes with the run,
            // not with the tool call that registered it.
            result
        })
    }

    fn can_parallelize(&self, calls: &[ToolCall]) -> bool {
        // Hooks may redirect two disjoint write targets to the same path.
        // Read-only batches remain parallel; transformed writes keep order.
        if self
            .agent
            .as_ref()
            .is_some_and(|agent| agent.hook_executor().is_some())
            && !calls
                .iter()
                .all(|c| tool_batch::parallel_read(&self.executor, c, calls.len()))
        {
            return false;
        }
        tool_batch::all_parallel_reads(&self.executor, calls) || batch_can_run_in_parallel(calls)
    }
}

pub(super) fn batch_can_run_in_parallel(calls: &[ToolCall]) -> bool {
    if calls.len() <= 1 {
        return false;
    }
    if calls.iter().all(|call| is_parallel_safe_read(&call.name)) {
        return true;
    }
    if !calls.iter().all(|call| is_parallel_safe_write(&call.name)) {
        return false;
    }
    // Write-class tools key their target on `file_path` (the registered
    // schema); a call without it stays sequential rather than guessing.
    let mut paths = std::collections::HashSet::new();
    calls.iter().all(|call| {
        call.args
            .get("file_path")
            .or_else(|| call.args.get("path"))
            .and_then(serde_json::Value::as_str)
            .is_some_and(|path| paths.insert(path.to_string()))
    })
}

/// Parallel-safe tool names use the REGISTERED tool names (`read`, `ls`,
/// `write`, …), not the file-operation verbs a checklist might expect. A
/// name that drifts from the registry silently turns every batch sequential.
pub(super) fn is_parallel_safe_read(name: &str) -> bool {
    matches!(
        name,
        "read"
            | "ls"
            | "grep"
            | "glob"
            | "search"
            | "hybrid"
            | "semantic"
            | "bm25"
            | "web_search"
            | "web_fetch"
    )
}

pub(super) fn is_parallel_safe_write(name: &str) -> bool {
    matches!(name, "write" | "edit")
}

pub(super) struct NoopCompact;

impl Compactor for NoopCompact {
    fn compact(
        &self,
        messages: &[String],
    ) -> aster_effect::coding::BoxFuture<Result<String, ActorError>> {
        let summary = bounded_summary(messages);
        Box::pin(async move { Ok(summary) })
    }
}

#[cfg(test)]
mod tests {
    use std::sync::{Arc, Mutex};

    #[test]
    fn poisoned_ledger_mutex_recovers_instead_of_empty_default() {
        let ledger = Arc::new(Mutex::new(vec!["landed".to_string()]));
        let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            let _guard = ledger.lock().unwrap();
            panic!("poison the ledger lock");
        }));
        assert!(ledger.lock().is_err(), "mutex must be poisoned");
        let recovered = ledger.lock().unwrap_or_else(|err| err.into_inner()).clone();
        assert_eq!(
            recovered,
            vec!["landed".to_string()],
            "E6: poison must not collapse to empty checkpoint state"
        );
    }
}
