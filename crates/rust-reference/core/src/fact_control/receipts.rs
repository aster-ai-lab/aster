//! Tool receipts are projections of the actor's existing immutable log.

use super::tool_results::evaluate_run_permission;
use super::*;

mod cache_proof;
pub(super) use cache_proof::CacheProofCursor;
mod novelty;
pub(super) use novelty::{information_identity, novel_information};
mod refusal;
use refusal::RefusalKind;
pub(super) use refusal::{child_execution_control, execution_control, ExecutionControl};

const UNRESOLVED_MUTATION: &str = "tool_effect_unresolved: mutating calls require reconciliation of earlier uncertain invocations; all non-read-only tools are locked for this session. Do not retry writes or workarounds; report the current workspace status and instruct the user to review changes and either run /reconcile (host-authorized reconciliation) or start a fresh session with /new.";

use aster_effect::{
    Effect, PreparedToolExecution, ToolAdmissionIdentityV1, ToolEffectObservationV1,
    ToolExecutionOutcome, ToolExecutionResultV1, ToolObservationCompleteness,
    ToolPreparationRequest, ToolPreparedV1, ToolRecoveryPolicy, TOOL_PREPARED_SCHEMA,
    TOOL_RESULT_SCHEMA,
};
use serde::Deserialize;

pub(super) fn runner_result_value(
    output: &str,
    is_error: bool,
    images: &[crate::llm::Attachment],
    exit_code: i32,
    metadata: Option<&serde_json::Value>,
    observation_digest: Option<&str>,
    effect_dir: Option<&Path>,
) -> serde_json::Value {
    let evidence_incomplete = metadata
        .and_then(|value| value.get("evidence_incomplete"))
        .and_then(serde_json::Value::as_bool)
        == Some(true);
    let images = tool_results::encode_fact_tool_images(images, effect_dir);
    let cancelled = metadata.is_some_and(|value| value["command_cancelled"] == true);
    let never_started = metadata
        .and_then(|value| value.get("command_started"))
        .and_then(serde_json::Value::as_bool)
        == Some(false);
    let mut envelope = serde_json::json!({
        "kind": FACT_TOOL_RESULT_KIND,
        "text": output,
        "is_error": is_error,
        "images": images,
        "exit_code": if never_started { None } else { Some(exit_code) },
        "outcome": if evidence_incomplete { ToolExecutionOutcome::Unknown }
            else if cancelled { ToolExecutionOutcome::Cancelled }
            else if is_error { ToolExecutionOutcome::Failed } else { ToolExecutionOutcome::Succeeded },
        "workspace_child": metadata.and_then(|value| value.get("workspace_child")).and_then(|value| value.as_str()),
        "observation_incomplete": metadata.and_then(|value| value.get("observation_incomplete")).and_then(|value| value.as_bool()).unwrap_or(false),
        "metadata": metadata,
    });
    if let Some(digest) = observation_digest {
        envelope["observation_digest"] = digest.into();
    }
    serde_json::Value::String(envelope.to_string())
}

pub(super) fn runner_interrupted_value(output: &str) -> serde_json::Value {
    serde_json::Value::String(
        serde_json::json!({
            "kind": FACT_TOOL_RESULT_KIND,
            "text": output,
            "is_error": true,
            "images": [],
            "exit_code": null,
            "outcome": ToolExecutionOutcome::Cancelled,
            "observation_incomplete": true,
        })
        .to_string(),
    )
}

pub(super) async fn prepare_tools(
    tools: Arc<ExecutorTools>,
    request: ToolPreparationRequest,
    cancel: tokio_util::sync::CancellationToken,
) -> Result<PreparedToolExecution, ActorError> {
    prepare_tools_with_refusal(tools, request, None, cancel).await
}

pub(super) async fn prepare_tools_with_refusal(
    tools: Arc<ExecutorTools>,
    mut request: ToolPreparationRequest,
    refusal: Option<String>,
    cancel: tokio_util::sync::CancellationToken,
) -> Result<PreparedToolExecution, ActorError> {
    let original_digest = aster_effect::tool_args_digest(&request.call.args)?;
    let is_invalid_tool_name = request.call.name == crate::llm::INVALID_TOOL_NAME_SENTINEL;
    let parse_error = request
        .call
        .args
        .get("__parse_error")
        .and_then(|value| value.as_str())
        .map(str::to_owned);
    // Use the same declared-schema gateway as ordinary agent invocations,
    // against this Run's executor registry. Invalid original input must not
    // reach an input hook, which may itself have effects.
    let mut argument_error = if is_invalid_tool_name {
        Some(parse_error.clone().unwrap_or_else(|| {
            "Malformed tool call: invalid tool name; emit a valid tool name from the declared tool catalog".into()
        }))
    } else {
        tools
            .executor
            .registry()
            .validate_arguments(&request.call.name, &request.call.args)
            .err()
            .or(parse_error)
    };
    let mut hook_evaluated = false;
    let mut input_hook_ran = false;
    let mut denial = if is_invalid_tool_name {
        None
    } else {
        tools
            .agent
            .as_ref()
            .and_then(|agent| skill_denial(agent, &request.call.name))
            .map(|(output, _reason)| output)
    };
    if let Some(ledger) = tools.ledger.as_ref() {
        if let Ok(mut guard) = ledger.lock() {
            guard.advance_tool_turn(request.identity.turn);
        }
    }
    let original_evaluation = if is_invalid_tool_name {
        super::tool_results::PermissionEvaluation::Allow
    } else {
        evaluate_run_permission(
            &tools.permission,
            tools.checker.as_deref(),
            tools.agent.as_ref(),
            &request.call.name,
            &request.call.args,
        )
    };
    let original_evaluation = if is_malformed_read_batch_schema_denial(
        &tools,
        &request.call.name,
        &request.call.args,
        original_evaluation,
        argument_error.is_some(),
    ) {
        super::tool_results::PermissionEvaluation::Ask
    } else {
        original_evaluation
    };
    let original_permission = original_evaluation.decision();
    if let Some(reason) = original_evaluation.denial_reason() {
        let denial_hint =
            permission_refusal_hint(reason, &request.call.name, &request.call.args, &tools);
        denial = Some(format!(
            "tool_effect_effective_arguments_unapproved: {reason}; arguments_changed=false; execution_started=false; next_action=inspect the original denying authority{denial_hint}"
        ));
    }
    // A host backend may be unavailable before execution starts. Freeze that
    // refusal before a hook or workspace observer can create uncertainty; do
    // not infer non-execution from a later error message. A permission or
    // skill denial already recorded above must not hide this sentence: the
    // call cannot start, and the frozen-policy rewrite below would replace
    // both with "unapproved".
    let mut execution_unavailable = false;
    if argument_error.is_none() && !cancel.is_cancelled() {
        if let Some(tool) = tools.executor.registry().get(&request.call.name) {
            if let Err(error) =
                tool.validate_execution_available(&request.call.args, &tools.context)
            {
                denial = Some(error.to_string());
                execution_unavailable = true;
            }
        }
    }
    // The fact path prepares tools directly instead of passing through
    // ToolInvoker::execute_budgeted. Consult the same captured host authority
    // once, before input hooks or the tool body can produce effects.
    if denial.is_none() && argument_error.is_none() && !cancel.is_cancelled() {
        if let Some(guard) = tools
            .agent
            .as_ref()
            .and_then(|agent| agent.tool_budget_guard())
        {
            let session = tools.context.session_id.as_deref().unwrap_or(THREAD);
            // This preparation owns the borrowed host callback future. Like
            // the existing pre-model budget check, cancellation drops that
            // exact future before any tool effects; it starts no detached task.
            let decision = tokio::select! {
                biased;
                _ = cancel.cancelled() => None,
                decision = guard.check_before_tool(session, &request.call.name) => Some(decision),
            };
            if let Some(decision) = decision {
                match decision {
                    crate::budget::BudgetDecision::Allow => {}
                    crate::budget::BudgetDecision::SoftLimit {
                        resource,
                        consumed,
                        limit,
                        message,
                    } => {
                        tools
                            .emit(crate::agent::AgentEvent::BudgetThresholdHit {
                                resource,
                                kind: "soft".into(),
                                consumed,
                                limit,
                                message,
                            })
                            .await;
                    }
                    crate::budget::BudgetDecision::Deny { resource, reason } => {
                        tools
                            .emit(crate::agent::AgentEvent::BudgetThresholdHit {
                                resource: resource.clone(),
                                kind: "hard".into(),
                                consumed: 0.0,
                                limit: 0.0,
                                message: Some(reason.clone()),
                            })
                            .await;
                        denial = Some(
                            crate::error::CodeError::BudgetExhausted { resource, reason }
                                .to_string(),
                        );
                    }
                }
            }
        }
    }
    let duplicate =
        refusal.is_some() && denial.is_none() && argument_error.is_none() && !cancel.is_cancelled();
    if duplicate {
        denial = refusal;
    }
    let blocked_before_hook = tools.ledger.as_ref().is_some_and(|ledger| {
        super::tool_results::unresolved_effect_blocks_tool(
            ledger,
            tools.executor.registry(),
            &request.call.name,
            &request.call.args,
        )
    });
    if blocked_before_hook && denial.is_none() {
        denial = Some(UNRESOLVED_MUTATION.into());
    }
    if denial.is_none() && argument_error.is_none() && !cancel.is_cancelled() {
        if let Some(agent) = &tools.agent {
            let session = tools.context.session_id.clone().unwrap_or_default();
            hook_evaluated = true;
            let (decision, activity) = agent
                .fire_pre_tool_use(&session, &request.call.name, &request.call.args, Vec::new())
                .await;
            input_hook_ran = activity == crate::hooks::HookActivity::Possible;
            if let Some(refused) = decision.denial {
                denial = Some(format!(
                    "Hook denied {}: {}",
                    request.call.name, refused.reason
                ));
            }
            if let Some(args) = decision.updated_args {
                request.call.args = args;
            }
        }
    }
    let effective_digest = aster_effect::tool_args_digest(&request.call.args)?;
    // Actor approval covers only the original invocation, never rewritten input.
    request.call.needs_confirmation &= effective_digest == original_digest;
    if argument_error.is_none() && denial.is_none() && effective_digest != original_digest {
        argument_error = tools
            .executor
            .registry()
            .validate_arguments(&request.call.name, &request.call.args)
            .err();
    }
    if denial.is_none()
        && argument_error.is_none()
        && (hook_evaluated || effective_digest != original_digest)
    {
        if let Some(tool) = tools.executor.registry().get(&request.call.name) {
            if let Err(error) =
                tool.validate_execution_available(&request.call.args, &tools.context)
            {
                denial = Some(error.to_string());
                execution_unavailable = true;
            }
        }
    }
    let effective_evaluation = if is_invalid_tool_name {
        super::tool_results::PermissionEvaluation::Allow
    } else {
        evaluate_run_permission(
            &tools.permission,
            tools.checker.as_deref(),
            tools.agent.as_ref(),
            &request.call.name,
            &request.call.args,
        )
    };
    let effective_evaluation = if is_malformed_read_batch_schema_denial(
        &tools,
        &request.call.name,
        &request.call.args,
        effective_evaluation,
        argument_error.is_some(),
    ) {
        super::tool_results::PermissionEvaluation::Ask
    } else {
        effective_evaluation
    };
    let effective_permission = effective_evaluation.decision();
    let capabilities = tools
        .executor
        .registry()
        .capabilities(&request.call.name, &request.call.args);
    let read_only = capabilities.is_some_and(|capabilities| capabilities.read_only);
    let replay_safe =
        capabilities.is_some_and(|capabilities| capabilities.read_only && capabilities.idempotent);
    let unresolved = !is_invalid_tool_name
        && (blocked_before_hook
            || (!read_only
                && tools.ledger.as_ref().is_some_and(|ledger| {
                    ledger
                        .lock()
                        .unwrap_or_else(std::sync::PoisonError::into_inner)
                        .has_uncertain_tool_invocations()
                })));
    if unresolved {
        denial = Some(UNRESOLVED_MUTATION.into());
    }
    // The actor already settled any confirmation attached to this exact
    // original call. A false needs_confirmation also covers the host's
    // disabled-HITL lane or a manager that does not require this call to
    // park; it is not proof that the call was refused. Recheck that same
    // authority when no actor confirmation was required. Rewritten Ask
    // arguments never inherit approval of the original arguments.
    let unconfirmed_ask = if argument_error.is_none()
        && !unresolved
        && effective_permission == PermissionDecision::Ask
        && !request.call.needs_confirmation
    {
        match tools.agent.as_ref() {
            Some(agent) => match agent.confirmation_provider() {
                Some(manager) => tokio::select! {
                    biased;
                    _ = cancel.cancelled() => false,
                    required = manager.requires_confirmation_for(&request.call.name, &request.call.args) => required,
                },
                // P6: align with tool-invoker — Ask without a HITL manager is
                // not an implicit Allow; refuse as confirmation_required.
                None => true,
            },
            None => true,
        }
    } else {
        false
    };
    // Keep pre-spawn and other established refusals. Preserve the legacy code
    // for permission failures, but never infer argument rewriting from a Deny.
    let arguments_changed = effective_digest != original_digest;
    let permission_refusal = original_evaluation
        .denial_reason()
        .or_else(|| effective_evaluation.denial_reason())
        .or_else(|| {
            if effective_permission != PermissionDecision::Ask {
                None
            } else if arguments_changed {
                Some("rewritten_arguments_require_confirmation")
            } else if unconfirmed_ask {
                Some("confirmation_required")
            } else {
                None
            }
        });
    let mut refusal_kind =
        (execution_unavailable && !unresolved).then_some(RefusalKind::ExecutionUnavailable);
    if !execution_unavailable {
        if let Some(reason) = permission_refusal {
            if denial.is_none() || original_permission == PermissionDecision::Deny {
                let confirmation_required = original_permission != PermissionDecision::Deny
                    && effective_permission == PermissionDecision::Ask;
                refusal_kind = Some(if confirmation_required {
                    RefusalKind::ConfirmationRequired
                } else {
                    RefusalKind::PermissionDenied
                });
                let next_action = if confirmation_required {
                    "obtain approval for this exact effective invocation"
                } else if original_evaluation
                    == super::tool_results::PermissionEvaluation::ChildConfirmationUnavailable
                    || effective_evaluation
                        == super::tool_results::PermissionEvaluation::ChildConfirmationUnavailable
                {
                    "request a host-supported approval route for the child"
                } else {
                    "inspect the denying authority; do not retry without changed authorization"
                };
                let denial_hint =
                    permission_refusal_hint(reason, &request.call.name, &request.call.args, &tools);
                denial = Some(format!(
                    "tool_effect_effective_arguments_unapproved: {reason}; arguments_changed={arguments_changed}; execution_started=false; next_action={next_action}{denial_hint}"
                ));
            }
        }
    }
    if duplicate && !unresolved && refusal_kind.is_none() {
        refusal_kind = Some(RefusalKind::Duplicate);
    }
    if let Some(run_id) = &tools.run_id {
        let checkpoint_binding = tools
            .checkpoint
            .as_ref()
            .and_then(|checkpoint| checkpoint.capability_binding.clone());
        let stored_binding = match &tools.run_store {
            Some(store) => store
                .snapshot(run_id)
                .await
                .and_then(|snapshot| snapshot.capability_binding),
            None => None,
        };
        if let (Some(checkpoint), Some(stored)) = (&checkpoint_binding, &stored_binding) {
            if checkpoint != stored {
                return Err(ActorError::Schema(
                    "tool_effect_admission_drift: checkpoint and Run capability bindings differ"
                        .into(),
                ));
            }
        }
        let binding = checkpoint_binding.or(stored_binding).ok_or_else(|| {
            ActorError::Schema(
                "tool_effect_admission_missing: admitted Run has no frozen capability binding"
                    .into(),
            )
        })?;
        binding
            .validate()
            .map_err(|error| ActorError::Schema(error.to_string()))?;
        let digest =
            crate::content_digest::digest_json("aster.code.tool-admission-binding.v1", &binding)
                .map_err(|error| ActorError::Schema(error.to_string()))?;
        request.identity.admission = Some(ToolAdmissionIdentityV1 {
            run_id: run_id.clone(),
            thread_id: thread_for_session(tools.context.session_id.as_deref().unwrap_or(THREAD)),
            capability_binding_digest: digest,
        });
    }
    let local = tools.context.workspace_services.local_root().is_some();
    let watch = if denial.is_none()
        && argument_error.is_none()
        && !cancel.is_cancelled()
        && local
        && !read_only
    {
        Some(Arc::new(
            crate::porcelain::Watch::start_cancellable(tools.context.workspace.as_path(), &cancel)
                .await,
        ))
    } else {
        None
    };
    let recovery = if replay_safe {
        ToolRecoveryPolicy::ReplaySafe
    } else {
        ToolRecoveryPolicy::NeverReplay
    };
    let prepared = ToolPreparedV1 {
        schema: TOOL_PREPARED_SCHEMA.into(),
        identity: request.identity,
        tool_name: request.call.name.clone(),
        original_args_digest: original_digest,
        effective_args_digest: effective_digest,
        recovery,
        baseline: watch
            .as_deref()
            .map(crate::porcelain::Watch::receipt_baseline),
    };
    prepared.validate()?;
    if !execution_unavailable {
        if let Some(reason) = permission_refusal {
            tracing::warn!(
                tool_id = %request.call.id,
                tool_name = %request.call.name,
                identity = ?prepared.identity,
                reason,
                stage = "effective_permission",
                confirmation_approved = request.call.needs_confirmation,
                confirmation_required = unconfirmed_ask,
                ?original_permission,
                ?effective_permission,
                arguments_changed,
                execution_started = false,
                "tool permission refused before execution"
            );
        }
    }
    // Permission, skill and hook refusals remain final even if input also
    // violates the schema. Schema rejection never suppresses a denial event.
    let rejection = if let Some(output) = denial {
        if matches!(refusal_kind, Some(RefusalKind::Duplicate)) {
            tools
                .emit(crate::agent::AgentEvent::ToolEnd {
                    id: request.call.id.clone(),
                    name: request.call.name.clone(),
                    args: Some(request.call.args.clone()),
                    output: "已跳过重复操作，正在尝试其他方法。".into(),
                    exit_code: 1,
                    metadata: Some(serde_json::json!({"guard":"duplicate_tool_call"})),
                    error_kind: None,
                })
                .await;
        } else {
            tools
                .emit(crate::agent::AgentEvent::PermissionDenied {
                    tool_id: request.call.id.clone(),
                    tool_name: request.call.name.clone(),
                    args: request.call.args.clone(),
                    reason: output.clone(),
                })
                .await;
        }
        Some((ToolExecutionOutcome::Denied, output))
    } else if let Some(message) = argument_error {
        let output = if is_invalid_tool_name {
            format!(
                "{message} [permanent - choose a valid tool name from the declared catalog before retrying]"
            )
        } else {
            let parse_hint = request
                .call
                .args
                .get("__parse_error")
                .and_then(|value| value.as_str())
                .filter(|detail| *detail != message)
                .map(|detail| {
                    format!(
                        " ({detail}; emit valid JSON and split large payloads into smaller `edit` or chunked `write(mode='append')` calls)"
                    )
                })
                .unwrap_or_default();
            format!(
                "Invalid arguments for tool '{}': {}{} [permanent - change the arguments before retrying]",
                request.call.name, message, parse_hint
            )
        };
        // This path never enters the executor, which normally settles the
        // announced tool row. Report the rejection without claiming execution.
        tools
            .emit(crate::agent::AgentEvent::ToolEnd {
                id: request.call.id.clone(),
                name: request.call.name.clone(),
                args: Some(request.call.args.clone()),
                output: output.clone(),
                exit_code: 1,
                metadata: None,
                error_kind: Some(crate::tools::ToolErrorKind::InvalidArgument { message }),
            })
            .await;
        Some((ToolExecutionOutcome::Failed, output))
    } else {
        None
    };
    if let Some((outcome, output)) = rejection {
        let output = match refusal_kind.filter(|_| outcome == ToolExecutionOutcome::Denied) {
            Some(kind) => serde_json::json!({
                "kind": FACT_TOOL_RESULT_KIND,
                "text": output,
                "is_error": true,
                "outcome": outcome,
                "metadata": { "host_refusal": kind.as_str() },
            })
            .to_string(),
            None => output,
        };
        let result =
            result_after_input_hook(&prepared, outcome, output, input_hook_ran && !read_only)?;
        return Ok(PreparedToolExecution {
            prepared,
            execute: Effect::succeed(result),
        });
    }
    if cancel.is_cancelled() {
        return terminal_without_execution(
            prepared,
            ToolExecutionOutcome::Cancelled,
            "cancelled before tool execution".into(),
            input_hook_ran && !read_only,
        );
    }
    let delegated_causal = !read_only
        && local
        && tools
            .executor
            .registry()
            .get(&request.call.name)
            .is_some_and(|tool| tool.delegates_causal_child_effects(&request.call.args));
    let mut executor = tools.as_ref().clone();
    executor.pre_tool_hook_resolved = true;
    executor.context = executor.context.with_native_artifact_verifications();
    if delegated_causal {
        executor.context = executor.context.with_delegated_child_effects();
    }
    executor.context.fact_invocation = Some(prepared.identity.clone());
    let executor = Arc::new(executor);
    let reusable_unbounded_watch = watch
        .filter(|watch| {
            prepared.identity.batch_index == 0
                && !request.call.needs_confirmation
                && watch.is_non_git_unbounded()
        })
        .map(|watch| Arc::new(std::sync::Mutex::new(Some(watch))));
    let execution_prepared = prepared.clone();
    let consumed = Arc::new(AtomicBool::new(false));
    let execute = Effect::from_async_observed(move |_services, cancel| {
        let tools = Arc::clone(&executor);
        let call = request.call.clone();
        let prepared = execution_prepared.clone();
        let consumed = Arc::clone(&consumed);
        let reusable_unbounded_watch = reusable_unbounded_watch.clone();
        async move {
            if consumed.swap(true, Ordering::SeqCst) {
                return ToolExecutionResultV1::unknown(
                    &prepared,
                    "prepared continuation was already evaluated",
                )
                .map_err(Exit::Fail);
            }
            if cancel.is_cancelled() {
                return result_after_input_hook(
                    &prepared,
                    ToolExecutionOutcome::Cancelled,
                    "cancelled before tool execution".into(),
                    input_hook_ran && !read_only,
                )
                .map_err(Exit::Fail);
            }
            if !read_only
                && tools.ledger.as_ref().is_some_and(|ledger| {
                    ledger
                        .lock()
                        .unwrap_or_else(std::sync::PoisonError::into_inner)
                        .has_uncertain_tool_invocations()
                })
            {
                return result_after_input_hook(&prepared, ToolExecutionOutcome::Denied,
                    "tool_effect_unresolved: an earlier call became uncertain after batch preparation".into(), input_hook_ran && !read_only)
                    .map_err(Exit::Fail);
            }
            // Snapshot any already-ledgered unsettled paths whose on-disk
            // identity drifted before this tool began so a fresh verification
            // run after an external edit can durably re-observe stable state.
            let drifted_before_start = if local && !read_only {
                tools.ledger.as_ref().map(|ledger| {
                    let recorded = ledger
                        .lock()
                        .unwrap_or_else(std::sync::PoisonError::into_inner)
                        .observed_identities();
                    observe_drifted_ledger_identities(tools.context.workspace.as_path(), &recorded)
                })
            } else {
                None
            };
            // A batch is prepared durably before any call executes. Its
            // prepared baseline is recovery evidence, not a per-call delta:
            // take this live boundary after the preceding call has settled.
            // Read-only contracts never acquire another call's mutations;
            // native read-only specialty subagents report causal child effects.
            let observation = if local && !read_only && !delegated_causal {
                if let Some(reused) = reusable_unbounded_watch.as_ref().and_then(|slot| {
                    slot.lock()
                        .unwrap_or_else(std::sync::PoisonError::into_inner)
                        .take()
                }) {
                    Some(reused)
                } else {
                    Some(Arc::new(
                        crate::porcelain::Watch::start_cancellable(
                            tools.context.workspace.as_path(),
                            &cancel,
                        )
                        .await,
                    ))
                }
            } else {
                None
            };
            if cancel.is_cancelled() {
                return result_after_input_hook(
                    &prepared,
                    ToolExecutionOutcome::Cancelled,
                    "cancelled before tool execution".into(),
                    input_hook_ran && !read_only,
                )
                .map_err(Exit::Fail);
            }
            // Share this live pre-execution watch with direct `bash` invocations so
            // `CommandSpan` never repeats an identical multi-second tree walk or git status.
            let mut run_tools = tools.as_ref().clone();
            if call.name == "bash" {
                if let Some(watch) = observation.as_ref() {
                    run_tools.context = run_tools
                        .context
                        .with_pre_execution_watch(Arc::clone(watch));
                }
            }
            // Preserve a returned terminal result even if cancellation races
            // it. An interrupted execution remains explicitly uncertain.
            let output = run_tools.run(call.clone(), cancel.clone()).await;
            let mut effects = if delegated_causal {
                tools.context.take_delegated_child_effects().unwrap_or_else(|| {
                    ToolEffectObservationV1::incomplete(
                        "tool_effect_observation_incomplete: delegated child did not report causal effects",
                    )
                })
            } else {
                match observation {
                    Some(watch) => {
                        // Parallel HEAD moves during this call are not this tool's
                        // effect. CommandSpan already attributes a HEAD-moving bash
                        // through its git witness; this outer watch catches
                        // unpublished working-tree writers only.
                        watch
                            .finish_effects_with_revision(tools.context.workspace.as_path(), false)
                            .await
                    }
                    None => crate::porcelain::observe_path_effects(
                        tools.context.workspace.as_path(),
                        crate::porcelain::PathDelta {
                            paths: Vec::new(),
                            incomplete: !read_only,
                            budget_exceeded: false,
                            status_budget: false,
                        },
                    ),
                }
            };
            let (output, outcome, exit_code, child, source_incomplete, never_started) = match output
            {
                Ok(value) => {
                    let envelope = value.as_str().and_then(decode_fact_tool_result);
                    match envelope {
                        Some(envelope) => {
                            let never_started =
                                envelope.metadata.as_ref().is_some_and(|metadata| {
                                    metadata
                                        .get("command_started")
                                        .and_then(|value| value.as_bool())
                                        == Some(false)
                                });
                            (
                                value,
                                envelope.outcome.unwrap_or(if envelope.is_error {
                                    ToolExecutionOutcome::Failed
                                } else {
                                    ToolExecutionOutcome::Succeeded
                                }),
                                envelope.exit_code,
                                envelope.workspace_child,
                                envelope.observation_incomplete,
                                never_started,
                            )
                        }
                        None if cancel.is_cancelled() => (
                            value,
                            ToolExecutionOutcome::Cancelled,
                            None,
                            None,
                            false,
                            false,
                        ),
                        None => (
                            value,
                            ToolExecutionOutcome::Denied,
                            None,
                            None,
                            false,
                            false,
                        ),
                    }
                }
                Err(error) => {
                    let message = serde_json::Value::String(error.to_string());
                    // No envelope and no child: a read-only body did not start
                    // a process, so it owns no workspace delta. Unknown would
                    // freeze the turn. A mutating call stays Unknown.
                    if read_only {
                        (
                            message,
                            ToolExecutionOutcome::Failed,
                            Some(1),
                            None,
                            false,
                            true,
                        )
                    } else {
                        (
                            message,
                            ToolExecutionOutcome::Unknown,
                            None,
                            None,
                            true,
                            false,
                        )
                    }
                }
            };
            if source_incomplete {
                effects.completeness = ToolObservationCompleteness::Incomplete;
                effects.reason = Some("tool_effect_observation_incomplete: execution did not return complete evidence".into());
                // A real gap in execution evidence wins over a path budget.
                effects.budget_exceeded = false;
            }
            // No process was created, so this call owns no workspace delta.
            // An incomplete watch of a tree that was already dirty must not
            // freeze the next mutating call.
            if never_started {
                effects = ToolEffectObservationV1::complete(Vec::new());
            } else if !source_incomplete {
                if let Some(drifted) = drifted_before_start.as_deref() {
                    append_stable_pre_start_drift(
                        tools.context.workspace.as_path(),
                        &mut effects,
                        drifted,
                    );
                }
            }
            if (outcome == ToolExecutionOutcome::Unknown
                || (outcome == ToolExecutionOutcome::Cancelled
                    && !never_started
                    && !tools.context.cancellation_settled(exit_code)))
                && !read_only
            {
                let key = prepared.identity.key().map_err(Exit::Fail)?;
                if !effects.unresolved_external_operations.contains(&key) {
                    effects.unresolved_external_operations.push(key);
                }
            } else if source_incomplete && !never_started && !read_only {
                // The exit may say success while the execution evidence is
                // missing. That identity is the obligation, not the file list.
                let key = prepared.identity.key().map_err(Exit::Fail)?;
                if !effects.unresolved_external_operations.contains(&key) {
                    effects.unresolved_external_operations.push(key);
                }
            }
            // A live workspace child is tracked separately until its durable
            // background terminal fact commits. Its id is exact bookkeeping.
            if let Some(child) = child {
                effects
                    .unresolved_external_operations
                    .push(format!("workspace-child:{child}"));
            }
            if prepared.tool_name == "batch" {
                let envelope = output.as_str().and_then(decode_fact_tool_result);
                for id in workspace_child_bindings(
                    "batch",
                    envelope.as_ref().and_then(|value| value.metadata.as_ref()),
                    envelope
                        .as_ref()
                        .and_then(|value| value.workspace_child.as_deref()),
                )
                .into_keys()
                {
                    let key = format!("workspace-child:{id}");
                    if !effects.unresolved_external_operations.contains(&key) {
                        effects.unresolved_external_operations.push(key);
                    }
                }
            }
            let mut result = ToolExecutionResultV1 {
                schema: TOOL_RESULT_SCHEMA.into(),
                identity: prepared.identity.clone(),
                prepared_digest: prepared.digest().map_err(Exit::Fail)?,
                outcome,
                exit_code,
                output,
                effects,
            };
            result.ensure_prepared(&prepared).map_err(Exit::Fail)?;
            if let Some(ledger) = &tools.ledger {
                ledger
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .observe_tool_receipt(&prepared.tool_name, &result);
            }
            // A verifier must bind the file identity established above, not
            // the legacy metadata row produced before the byte observation.
            if let (Some(agent), Some(ledger), Some(code), Some(mut envelope)) = (
                tools.agent.as_ref(),
                tools.ledger.as_ref(),
                result.exit_code,
                result.output.as_str().and_then(decode_fact_tool_result),
            ) {
                let mut projected = ledger
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .clone();
                let mut reports = Vec::new();
                let verification_call = crate::llm::ToolCall {
                    id: call.id.clone(),
                    name: call.name.clone(),
                    args: call.args.clone(),
                };
                agent
                    .record_prepared_tool_verification(
                        &verification_call,
                        code,
                        &mut envelope.text,
                        &mut envelope.metadata,
                        &mut projected,
                        &mut reports,
                    )
                    .await;
                agent.record_native_artifact_verification(
                    &verification_call,
                    &result,
                    &envelope.text,
                    &mut envelope.metadata,
                    &mut projected,
                    &mut reports,
                    tools
                        .context
                        .native_artifact_verifications
                        .as_ref()
                        .map(|scope| {
                            scope
                                .lock()
                                .unwrap_or_else(std::sync::PoisonError::into_inner)
                                .clone()
                        })
                        .as_ref(),
                );
                if let Some(ledger) = &tools.ledger {
                    ledger
                        .lock()
                        .unwrap_or_else(std::sync::PoisonError::into_inner)
                        .absorb_native_artifact_verifications(&projected, &call.name, &result);
                }
                // Only reports from this execution may acquire this digest.
                // Do not rebind a previous call's reports to a later effect.
                if let Some(current) = &tools.reports {
                    let mut current = current
                        .lock()
                        .unwrap_or_else(std::sync::PoisonError::into_inner);
                    for report in reports {
                        if !current.contains(&report) {
                            current.push(report);
                        }
                    }
                }
                result.output = serde_json::Value::String(
                    serde_json::to_string(&envelope)
                        .map_err(|error| Exit::Fail(ActorError::Schema(error.to_string())))?,
                );
            }
            Ok(result)
        }
    });
    Ok(PreparedToolExecution { prepared, execute })
}

fn observe_drifted_ledger_identities(
    root: &Path,
    recorded: &std::collections::BTreeMap<String, aster_effect::ToolFileIdentityV1>,
) -> Vec<(String, aster_effect::ToolFileIdentityV1)> {
    if recorded.is_empty() {
        return Vec::new();
    }
    let observed = crate::porcelain::observe_path_effects(
        root,
        crate::porcelain::PathDelta {
            paths: recorded.keys().cloned().collect(),
            incomplete: false,
            budget_exceeded: false,
            status_budget: false,
        },
    );
    if observed.completeness != ToolObservationCompleteness::Complete {
        return Vec::new();
    }
    observed
        .changes
        .into_iter()
        .filter_map(|change| {
            let expected = recorded.get(&change.path)?;
            (expected != &change.after).then_some((change.path, change.after))
        })
        .collect()
}

fn append_stable_pre_start_drift(
    root: &Path,
    effects: &mut ToolEffectObservationV1,
    drifted_before_start: &[(String, aster_effect::ToolFileIdentityV1)],
) {
    if drifted_before_start.is_empty()
        || effects.completeness != ToolObservationCompleteness::Complete
    {
        return;
    }
    let candidates: Vec<(&str, &aster_effect::ToolFileIdentityV1)> = drifted_before_start
        .iter()
        .filter(|(path, _)| !effects.changes.iter().any(|change| change.path == *path))
        .map(|(path, id)| (path.as_str(), id))
        .collect();
    if candidates.is_empty() {
        return;
    }
    let observed = crate::porcelain::observe_path_effects(
        root,
        crate::porcelain::PathDelta {
            paths: candidates
                .iter()
                .map(|(path, _)| (*path).to_string())
                .collect(),
            incomplete: false,
            budget_exceeded: false,
            status_budget: false,
        },
    );
    if observed.completeness != ToolObservationCompleteness::Complete {
        return;
    }
    let after_by_path: std::collections::HashMap<String, aster_effect::ToolFileIdentityV1> =
        observed
            .changes
            .into_iter()
            .map(|change| (change.path, change.after))
            .collect();
    let mut stable_additions = Vec::new();
    for (path, before_id) in candidates {
        if after_by_path.get(path) == Some(before_id) {
            stable_additions.push(aster_effect::ToolPathChangeV1 {
                path: path.to_string(),
                before: Some(before_id.clone()),
                after: before_id.clone(),
            });
        }
    }
    if stable_additions.is_empty() {
        return;
    }
    let mut candidate_effects = effects.clone();
    candidate_effects.changes.extend(stable_additions);
    candidate_effects
        .changes
        .sort_by(|left, right| left.path.cmp(&right.path));
    if !candidate_effects.exceeds_canonical_bound() && candidate_effects.validate().is_ok() {
        *effects = candidate_effects;
    }
}

fn is_malformed_read_batch_schema_denial(
    tools: &ExecutorTools,
    tool_name: &str,
    args: &serde_json::Value,
    evaluation: super::tool_results::PermissionEvaluation,
    has_argument_error: bool,
) -> bool {
    if !has_argument_error
        || evaluation.decision() != PermissionDecision::Deny
        || !crate::permissions::is_malformed_read_batch(tool_name, args)
    {
        return false;
    }
    let is_child = tools
        .agent
        .as_ref()
        .is_some_and(|agent| agent.is_child_run());
    if !is_child
        && tools.permission.check(tool_name, &serde_json::json!({})) == PermissionDecision::Deny
    {
        return false;
    }
    if let Some(checker) = tools.checker.as_deref() {
        if checker.check(tool_name, &serde_json::json!({"file_path": "a"}))
            == PermissionDecision::Deny
        {
            return false;
        }
        if let Some(file_path) = args.get("file_path").and_then(serde_json::Value::as_str) {
            if checker.check(tool_name, &serde_json::json!({"file_path": file_path}))
                == PermissionDecision::Deny
            {
                return false;
            }
        }
        if matches!(
            checker.denial_code(tool_name, args),
            Some(
                "workspace_boundary_escape" | "symlink_boundary_escape" | "catastrophic_operation"
            )
        ) {
            return false;
        }
    }
    true
}

fn permission_refusal_hint(
    reason: &str,
    tool: &str,
    args: &serde_json::Value,
    tools: &ExecutorTools,
) -> String {
    if reason == "symlink_boundary_escape" {
        if let Some((link, target)) = tools
            .context
            .workspace_services
            .local_root()
            .and_then(|root| crate::permissions::denied_shell_link(root, tool, args))
        {
            return format!(
                "; hint=workspace symbolic link {link:?} resolves outside the workspace to {target:?}. Use an authorized workspace-local executable. For Python virtual environments, if authorized, create a fresh environment with python3 -m venv --copies <new-directory> and restore dependencies. Chat approval cannot override this denial"
            );
        }
    }
    match reason {
        "symlink_boundary_escape" => "; hint=a workspace path crosses a symbolic link. If its resolved target is confirmed inside the workspace, use that path directly. Requests for approval in chat cannot clear this hard denial".into(),
        "workspace_boundary_escape" => "; hint=use an authorized workspace path or report the missing workspace access".into(),
        "catastrophic_operation" => catastrophic_bash_hint(args),
        "plan_mode_read_only" => "; hint=the session is in read-only Plan mode, so workspace mutations and command execution are denied; use read-only inspection tools or present the plan without modifying files".into(),
        "policy_denied"
            if args
                .get("command")
                .and_then(serde_json::Value::as_str)
                .is_some_and(|command| crate::permissions::shell::analyze(command).risk().is_hard_denial()) =>
        {
            catastrophic_bash_hint(args)
        }
        _ => actionable_denial_hint(args),
    }
}

fn catastrophic_bash_hint(args: &serde_json::Value) -> String {
    use crate::permissions::shell::{analyze, OpaqueConstruct, ShellRisk};

    let Some(command) = args.get("command").and_then(serde_json::Value::as_str) else {
        return actionable_denial_hint(args);
    };
    let analysis = analyze(command);
    if analysis
        .opaque_constructs()
        .any(|construct| construct == OpaqueConstruct::FunctionDefinition)
    {
        return "; hint=shell function definitions are hard-denied; inline the commands or run a workspace script instead. Requests for approval in chat cannot clear this hard denial".into();
    }
    match analysis.risk() {
        ShellRisk::RemoteCode => "; hint=piping fetched remote content into a shell or interpreter is hard-denied; download or inspect it in a workspace file without piping into a shell. Requests for approval in chat cannot clear this hard denial".into(),
        ShellRisk::Escalating => "; hint=privilege-escalation commands (such as sudo, su, or doas) are hard-denied; run without privilege escalation or report the required host prerequisite. Requests for approval in chat cannot clear this hard denial".into(),
        ShellRisk::Destructive => "; hint=destructive shell operations (such as 'rm -rf' on dynamic variables, globs, or paths outside the workspace, or writing to raw /dev devices) are hard-denied; use an explicit workspace-relative literal path (for example 'rm -rf ./tmp-dir') or remove files without '-rf'. Requests for approval in chat cannot clear this hard denial".into(),
        ShellRisk::Catastrophic => "; hint=catastrophic system-wide commands (such as recursive deletion of root/home/system directories, block-device writes, or host shutdown/kill-all) are hard-denied; use a workspace-scoped alternative. Requests for approval in chat cannot clear this hard denial".into(),
        _ => "; hint=this command matched a non-bypassable hard-denial rule; change the operation itself rather than only reformatting it. Requests for approval in chat cannot clear this hard denial".into(),
    }
}

/// Describe the shape of a refused shell command so an agent can correct it in
/// one retry instead of probing the denying authority with throwaway calls.
///
/// This is deliberately a static, side-effect-free read of the *declared*
/// arguments. It keys off the `command` field rather than the tool name, so
/// every shell-like tool benefits. It never guesses which rule fired (only the
/// checker knows that), and returns an empty string when nothing concrete is
/// available to report.
fn actionable_denial_hint(args: &serde_json::Value) -> String {
    let Some(command) = args.get("command").and_then(|value| value.as_str()) else {
        return String::new();
    };
    let statements = command
        .split(';')
        .filter(|part| !part.trim().is_empty())
        .count();
    let pipes = command.matches('|').count();
    let drive_paths = command
        .as_bytes()
        .windows(3)
        .filter(|window| {
            window[0].is_ascii_alphabetic()
                && window[1] == b':'
                && (window[2] == b'\\' || window[2] == b'/')
        })
        .count();
    let mut findings = Vec::new();
    if statements > 1 {
        findings.push(format!("{statements} statements"));
    }
    if pipes > 0 {
        findings.push(format!("{pipes} pipe(s)"));
    }
    if drive_paths > 0 {
        findings.push(format!("{drive_paths} absolute drive path(s)"));
    }
    if command.len() > 200 {
        findings.push(format!("{} chars", command.len()));
    }
    if findings.is_empty() {
        return String::new();
    }
    format!(
        "; hint=refused command shape: {}; use a different permitted action, such as one short command scoped to the workspace",
        findings.join(", ")
    )
}

#[cfg(test)]
mod command_shape_hint_tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn compound_invocation_explains_why_it_was_refused() {
        let command = "& \"C:\\Program Files\\Oracle\\VirtualBox\\VBoxManage.exe\" list runningvms; & \"D:\\tools\\vbox.exe\" show | Select-String VMState";
        let hint = actionable_denial_hint(&json!({ "command": command }));
        assert!(hint.contains("2 statements"), "{hint}");
        assert!(hint.contains("1 pipe(s)"), "{hint}");
        assert!(hint.contains("2 absolute drive path(s)"), "{hint}");
        assert!(hint.contains("one short command"), "{hint}");
    }

    #[test]
    fn simple_invocation_and_non_command_args_need_no_hint() {
        assert_eq!(
            actionable_denial_hint(&json!({ "command": "cmd /c drive-e2e.cmd" })),
            ""
        );
        assert_eq!(actionable_denial_hint(&json!({ "path": "a; b | c" })), "");
        assert_eq!(actionable_denial_hint(&json!({})), "");
    }
}

fn terminal_without_execution(
    prepared: ToolPreparedV1,
    outcome: ToolExecutionOutcome,
    output: String,
    hook_evaluated: bool,
) -> Result<PreparedToolExecution, ActorError> {
    let result = result_after_input_hook(&prepared, outcome, output, hook_evaluated)?;
    Ok(PreparedToolExecution {
        prepared,
        execute: Effect::succeed(result),
    })
}

fn result_after_input_hook(
    prepared: &ToolPreparedV1,
    outcome: ToolExecutionOutcome,
    output: String,
    hook_evaluated: bool,
) -> Result<ToolExecutionResultV1, ActorError> {
    let mut result = result_without_execution(prepared, outcome, output)?;
    if hook_evaluated {
        // Not entering a mutating tool body does not prove that its input hook
        // was pure. Read-only calls pass `hook_evaluated = false` above so
        // read-only hook refusals never lock mutating tools.
        result.effects = ToolEffectObservationV1::incomplete(
            "tool_effect_observation_incomplete: input hook ran before effective invocation stopped",
        );
        result
            .effects
            .unresolved_external_operations
            .push(prepared.identity.key()?);
    }
    Ok(result)
}

fn result_without_execution(
    prepared: &ToolPreparedV1,
    outcome: ToolExecutionOutcome,
    output: String,
) -> Result<ToolExecutionResultV1, ActorError> {
    Ok(ToolExecutionResultV1 {
        schema: TOOL_RESULT_SCHEMA.into(),
        identity: prepared.identity.clone(),
        prepared_digest: prepared.digest()?,
        outcome,
        exit_code: None,
        output: serde_json::Value::String(output),
        effects: ToolEffectObservationV1::complete(Vec::new()),
    })
}

#[derive(Default)]
pub(super) struct ReceiptDebt {
    pub paths: Vec<String>,
    pub results: Vec<(String, ToolExecutionResultV1)>,
    pub background_results: Vec<(String, ToolEffectObservationV1)>,
    pub projection_order: Vec<ReceiptProjection>,
    pub unresolved: std::collections::BTreeSet<String>,
    /// Malformed, conflicting, identity-mismatched or unsupported original
    /// evidence cannot prove a cache. This is independent of honest Unknown
    /// outcomes, which continue to block completion through `unresolved`.
    pub integrity_invalid: bool,
    /// Exact uncertainty asserted by validated original typed facts. Never
    /// derive this set by classifying the human-readable debt strings.
    pub validated_uncertainty: std::collections::BTreeSet<String>,
    cache_proof_events: Vec<CacheProofEvent>,
    validated_uncertainty_sources: Vec<ValidatedUncertaintySource>,
    prepared_fact_indices: std::collections::BTreeMap<String, usize>,
    terminal_fact_indices: std::collections::BTreeMap<String, usize>,
    background_required_proof_indices: std::collections::BTreeMap<String, usize>,
    settled_child_proof_indices: std::collections::BTreeMap<String, usize>,
    latest_uncertainty_indices: std::collections::BTreeMap<String, usize>,
    tool_fact_indices: Vec<usize>,
    background_fact_indices: Vec<usize>,
    pub settled_workspace_children: std::collections::BTreeSet<String>,
    /// Exact obligation keys discharged by a validated host-authorized
    /// `effect.reconciled` fact whose fact index strictly follows the key's
    /// latest uncertainty source (and only when `!integrity_invalid`).
    pub reconciled_obligations: std::collections::BTreeSet<String>,
    /// Legacy observation-only cache keys settled by an exact terminal and
    /// its original spawn binding. The value is the required terminal fact.
    pub settled_observation_gaps: std::collections::BTreeMap<String, (String, String)>,
}

struct CacheProofEvent {
    fact_index: usize,
    operation: CacheProofOperation,
}

enum CacheProofOperation {
    Prepared(String),
    Terminal(String),
    AssertedUncertainty(String),
    BackgroundReady(String),
    ChildSettled(String),
}

impl CacheProofOperation {
    fn phase(&self) -> u8 {
        match self {
            Self::Prepared(_) => 0,
            Self::Terminal(_) => 1,
            Self::AssertedUncertainty(_) | Self::BackgroundReady(_) => 2,
            Self::ChildSettled(_) => 3,
        }
    }
}

struct ValidatedUncertaintySource {
    fact_index: usize,
    key: String,
    background_fact_key: Option<String>,
}

impl ReceiptDebt {
    fn note_uncertainty_index(&mut self, fact_index: usize, key: &str) {
        self.latest_uncertainty_indices
            .entry(key.to_owned())
            .and_modify(|latest| *latest = (*latest).max(fact_index))
            .or_insert(fact_index);
    }

    fn add_validated_uncertainty(&mut self, fact_index: usize, key: String) {
        self.note_uncertainty_index(fact_index, &key);
        self.unresolved.insert(key.clone());
        self.validated_uncertainty.insert(key.clone());
        self.validated_uncertainty_sources
            .push(ValidatedUncertaintySource {
                fact_index,
                key,
                background_fact_key: None,
            });
    }

    fn add_validated_background_uncertainty(
        &mut self,
        fact_index: usize,
        fact_key: &str,
        key: String,
    ) {
        self.note_uncertainty_index(fact_index, &key);
        self.unresolved.insert(key.clone());
        self.validated_uncertainty.insert(key.clone());
        self.validated_uncertainty_sources
            .push(ValidatedUncertaintySource {
                fact_index,
                key,
                background_fact_key: Some(fact_key.into()),
            });
    }

    fn projection_fact_index(&self, projection: &ReceiptProjection) -> Option<usize> {
        match projection {
            ReceiptProjection::Tool(index) => self.tool_fact_indices.get(*index).copied(),
            ReceiptProjection::Background(index) => {
                self.background_fact_indices.get(*index).copied()
            }
        }
    }

    pub(super) fn cache_proof_cursor(
        &self,
        claimed_uncertainty: &std::collections::BTreeSet<String>,
        claimed_background_keys: &std::collections::BTreeSet<String>,
    ) -> CacheProofCursor<'_> {
        CacheProofCursor::new(self, claimed_uncertainty, claimed_background_keys)
    }

    /// Compile the already-validated typed sources once. Source indices are
    /// proof boundaries, not a reordering of the original effect projection.
    fn build_cache_proof_events(&mut self) {
        for (key, fact_index) in std::mem::take(&mut self.prepared_fact_indices) {
            self.cache_proof_events.push(CacheProofEvent {
                fact_index,
                operation: CacheProofOperation::Prepared(key),
            });
        }
        for (key, fact_index) in std::mem::take(&mut self.terminal_fact_indices) {
            self.cache_proof_events.push(CacheProofEvent {
                fact_index,
                operation: CacheProofOperation::Terminal(key),
            });
        }
        for source in std::mem::take(&mut self.validated_uncertainty_sources) {
            let required_index = match source.background_fact_key.as_ref() {
                Some(key) => self.background_required_proof_indices.get(key).copied(),
                None => Some(source.fact_index),
            };
            if let Some(fact_index) = required_index {
                self.cache_proof_events.push(CacheProofEvent {
                    fact_index,
                    operation: CacheProofOperation::AssertedUncertainty(source.key),
                });
            }
        }
        for (key, fact_index) in std::mem::take(&mut self.background_required_proof_indices) {
            self.cache_proof_events.push(CacheProofEvent {
                fact_index,
                operation: CacheProofOperation::BackgroundReady(key),
            });
        }
        for (key, fact_index) in std::mem::take(&mut self.settled_child_proof_indices) {
            self.cache_proof_events.push(CacheProofEvent {
                fact_index,
                operation: CacheProofOperation::ChildSettled(key),
            });
        }
        self.cache_proof_events
            .sort_by_key(|event| (event.fact_index, event.operation.phase()));
    }

    // Small random-access diagnostic pins use the same production cursor;
    // recovery itself never rebuilds/scans this set at every prefix.
    #[cfg(test)]
    pub(super) fn validated_uncertainty_for(
        &self,
        projection: &ReceiptProjection,
    ) -> std::collections::BTreeSet<String> {
        let claims = self
            .cache_proof_events
            .iter()
            .filter_map(|event| match &event.operation {
                CacheProofOperation::Prepared(key)
                | CacheProofOperation::Terminal(key)
                | CacheProofOperation::AssertedUncertainty(key)
                | CacheProofOperation::ChildSettled(key) => Some(key.clone()),
                CacheProofOperation::BackgroundReady(_) => None,
            })
            .collect();
        let mut cursor = self.cache_proof_cursor(&claims, &std::collections::BTreeSet::new());
        cursor.advance_to(projection);
        cursor.into_proven_uncertainty()
    }

    #[cfg(test)]
    pub(super) fn background_proof_ready_for(
        &self,
        projection: &ReceiptProjection,
        claimed_background_keys: &std::collections::BTreeSet<String>,
    ) -> bool {
        self.cache_proof_cursor(&std::collections::BTreeSet::new(), claimed_background_keys)
            .advance_to(projection)
    }

    fn invalidate_evidence(&mut self, key: String) {
        self.integrity_invalid = true;
        self.unresolved.insert(key);
    }
}

pub(super) enum ReceiptProjection {
    Tool(usize),
    Background(usize),
}

/// A turn marker bounds verified local changes. It cannot erase uncertainty
/// about an invocation that never acquired an identity-bound terminal result.
impl ReceiptDebt {
    pub(super) fn proves_workspace_change_in(&self, owner: &ToolAdmissionIdentityV1) -> bool {
        !self.integrity_invalid
            && self.results.iter().any(|(_, result)| {
                result.identity.admission.as_ref() == Some(owner)
                    && result.has_complete_observation()
                    && result.effects.changes.iter().any(|change| {
                        !crate::porcelain::is_harness_path(&change.path)
                            && change.before.as_ref().is_some_and(|before| {
                                before.kind != change.after.kind
                                    || before.content_digest != change.after.content_digest
                                    || before
                                        .mode
                                        .zip(change.after.mode)
                                        .is_some_and(|(a, b)| a != b)
                            })
                    })
            })
    }
}

pub(super) fn fold_debt(facts: &[aster_effect::Fact]) -> ReceiptDebt {
    fold_receipts(facts, false)
}

/// The cache proof needs the same validation as recovery, including exact
/// typed terminals already covered by a turn marker. It never changes the
/// marker's ordinary unsettled-debt projection.
pub(super) fn fold_cache_evidence(facts: &[aster_effect::Fact]) -> ReceiptDebt {
    fold_receipts(facts, true)
}

fn fold_receipts(facts: &[aster_effect::Fact], include_covered: bool) -> ReceiptDebt {
    use std::collections::{BTreeMap, BTreeSet, VecDeque};
    let start = facts
        .iter()
        .rposition(|fact| fact.kind == TURN_COMPLETE_FACT_KIND)
        .map(|index| index + 1)
        .unwrap_or(0);
    let mut debt = ReceiptDebt::default();
    let covered_receipts = facts
        .iter()
        .filter(|fact| fact.kind == TURN_COMPLETE_FACT_KIND)
        .flat_map(|fact| {
            fact.payload
                .get("receipt_keys")
                .and_then(|value| value.as_array())
                .into_iter()
                .flatten()
        })
        .filter_map(|value| value.as_str())
        .collect::<BTreeSet<_>>();
    let covered_background = facts
        .iter()
        .filter(|fact| fact.kind == TURN_COMPLETE_FACT_KIND)
        .flat_map(|fact| {
            fact.payload
                .get("background_receipt_keys")
                .and_then(|value| value.as_array())
                .into_iter()
                .flatten()
        })
        .filter_map(|value| value.as_str())
        .collect::<BTreeSet<_>>();
    let mut prepared: BTreeMap<String, ToolPreparedV1> = BTreeMap::new();
    let mut terminals: BTreeMap<String, ToolExecutionResultV1> = BTreeMap::new();
    let mut legacy_calls: BTreeMap<String, RecordedCall> = BTreeMap::new();
    let mut legacy_results = BTreeSet::new();
    let mut active_calls = VecDeque::new();
    let mut confirmation_calls = BTreeSet::new();
    let mut refused_calls = BTreeSet::new();
    let mut protocol_one_calls = BTreeSet::new();
    let mut settled_children = BTreeSet::new();
    let mut child_bindings = BTreeMap::new();
    let mut child_binding_fact_indices = BTreeMap::new();
    let mut background_bindings = BTreeMap::new();
    let mut background_proof_requirements = Vec::new();
    let mut settled_background_claims = BTreeSet::new();
    let mut operator_reconciliations: Vec<(usize, Vec<String>)> = Vec::new();
    for (index, fact) in facts.iter().enumerate() {
        match fact.kind.as_str() {
            super::effect_reconciled::EFFECT_RECONCILED_FACT_KIND => {
                match super::effect_reconciled::EffectReconciledV1::validate_stored_fact(fact) {
                    Ok(reconciled) => {
                        operator_reconciliations
                            .push((index, reconciled.into_reconciled_obligations()));
                    }
                    Err(error) => debt.invalidate_evidence(format!(
                        "invalid-effect-reconciled:{}:{}",
                        fact.seq,
                        error.code()
                    )),
                }
            }
            super::recovery_unproved::RECOVERY_UNPROVED_FACT_KIND => {
                // A provenance gap is a host assertion, not execution or
                // verification evidence. Fold it over the entire log; no
                // turn marker or later receipt can discharge this v1 debt.
                let key = super::recovery_unproved::RecoveryUnprovedV1::validate_stored_fact(fact)
                    .and_then(|input| input.key());
                match key {
                    Ok(key) => debt.add_validated_uncertainty(index, key),
                    Err(error) => debt.invalidate_evidence(format!(
                        "invalid-recovery-unproved:{}:{}",
                        fact.seq,
                        error.code()
                    )),
                }
            }
            "tool.prepared" => {
                let parsed = fact
                    .payload
                    .get("prepared")
                    .and_then(|value| ToolPreparedV1::deserialize(value).ok());
                match parsed.and_then(|value| value.validate().ok().map(|_| value)) {
                    Some(value) => match value.identity.key() {
                        Ok(key) => {
                            if prepared.get(&key).is_some_and(|earlier| earlier != &value) {
                                debt.invalidate_evidence(format!("conflicting-preparation:{key}"));
                            }
                            debt.prepared_fact_indices
                                .entry(key.clone())
                                .or_insert(index);
                            prepared.insert(key, value);
                        }
                        Err(_) => {
                            debt.invalidate_evidence(format!("invalid-preparation:{}", fact.seq));
                        }
                    },
                    None => {
                        debt.invalidate_evidence(format!("invalid-preparation:{}", fact.seq));
                    }
                }
            }
            "tool.result" if fact.payload.get("receipt").is_some() => {
                let parsed = ToolExecutionResultV1::deserialize(&fact.payload["receipt"]);
                match parsed {
                    Ok(result) => {
                        let key = result.identity.key();
                        let valid = key
                            .as_ref()
                            .ok()
                            .and_then(|key| prepared.get(key))
                            .filter(|value| result.ensure_prepared(value).is_ok());
                        if let (Ok(key), Some(value)) = (key, valid) {
                            let display_key = format!(
                                "tool-result:{}:{}:{}",
                                result.identity.turn,
                                result
                                    .identity
                                    .cycle
                                    .saturating_add(u64::from(result.identity.batch_index)),
                                result.identity.tool_call_id
                            );
                            active_calls.retain(|active| active != &display_key);
                            if terminals
                                .get(&key)
                                .is_some_and(|earlier| earlier != &result)
                            {
                                debt.invalidate_evidence(format!("conflicting-terminal:{key}"));
                            }
                            debt.terminal_fact_indices
                                .entry(key.clone())
                                .or_insert(index);
                            if result.outcome == ToolExecutionOutcome::Unknown {
                                debt.add_validated_uncertainty(index, key.clone());
                            }
                            for operation in &result.effects.unresolved_external_operations {
                                debt.add_validated_uncertainty(index, operation.clone());
                            }
                            let envelope = result.output.as_str().and_then(decode_fact_tool_result);
                            let bindings = workspace_child_bindings(
                                &value.tool_name,
                                envelope
                                    .as_ref()
                                    .and_then(|envelope| envelope.metadata.as_ref()),
                                envelope
                                    .as_ref()
                                    .and_then(|value| value.workspace_child.as_deref()),
                            );
                            for child in result
                                .effects
                                .unresolved_external_operations
                                .iter()
                                .filter(|key| key.starts_with("workspace-child:"))
                            {
                                let binding = child
                                    .strip_prefix("workspace-child:")
                                    .and_then(|id| bindings.get(id))
                                    .cloned()
                                    .flatten()
                                    .filter(|binding| match binding {
                                        WorkspaceChildBinding::Process(source, _) => {
                                            result.identity.admission.as_ref().is_some_and(
                                                |admission| admission.run_id == *source,
                                            )
                                        }
                                        WorkspaceChildBinding::Subagent(binding) => binding.admits(
                                            &key,
                                            child
                                                .strip_prefix("workspace-child:")
                                                .unwrap_or_default(),
                                        ),
                                    });
                                if child_bindings
                                    .get(child)
                                    .is_some_and(|previous| previous != &binding)
                                {
                                    debt.invalidate_evidence(format!(
                                        "background-binding-conflict:{child}"
                                    ));
                                }
                                if binding.is_some() {
                                    child_binding_fact_indices
                                        .entry(child.clone())
                                        .or_insert(index);
                                }
                                child_bindings.insert(child.clone(), binding);
                            }
                            if include_covered || !covered_receipts.contains(key.as_str()) {
                                debt.paths.extend(
                                    result
                                        .effects
                                        .changes
                                        .iter()
                                        .map(|change| change.path.clone()),
                                );
                                debt.projection_order
                                    .push(ReceiptProjection::Tool(debt.results.len()));
                                debt.tool_fact_indices.push(index);
                                debt.results.push((value.tool_name.clone(), result.clone()));
                            }
                            terminals.insert(key, result);
                        } else {
                            debt.invalidate_evidence(format!(
                                "tool_effect_identity_mismatch:{}",
                                fact.seq
                            ));
                        }
                    }
                    Err(_) => {
                        debt.invalidate_evidence(format!(
                            "tool_effect_schema_unsupported:{}",
                            fact.seq
                        ));
                    }
                }
            }
            "model.turn" if index >= start && fact.payload["kind"] == "tool" => {
                // Mechanical legacy-key parsing never decides tool semantics.
                if let Some((turn, cycle)) = model_position(&fact.key) {
                    active_calls.clear();
                    let calls = fact.payload.get("call").into_iter().chain(
                        fact.payload
                            .get("also")
                            .and_then(|value| value.as_array())
                            .into_iter()
                            .flatten(),
                    );
                    for (offset, call) in calls.enumerate() {
                        let requires_confirmation = call
                            .get("needs_confirmation")
                            .and_then(|value| value.as_bool())
                            == Some(true);
                        let call = recorded_call_from(call);
                        let key = format!(
                            "tool-result:{turn}:{}:{}",
                            cycle.saturating_add(offset as u64),
                            call.id
                        );
                        active_calls.push_back(key.clone());
                        if fact
                            .payload
                            .get("tool_effect_protocol")
                            .and_then(|value| value.as_u64())
                            == Some(1)
                        {
                            protocol_one_calls.insert(key.clone());
                        }
                        if requires_confirmation {
                            confirmation_calls.insert(key.clone());
                        }
                        legacy_calls.insert(key, call);
                    }
                } else {
                    debt.invalidate_evidence(format!("legacy-invocation:{}", fact.seq));
                }
            }
            "tool.result"
                if index >= start
                    || fact
                        .payload
                        .get("unresolvedLegacy")
                        .and_then(|value| value.as_bool())
                        == Some(true) =>
            {
                active_calls.retain(|active| active != &fact.key);
                legacy_results.insert(fact.key.clone());
                debt.invalidate_evidence(format!("legacy-result:{}", fact.seq));
                if let Some(call) = legacy_calls.get(&fact.key) {
                    if fact.payload.get("ok").and_then(|value| value.as_bool()) == Some(true)
                        && crate::harness_loop::MUTATING_FILE_TOOLS.contains(&call.name.as_str())
                    {
                        if let Some(path) =
                            call.args.get("file_path").and_then(|value| value.as_str())
                        {
                            debt.paths.push(path.to_string());
                        }
                    }
                }
            }
            "confirmation.answered"
                if index >= start
                    && fact
                        .payload
                        .get("approved")
                        .and_then(|value| value.as_bool())
                        == Some(false) =>
            {
                if let Some(key) = active_calls.front() {
                    let exact = legacy_calls.get(key).is_some_and(|call| {
                        fact.payload
                            .get("tool_call_id")
                            .and_then(|value| value.as_str())
                            == Some(call.id.as_str())
                    }) && confirmation_calls.contains(key);
                    if exact {
                        if let Some(key) = active_calls.pop_front() {
                            refused_calls.insert(key);
                        }
                    }
                }
            }
            "budget.denied" if index >= start => {
                if let Some(key) = active_calls.front() {
                    let expected = key.replacen("tool-result:", "budget-denied:", 1);
                    let exact = fact.key == expected
                        && legacy_calls.get(key).is_some_and(|call| {
                            fact.payload
                                .get("toolCallId")
                                .and_then(|value| value.as_str())
                                == Some(call.id.as_str())
                        });
                    if exact {
                        // The scheduler stops this whole outstanding queue.
                        // These calls have a proven zero-execution boundary.
                        refused_calls.extend(active_calls.drain(..));
                    }
                }
            }
            kind if (kind == "background.output" && fact.payload["event"] == "exited")
                || kind == "subagent.settled" =>
            {
                let id = fact
                    .payload
                    .get("workspace_child")
                    .and_then(|value| value.as_str());
                let paths = fact
                    .payload
                    .get("changed_paths")
                    .and_then(|value| value.as_array());
                if let (Some(id), Some(paths)) = (id, paths) {
                    let observation = fact
                        .payload
                        .get("effects")
                        .and_then(|value| ToolEffectObservationV1::deserialize(value).ok())
                        .filter(|effects| effects.validate().is_ok());
                    let path_set = paths
                        .iter()
                        .filter_map(|value| value.as_str())
                        .collect::<BTreeSet<_>>();
                    let paths_match = observation.as_ref().is_some_and(|effects| {
                        path_set.len() == paths.len()
                            && effects
                                .changes
                                .iter()
                                .map(|change| change.path.as_str())
                                .collect::<BTreeSet<_>>()
                                == path_set
                    });
                    let evidence_valid = !id.is_empty()
                        && !fact.key.trim().is_empty()
                        && observation.is_some()
                        && paths_match
                        && fact.payload.get("task_id").and_then(|value| value.as_str()) == Some(id)
                        && if kind == "subagent.settled" {
                            fact.payload.get("background_subagent").and_then(|value| {
                                crate::tools::task::background_settlement::BackgroundChildBinding::deserialize(value).ok()
                            }).is_some()
                                && fact.payload.get("child_log_cut").is_some_and(|cut| {
                                    cut.get("seq").and_then(serde_json::Value::as_u64).is_some_and(|seq| seq > 0)
                                        && cut.get("digest").and_then(serde_json::Value::as_str).is_some_and(|digest| digest.len() == 64 && digest.bytes().all(|byte| byte.is_ascii_hexdigit()))
                                })
                        } else {
                            background_terminal_fields_valid(&fact.payload)
                        };
                    if !evidence_valid {
                        debt.invalidate_evidence(format!("background-evidence:{id}"));
                    }
                    // A confirmed exit with an honestly reported read gap is
                    // settled execution. Never let contradictory evidence clear it.
                    let execution_settled = evidence_valid
                        && observation.as_ref().is_some_and(|effects| {
                            let gap = effects.completeness
                                == ToolObservationCompleteness::Incomplete
                                && !effects.budget_exceeded;
                            if kind == "subagent.settled" {
                                !gap && effects.unresolved_external_operations.is_empty()
                            } else {
                                fact.payload["observation_incomplete"] == gap
                                    && background_terminal_settled(&fact.payload)
                            }
                        });
                    if evidence_valid {
                        let binding = workspace_child_bindings(
                            "subagent-settlement",
                            Some(&fact.payload),
                            Some(id),
                        )
                        .remove(id)
                        .flatten();
                        let child = format!("workspace-child:{id}");
                        if background_bindings
                            .get(&child)
                            .is_some_and(|previous| previous != &binding)
                        {
                            debt.invalidate_evidence(format!("background-terminal-conflict:{id}"));
                        }
                        // A timed-out scan may have returned no paths at all.
                        // Keep the child open for reconciliation without
                        // treating a known exit as an uncertain invocation.
                        let complete = execution_settled
                            && (kind != "background.output"
                                || fact.payload["observation_timed_out"] != true);
                        if complete {
                            settled_background_claims.insert(child.clone());
                        } else {
                            debt.add_validated_background_uncertainty(
                                index,
                                &fact.key,
                                if execution_settled {
                                    child.clone()
                                } else {
                                    format!("background-evidence:{id}")
                                },
                            );
                        }
                        background_proof_requirements.push((
                            fact.key.clone(),
                            index,
                            child.clone(),
                            complete,
                        ));
                        background_bindings.insert(child, binding);
                        if let Some(effects) = observation.as_ref() {
                            for operation in &effects.unresolved_external_operations {
                                debt.add_validated_background_uncertainty(
                                    index,
                                    &fact.key,
                                    operation.clone(),
                                );
                            }
                        }
                    }
                    if include_covered || !covered_background.contains(fact.key.as_str()) {
                        if let Some(effects) = observation {
                            debt.projection_order
                                .push(ReceiptProjection::Background(debt.background_results.len()));
                            debt.background_fact_indices.push(index);
                            debt.background_results.push((fact.key.clone(), effects));
                        }
                        for path in paths {
                            match path.as_str() {
                                Some(path) => debt.paths.push(path.to_string()),
                                None => {
                                    debt.invalidate_evidence(format!("background-path:{id}"));
                                }
                            }
                        }
                    }
                } else {
                    debt.invalidate_evidence(format!("background-terminal-invalid:{}", fact.seq));
                }
            }
            _ => {}
        }
    }
    for (child, binding) in &background_bindings {
        if binding.is_some() && child_bindings.get(child) == Some(binding) {
            if settled_background_claims.contains(child) {
                settled_children.insert(child.clone());
            }
        } else {
            debt.invalidate_evidence(format!("background-terminal-unbound:{child}"));
        }
    }
    for (fact_key, terminal_at, child, complete) in background_proof_requirements {
        let binding_valid = background_bindings.get(&child).is_some_and(|binding| {
            binding.is_some() && child_bindings.get(&child) == Some(binding)
        });
        if let Some(spawn_at) = child_binding_fact_indices
            .get(&child)
            .filter(|_| binding_valid)
        {
            let required = terminal_at.max(*spawn_at);
            debt.background_required_proof_indices
                .insert(fact_key.clone(), required);
            if complete {
                debt.settled_observation_gaps.insert(
                    format!("background-receipt-incomplete:{fact_key}"),
                    (fact_key.clone(), child.clone()),
                );
                if let Some(id) = child.strip_prefix("workspace-child:") {
                    debt.settled_observation_gaps.insert(
                        format!("background-evidence:{id}"),
                        (fact_key, child.clone()),
                    );
                }
                debt.settled_child_proof_indices
                    .entry(child)
                    .and_modify(|earlier| *earlier = (*earlier).min(required))
                    .or_insert(required);
            }
        }
    }
    for (key, value) in &prepared {
        if !terminals.contains_key(key) && value.recovery != ToolRecoveryPolicy::ReplaySafe {
            // The final debt remains sticky, while prefix proof uses the
            // actual preparation/terminal interval rather than an assertion.
            if let Some(&prepared_index) = debt.prepared_fact_indices.get(key) {
                debt.note_uncertainty_index(prepared_index, key);
            }
            debt.unresolved.insert(key.clone());
            debt.validated_uncertainty.insert(key.clone());
        }
        // Typed preparations supersede only their exact legacy display key.
        let call_key = format!(
            "tool-result:{}:{}:{}",
            value.identity.turn,
            value
                .identity
                .cycle
                .saturating_add(u64::from(value.identity.batch_index)),
            value.identity.tool_call_id
        );
        legacy_calls.remove(&call_key);
        legacy_calls.remove(&format!(
            "tool-result:{}:{}:{}",
            value.identity.turn, value.identity.cycle, value.identity.tool_call_id
        ));
    }
    for key in legacy_calls.keys().filter(|key| {
        !legacy_results.contains(*key)
            && !refused_calls.contains(*key)
            && !protocol_one_calls.contains(*key)
    }) {
        debt.invalidate_evidence(format!("legacy-pending:{key}"));
    }
    for key in &settled_children {
        debt.unresolved.remove(key);
        debt.validated_uncertainty.remove(key);
    }
    if !debt.integrity_invalid {
        for (reconcile_index, keys) in operator_reconciliations {
            for key in keys {
                if debt
                    .latest_uncertainty_indices
                    .get(&key)
                    .is_some_and(|&source_index| reconcile_index > source_index)
                {
                    debt.unresolved.remove(&key);
                    debt.validated_uncertainty.remove(&key);
                    debt.reconciled_obligations.insert(key.clone());
                    if key.starts_with("workspace-child:") {
                        settled_children.insert(key.clone());
                    }
                    debt.settled_child_proof_indices
                        .entry(key)
                        .and_modify(|earlier| *earlier = (*earlier).min(reconcile_index))
                        .or_insert(reconcile_index);
                }
            }
        }
    }
    debt.settled_workspace_children = settled_children;
    // An original explicit external operation with the same opaque key wins.
    debt.settled_observation_gaps
        .retain(|key, _| !debt.unresolved.contains(key));
    debt.paths
        .retain(|path| !crate::porcelain::is_harness_path(path));
    debt.paths.sort();
    debt.paths.dedup();
    if include_covered {
        debt.build_cache_proof_events();
    }
    debt
}

/// Schema integrity is independent of whether these typed flags prove
/// settlement. A valid `unknown` disposition or `unproven` basis is honest
/// uncertainty; missing/unknown fields cannot prove cached provenance.
fn background_terminal_fields_valid(payload: &serde_json::Value) -> bool {
    use crate::tools::builtin::background::{BackgroundDisposition, ProcessSettlementBasis};
    [
        "process_settled",
        "execution_future_released",
        "output_facts_retained",
        "observation_incomplete",
        "timed_out",
        "cancelled",
        "output_complete",
    ]
    .iter()
    .all(|name| {
        payload
            .get(name)
            .and_then(|value| value.as_bool())
            .is_some()
    }) && ["process_released", "observation_timed_out"]
        .iter()
        .all(|name| payload.get(name).is_none_or(serde_json::Value::is_boolean))
        && payload
            .get("disposition")
            .and_then(|value| value.as_str())
            .is_some_and(|value| BackgroundDisposition::parse(value).is_ok())
        && payload
            .get("process_settlement_basis")
            .and_then(|value| value.as_str())
            .is_some_and(|value| ProcessSettlementBasis::parse(value).is_ok())
        && payload.get("exit_code").is_some_and(|value| {
            value.is_null()
                || value
                    .as_i64()
                    .is_some_and(|code| code >= 0 && i32::try_from(code).is_ok())
        })
        && ["source_run", "run"].iter().all(|name| {
            payload
                .get(name)
                .and_then(|value| value.as_str())
                .is_some_and(|value| !value.is_empty())
        })
}

/// Output capture and process settlement are separate facts. A cancelled or
/// outer-deadline-timed-out process may have partial output, and only the
/// opted-in backend's explicit drop contract plus complete workspace/evidence
/// settlement can clear it.
pub(crate) fn background_terminal_settled(payload: &serde_json::Value) -> bool {
    use crate::tools::builtin::background::{BackgroundDisposition, ProcessSettlementBasis};
    let disposition = payload
        .get("disposition")
        .and_then(|value| value.as_str())
        .and_then(|value| BackgroundDisposition::parse(value).ok());
    let basis = payload
        .get("process_settlement_basis")
        .and_then(|value| value.as_str())
        .and_then(|value| ProcessSettlementBasis::parse(value).ok());
    let flag = |name| payload.get(name).and_then(|value| value.as_bool());
    if flag("process_settled") != Some(true)
        // Legacy terminals predate the independent release evidence.
        || (payload.get("process_released").is_some() && flag("process_released") != Some(true))
        || flag("execution_future_released") != Some(true)
        || flag("output_facts_retained") != Some(true)
        || (disposition != Some(BackgroundDisposition::Completed)
            && flag("observation_incomplete") != Some(false))
    {
        return false;
    }
    match (disposition, basis) {
        (
            Some(BackgroundDisposition::Completed),
            Some(ProcessSettlementBasis::ExecutionReturned),
        ) => {
            flag("timed_out") == Some(false)
                && flag("cancelled") == Some(false)
                && flag("output_complete") == Some(true)
                && payload
                    .get("exit_code")
                    .and_then(|value| value.as_i64())
                    .is_some_and(|code| code >= 0 && i32::try_from(code).is_ok())
        }
        (
            Some(BackgroundDisposition::Signalled),
            Some(ProcessSettlementBasis::ExecutionReturned),
        ) => {
            flag("timed_out") == Some(false)
                && flag("cancelled") == Some(false)
                && flag("output_complete") == Some(true)
                && payload
                    .get("exit_code")
                    .is_some_and(|value| value.is_null())
        }
        (
            Some(BackgroundDisposition::Cancelled),
            Some(ProcessSettlementBasis::BackendDropContract),
        ) => {
            flag("timed_out") == Some(false)
                && flag("cancelled") == Some(true)
                && flag("output_complete") == Some(false)
                && payload
                    .get("exit_code")
                    .is_some_and(|value| value.is_null())
        }
        (
            Some(BackgroundDisposition::TimedOut),
            Some(ProcessSettlementBasis::BackendDropContract),
        ) => {
            flag("timed_out") == Some(true)
                && flag("cancelled") == Some(false)
                && flag("output_complete") == Some(false)
                && payload
                    .get("exit_code")
                    .is_some_and(|value| value.is_null())
        }
        (Some(BackgroundDisposition::Failed), Some(ProcessSettlementBasis::AdmissionRefused)) => {
            // A typed pre-spawn refusal has no exit status to report.
            flag("timed_out") == Some(false)
                && flag("cancelled") == Some(false)
                && flag("output_complete") == Some(false)
                && payload
                    .get("exit_code")
                    .is_some_and(|value| value.is_null())
        }
        _ => false,
    }
}

fn model_position(key: &str) -> Option<(u64, u64)> {
    let mut parts = key.split(':');
    if parts.next()? != "model" {
        return None;
    }
    let turn = parts.next()?.parse().ok()?;
    let cycle = parts.next()?.parse().ok()?;
    parts.next().is_none().then_some((turn, cycle))
}

#[cfg(test)]
mod tests;

#[derive(Clone, PartialEq, Eq)]
enum WorkspaceChildBinding {
    Process(String, String),
    Subagent(crate::tools::task::background_settlement::BackgroundChildBinding),
}

// Batch nesting is refused at admission; only its bounded direct results are evidence.
fn workspace_child_bindings(
    tool: &str,
    metadata: Option<&serde_json::Value>,
    root_child: Option<&str>,
) -> std::collections::BTreeMap<String, Option<WorkspaceChildBinding>> {
    let mut bindings = std::collections::BTreeMap::new();
    let nested = metadata
        .filter(|_| tool == "batch")
        .and_then(|value| value.get("results"))
        .and_then(serde_json::Value::as_array)
        .into_iter()
        .flatten()
        .take(crate::tools::builtin::MAX_BATCH_INVOCATIONS)
        .filter_map(|value| value.get("metadata"))
        .map(|value| {
            (
                value
                    .get("workspace_child")
                    .and_then(serde_json::Value::as_str),
                value,
            )
        });
    // The envelope's typed child field is authoritative for an ordinary receipt.
    for (id, value) in metadata
        .map(|value| (root_child, value))
        .into_iter()
        .chain(nested)
    {
        let Some(id) = id.filter(|id| !id.is_empty()) else {
            continue;
        };
        let binding = value
            .get("background_subagent")
            .filter(|value| !value.is_null())
            .and_then(|value| {
                crate::tools::task::background_settlement::BackgroundChildBinding::deserialize(
                    value,
                )
                .ok()
            })
            .map(WorkspaceChildBinding::Subagent)
            .or_else(|| {
                value
                    .get("source_run")
                    .and_then(serde_json::Value::as_str)
                    .filter(|source| !source.is_empty())
                    .zip(
                        value
                            .get("run")
                            .and_then(serde_json::Value::as_str)
                            .filter(|run| !run.is_empty()),
                    )
                    .map(|(source, run)| {
                        WorkspaceChildBinding::Process(source.to_owned(), run.to_owned())
                    })
            });
        bindings
            .entry(id.to_owned())
            .and_modify(|prior| {
                if *prior != binding {
                    *prior = None;
                }
            })
            .or_insert(binding);
    }
    bindings
}

pub(super) fn observe_live_child(
    ledger: &Arc<Mutex<crate::harness_loop::MutationLedger>>,
    metadata: Option<&serde_json::Value>,
    tool: &str,
) {
    let root_child = metadata
        .and_then(|value| value.get("workspace_child"))
        .and_then(serde_json::Value::as_str);
    for child in workspace_child_bindings(tool, metadata, root_child).into_keys() {
        ledger
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .observe_tool(
                "background",
                0,
                Some(&serde_json::json!({"workspace_child": child})),
            );
    }
}
