use super::{AgentEvent, ToolCommand};
#[cfg(test)]
use crate::llm::ToolCall;
#[cfg(test)]
use crate::tools::ToolInvocation;
use crate::tools::{ToolContext, ToolErrorKind, ToolExecutor, ToolResult, ToolStreamEvent};
use base64::engine::general_purpose::STANDARD as BASE64_STANDARD;
use base64::Engine;
use futures::FutureExt;
use serde_json::Value;
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::mpsc;

// Strictly > `parallel_execution::SETTLEMENT_GRACE` (6.5s) and
// `porcelain::GIT_QUERY_TIMEOUT` (5s) + reap slack so cancelling `bash`, `task`,
// or `parallel_task` completes its own settlement instead of being dropped
// mid-settle and booking permanent `Unknown` debt.
const TOOL_CANCELLATION_SETTLE_GRACE: Duration = Duration::from_secs(7);

// Settlement cushion added to the outer deadline of `bash` when `bash` owns a
// timeout >= 1s so `bash`'s own `CaptureStop::TimedOut` kills, reaps, and
// settles cleanly before the outer wrapper cancels the invocation mid-flight.
const BASH_OUTER_TIMEOUT_CUSHION_MS: u64 = 5_000;

/// Compute the outer per-tool deadline enforced by `execute_tool_with_deadline`.
///
/// Composite subagent orchestrators (`task`, `parallel_task`) are never wrapped
/// in the single-leaf-tool `tool_timeout_ms`: their children already inherit
/// tightened `max_execution_time_ms`, `max_tool_rounds`, `llm_api_timeout_ms`,
/// leaf `tool_timeout_ms`, and caller cancellation. Wrapping `task` in the same
/// leaf timeout guarantees parent-before-child deadline inversion.
///
/// For `bash`, an explicit caller `args.timeout` (e.g. `1800000` for a test
/// suite) is honored up to `PROGRESS_HARD_CEILING_MS` and the remaining run
/// budget, and any `bash` timeout >= 1s receives a settlement cushion so
/// `bash`'s own `CaptureStop::TimedOut` settles cleanly before outer
/// cancellation can fire.
pub(crate) fn effective_tool_timeout_ms(
    name: &str,
    args: &serde_json::Value,
    configured_timeout_ms: Option<u64>,
    remaining_execution_ms: Option<u64>,
) -> Option<u64> {
    match name {
        "task" | "parallel_task" => None,
        "bash" => {
            let declared_timeout_ms = args.get("timeout").and_then(Value::as_u64);
            let inner_timeout_ms = match declared_timeout_ms {
                Some(declared) => {
                    let bounded = declared
                        .clamp(1_000, crate::tools::builtin::bash::PROGRESS_HARD_CEILING_MS);
                    Some(remaining_execution_ms.map_or(bounded, |rem| bounded.min(rem.max(1))))
                }
                None => configured_timeout_ms.map(|configured| {
                    remaining_execution_ms.map_or(configured, |rem| configured.min(rem.max(1)))
                }),
            }?;
            if inner_timeout_ms >= 1_000 {
                Some(inner_timeout_ms.saturating_add(BASH_OUTER_TIMEOUT_CUSHION_MS))
            } else {
                Some(inner_timeout_ms)
            }
        }
        _ => configured_timeout_ms,
    }
}

fn cancelled_before_start(name: &str, message: String) -> ToolResult {
    let mut result = ToolResult::error_with_kind(
        name,
        message,
        ToolErrorKind::Cancelled {
            op: name.to_string(),
        },
    );
    result.metadata = Some(serde_json::json!({ "command_started": false }));
    result
}

pub(crate) async fn execute_tool_with_deadline(
    tool_executor: &ToolExecutor,
    name: &str,
    args: &serde_json::Value,
    ctx: &ToolContext,
    timeout_ms: Option<u64>,
) -> anyhow::Result<ToolResult> {
    let parent_cancellation = ctx.cancellation_token();
    if parent_cancellation.is_cancelled() {
        return Ok(cancelled_before_start(
            name,
            format!("Tool '{}' cancelled by caller", name),
        ));
    }

    let invocation_cancellation = parent_cancellation.child_token();
    let invocation_ctx = ctx
        .clone()
        .with_cancellation(invocation_cancellation.clone())
        .with_tool_timeout_ms(timeout_ms);
    let effective_timeout_ms =
        effective_tool_timeout_ms(name, args, timeout_ms, ctx.remaining_execution_ms());
    let can_drop_on_cancel = tool_executor
        .registry()
        .capabilities(name, args)
        .is_some_and(|tool| tool.read_only && tool.idempotent && tool.cancellation_safe);
    let execution = tool_executor.execute_with_context(name, args, &invocation_ctx);
    tokio::pin!(execution);

    enum Stop {
        Cancelled,
        TimedOut(u64),
    }

    let stop = match effective_timeout_ms {
        Some(timeout_ms) => {
            tokio::select! {
                biased;
                result = &mut execution => return result,
                _ = invocation_cancellation.cancelled() => Stop::Cancelled,
                _ = tokio::time::sleep(Duration::from_millis(timeout_ms)) => {
                    Stop::TimedOut(timeout_ms)
                }
            }
        }
        None => {
            tokio::select! {
                biased;
                result = &mut execution => return result,
                _ = invocation_cancellation.cancelled() => Stop::Cancelled,
            }
        }
    };

    invocation_cancellation.cancel();
    let settled = if can_drop_on_cancel && matches!(stop, Stop::Cancelled) {
        // Give a cancellation-aware read its ready result before dropping the future.
        execution.as_mut().now_or_never()
    } else {
        tokio::time::timeout(TOOL_CANCELLATION_SETTLE_GRACE, &mut execution)
            .await
            .ok()
    };
    match (&stop, settled) {
        (Stop::Cancelled, Some(result)) => {
            // The original invocation returned its own terminal evidence.
            return result;
        }
        (Stop::TimedOut(timeout_ms), Some(Ok(mut result))) => {
            // The invocation settled cleanly after cancellation; preserve its
            // observed metadata (such as `changed_paths`) while reporting the
            // timeout error kind.
            result.error_kind = Some(ToolErrorKind::Timeout {
                op: name.to_string(),
                duration_ms: *timeout_ms,
            });
            if result.exit_code == 0 {
                result.exit_code = 1;
            }
            if !result.output.contains("timed out") {
                result.output = if result.output.is_empty() {
                    format!("Tool '{}' timed out after {}ms", name, timeout_ms)
                } else {
                    format!(
                        "{}\n\nTool '{}' timed out after {}ms",
                        result.output, name, timeout_ms
                    )
                };
            }
            return Ok(result);
        }
        _ => {}
    }

    match stop {
        Stop::Cancelled => Ok(ToolResult::error_with_kind(
            name,
            format!("Tool '{}' cancelled by caller", name),
            ToolErrorKind::Cancelled {
                op: name.to_string(),
            },
        )),
        Stop::TimedOut(timeout_ms) => Ok(ToolResult::error_with_kind(
            name,
            format!("Tool '{}' timed out after {}ms", name, timeout_ms),
            ToolErrorKind::Timeout {
                op: name.to_string(),
                duration_ms: timeout_ms,
            },
        )),
    }
}

impl crate::agent::TurnEngine {
    #[cfg(test)]
    pub(super) async fn execute_delegated_plan_tool(
        &self,
        tool_name: &str,
        args: &Value,
        session_id: Option<&str>,
        event_tx: &Option<mpsc::Sender<AgentEvent>>,
        cancel_token: &tokio_util::sync::CancellationToken,
    ) -> (String, i32, bool, Option<Value>) {
        let call_id = format!("plan-{}-{}", tool_name, uuid::Uuid::new_v4());
        let capability_turn = match self
            .capability_runtime
            .as_ref()
            .map(|runtime| runtime.begin_turn(0))
            .transpose()
        {
            Ok(turn) => turn,
            Err(error) => {
                return (
                    format!("Capability orchestration Turn admission failed: {error}"),
                    1,
                    true,
                    None,
                );
            }
        };
        let scoped_cancellation = capability_turn
            .as_ref()
            .map(crate::capability::AgentCapabilityTurn::cancellation)
            .unwrap_or_else(|| cancel_token.clone());
        let scoped_tool_context = capability_turn.as_ref().map_or_else(
            || self.tool_context.clone(),
            |turn| {
                self.tool_context
                    .clone()
                    .with_capability_context(turn.tool_context())
            },
        );
        let synthetic_call = ToolCall {
            id: call_id.clone(),
            name: tool_name.to_string(),
            args: args.clone(),
        };
        self.config.rl_trajectory_recorder.record_tool_call(
            session_id.unwrap_or(""),
            0,
            &synthetic_call,
        );
        let started = std::time::Instant::now();
        let mut normalized = self
            .invoke_model_tool(
                ToolInvocation::agent(
                    call_id.clone(),
                    tool_name.to_string(),
                    args.clone(),
                    Vec::new(),
                ),
                session_id,
                event_tx,
                &scoped_cancellation,
                &scoped_tool_context,
            )
            .await;
        if let Some(turn) = capability_turn.as_ref() {
            match turn.close().await {
                Ok(report) if report.is_clean() => {}
                Ok(report) => {
                    normalized = super::tool_result_runtime::NormalizedToolResult::from_execution(
                        Err(anyhow::anyhow!(
                            "Capability orchestration Turn close was incomplete (tasks failed: {}, tasks timed out: {}, child scopes failed: {}, child scopes timed out: {}, effects failed: {}, effects timed out: {})",
                            report.tasks_failed,
                            report.tasks_timed_out,
                            report.child_scopes_failed,
                            report.child_scopes_timed_out,
                            report.effects_failed,
                            report.effects_timed_out,
                        )),
                    );
                }
                Err(error) => {
                    normalized = super::tool_result_runtime::NormalizedToolResult::from_execution(
                        Err(anyhow::Error::new(error)),
                    );
                }
            }
        }
        self.config.rl_trajectory_recorder.record_tool_result(
            session_id.unwrap_or(""),
            0,
            &call_id,
            tool_name,
            &normalized.output,
            normalized.exit_code,
            started.elapsed().as_millis() as u64,
            &normalized.metadata,
            normalized
                .error_kind
                .as_ref()
                .map(|kind| format!("{kind:?}")),
        );

        if let Some(tx) = event_tx {
            tx.send(AgentEvent::ToolEnd {
                id: call_id,
                name: tool_name.to_string(),
                args: Some(args.clone()),
                output: normalized.output.clone(),
                exit_code: normalized.exit_code,
                metadata: normalized.metadata.clone(),
                error_kind: normalized.error_kind.clone(),
            })
            .await
            .ok();
        }

        (
            normalized.output,
            normalized.exit_code,
            normalized.is_error,
            normalized.metadata,
        )
    }

    /// Execute a tool, applying the configured timeout if set.
    ///
    /// On timeout, returns an error describing which tool timed out and after
    /// how many milliseconds. The caller converts this to a tool-result error
    /// message that is fed back to the LLM.
    async fn execute_tool_timed(
        &self,
        executor: &ToolExecutor,
        name: &str,
        args: &serde_json::Value,
        ctx: &ToolContext,
    ) -> anyhow::Result<crate::tools::ToolResult> {
        execute_tool_with_deadline(executor, name, args, ctx, self.config.tool_timeout_ms).await
    }

    /// Execute a tool through the lane queue (if configured) or directly.
    pub(crate) async fn execute_tool_queued_or_direct(
        &self,
        executor: &Arc<ToolExecutor>,
        name: &str,
        args: &serde_json::Value,
        ctx: &ToolContext,
    ) -> anyhow::Result<crate::tools::ToolResult> {
        if ctx.is_cancelled() {
            return Ok(cancelled_before_start(
                name,
                format!("Tool '{}' cancelled by caller", name),
            ));
        }

        // A queue worker already owns the scheduling slot for this invocation
        // scope. Re-submitting an orchestrator's nested call to the same lane
        // can deadlock when that lane has a single worker. Nested calls still
        // pass through ToolInvoker before reaching this backend, so hooks,
        // budget, timeout, cancellation, and sanitization remain in force.
        if ctx.is_inside_tool_queue() {
            return self.execute_tool_timed(executor, name, args, ctx).await;
        }

        if let Some(ref queue) = self.command_queue {
            let command = ToolCommand::new(
                Arc::clone(executor),
                name.to_string(),
                args.clone(),
                ctx.clone().with_tool_queue_scope(),
                self.config.tool_timeout_ms,
            );
            let cancellation = ctx.cancellation_token();
            let mut rx = tokio::select! {
                biased;
                _ = cancellation.cancelled() => {
                    return Ok(cancelled_before_start(
                        name,
                        format!("Tool '{}' cancelled while waiting for queue submission", name),
                    ));
                }
                rx = queue.submit_by_tool(name, Box::new(command)) => rx,
            };
            let queued = tokio::select! {
                biased;
                _ = cancellation.cancelled() => {
                    // Give the queued `ToolCommand` slightly more than its own
                    // inner settle grace (7s) while staying strictly below
                    // `executor_tools` (7.5s) and `RUN_CANCEL_GRACE` (8s).
                    let outer_grace = TOOL_CANCELLATION_SETTLE_GRACE + Duration::from_millis(250);
                    match tokio::time::timeout(outer_grace, &mut rx).await {
                        Ok(result) => result,
                        Err(_) => {
                            return Ok(ToolResult::error_with_kind(
                                name,
                                format!("Tool '{}' cancelled while waiting in the queue", name),
                                ToolErrorKind::Cancelled {
                                    op: name.to_string(),
                                },
                            ));
                        }
                    }
                }
                result = &mut rx => result,
            };
            match queued {
                Ok(Ok(value)) => {
                    let output = value["output"]
                        .as_str()
                        .ok_or_else(|| {
                            anyhow::anyhow!(
                                "Queue result missing 'output' field for tool '{}'",
                                name
                            )
                        })?
                        .to_string();
                    let exit_code = value["exit_code"].as_i64().unwrap_or(0) as i32;
                    let metadata = value
                        .get("metadata")
                        .filter(|value| !value.is_null())
                        .cloned();
                    let images = if let Some(stash_id) =
                        value.get("image_stash_id").and_then(Value::as_u64)
                    {
                        super::take_tool_queue_images(stash_id).unwrap_or_default()
                    } else {
                        // Legacy queue payloads inlined base64 under `images`.
                        value
                            .get("images")
                            .and_then(Value::as_array)
                            .map(|images| {
                                images
                                    .iter()
                                    .map(|image| {
                                        let data = image
                                            .get("data")
                                            .and_then(Value::as_str)
                                            .ok_or_else(|| {
                                                anyhow::anyhow!(
                                                    "Queue result has an image without base64 data for tool '{}'",
                                                    name
                                                )
                                            })?;
                                        let media_type = image
                                            .get("media_type")
                                            .and_then(Value::as_str)
                                            .ok_or_else(|| {
                                                anyhow::anyhow!(
                                                    "Queue result has an image without media_type for tool '{}'",
                                                    name
                                                )
                                            })?;
                                        let data = BASE64_STANDARD.decode(data).map_err(|error| {
                                            anyhow::anyhow!(
                                                "Queue result has invalid image data for tool '{}': {}",
                                                name,
                                                error
                                            )
                                        })?;
                                        Ok(crate::llm::Attachment::new(data, media_type))
                                    })
                                    .collect::<anyhow::Result<Vec<_>>>()
                            })
                            .transpose()?
                            .unwrap_or_default()
                    };
                    let error_kind = value
                        .get("error_kind")
                        .filter(|value| !value.is_null())
                        .cloned()
                        .map(serde_json::from_value)
                        .transpose()
                        .map_err(|error| {
                            anyhow::anyhow!(
                                "Queue result has invalid 'error_kind' for tool '{}': {}",
                                name,
                                error
                            )
                        })?;
                    return Ok(crate::tools::ToolResult {
                        name: name.to_string(),
                        output,
                        exit_code,
                        metadata,
                        images,
                        error_kind,
                        trust: crate::tools::ToolResultTrustV1::WorkspaceData,
                    });
                }
                Ok(Err(e)) => {
                    return Err(anyhow::anyhow!("Queued tool '{}' failed: {}", name, e));
                }
                Err(_) => {
                    return Err(anyhow::anyhow!(
                        "Queued tool '{}' result channel closed",
                        name
                    ));
                }
            }
        }
        self.execute_tool_timed(executor, name, args, ctx).await
    }
    /// Create a tool context with streaming support.
    ///
    /// When `event_tx` is Some, starts a forwarder task that converts
    /// `ToolStreamEvent::OutputDelta` into `AgentEvent::ToolOutputDelta`
    /// and sends them to the agent event channel. Scoped Agent calls register
    /// the bridge with their Turn supervisor; compatibility calls retain the
    /// channel-bounded legacy task.
    ///
    /// Returns the augmented `ToolContext`. The forwarder task runs until
    /// the tool-side sender is dropped (i.e., tool execution finishes).
    pub(crate) fn streaming_tool_context(
        &self,
        base_ctx: &ToolContext,
        event_tx: &Option<mpsc::Sender<AgentEvent>>,
        tool_id: &str,
        tool_name: &str,
    ) -> ToolContext {
        let mut ctx = base_ctx.clone();
        if let Some(agent_tx) = event_tx {
            let (tool_tx, mut tool_rx) = mpsc::channel::<ToolStreamEvent>(64);
            ctx.event_tx = Some(tool_tx);

            let agent_tx = agent_tx.clone();
            let tool_id = tool_id.to_string();
            let tool_name = tool_name.to_string();
            let cancel = base_ctx.cancellation_token();
            let forwarder = async move {
                loop {
                    let event = tokio::select! {
                        biased;
                        _ = cancel.cancelled() => break,
                        event = tool_rx.recv() => match event {
                            Some(event) => event,
                            None => break,
                        },
                    };
                    match event {
                        ToolStreamEvent::OutputDelta(delta) => {
                            let ev = AgentEvent::ToolOutputDelta {
                                id: tool_id.clone(),
                                name: tool_name.clone(),
                                delta,
                            };
                            // Bound delta backpressure so a paused/slow UI consumer
                            // never stalls tool pipe draining or 6s scope close.
                            tokio::select! {
                                biased;
                                _ = cancel.cancelled() => break,
                                sent = tokio::time::timeout(
                                    std::time::Duration::from_millis(100),
                                    agent_tx.send(ev),
                                ) => {
                                    if matches!(sent, Ok(Err(_))) {
                                        break;
                                    }
                                }
                            }
                        }
                    }
                }
                Ok::<(), crate::capability::CapabilityEffectError>(())
            };
            if let Some(capability) = base_ctx.capability_context() {
                if let Err(error) =
                    capability.spawn_foreground_task("tool.stream.forwarder", forwarder)
                {
                    tracing::warn!(%error, "Capability Tool stream bridge admission failed");
                }
            } else {
                tokio::spawn(async move {
                    let _ = forwarder.await;
                });
            }
        }
        ctx
    }
}

#[cfg(test)]
mod deadline_hierarchy_tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn composite_task_tools_are_never_wrapped_in_leaf_tool_timeout() {
        for tool in ["task", "parallel_task"] {
            assert_eq!(
                effective_tool_timeout_ms(tool, &json!({}), Some(120_000), Some(840_000)),
                None,
                "{tool} must not inherit leaf tool_timeout_ms"
            );
        }
    }

    #[test]
    fn bash_honors_explicit_timeout_over_resilience_default_and_adds_settle_cushion() {
        let declared = effective_tool_timeout_ms(
            "bash",
            &json!({ "command": "pytest", "timeout": 1_800_000 }),
            Some(120_000),
            Some(840_000),
        );
        assert_eq!(
            declared,
            Some(840_000 + BASH_OUTER_TIMEOUT_CUSHION_MS),
            "explicit bash timeout must clamp to remaining run budget (not 120s tool_timeout_ms) with settle cushion"
        );

        let without_run_budget = effective_tool_timeout_ms(
            "bash",
            &json!({ "command": "pytest", "timeout": 1_800_000 }),
            Some(120_000),
            None,
        );
        assert_eq!(
            without_run_budget,
            Some(1_800_000 + BASH_OUTER_TIMEOUT_CUSHION_MS)
        );
    }

    #[test]
    fn bash_without_explicit_timeout_keeps_session_cap_with_cushion_for_long_budgets() {
        assert_eq!(
            effective_tool_timeout_ms(
                "bash",
                &json!({ "command": "sleep 5" }),
                Some(120_000),
                None
            ),
            Some(120_000 + BASH_OUTER_TIMEOUT_CUSHION_MS)
        );
        // Sub-second test budgets keep their exact value so fast unit tests remain fast.
        assert_eq!(
            effective_tool_timeout_ms("bash", &json!({ "command": "sleep 5" }), Some(50), None),
            Some(50)
        );
        assert_eq!(
            effective_tool_timeout_ms("read", &json!({ "file_path": "a.rs" }), Some(120_000), None),
            Some(120_000)
        );
    }

    #[test]
    fn child_execution_budget_is_strictly_tighter_than_parent_remaining_budget() {
        assert_eq!(
            crate::tools::task::tighten_child_execution_budget_ms(Some(840_000), Some(840_000)),
            Some(830_000)
        );
        assert_eq!(
            crate::tools::task::tighten_child_execution_budget_ms(Some(840_000), Some(12_000)),
            Some(9_000)
        );
        assert_eq!(
            crate::tools::task::tighten_child_execution_budget_ms(None, Some(500)),
            Some(499)
        );
        assert_eq!(
            crate::tools::task::tighten_child_execution_budget_ms(Some(60_000), None),
            Some(60_000)
        );
    }
}
