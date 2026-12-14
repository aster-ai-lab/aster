use super::*;

use serde::Deserialize;

const PARALLEL_TASK_TOOL_DESCRIPTION: &str = "REMOVED from the model-visible registry (`HARNESS-CONV4`). Prefer `task` with multiple `tasks[]` items. Crate-internal only for unit tests that exercise the historical fan-out executor.";

/// Historical fan-out executor used by focused unit tests.
///
/// Not registered for models (`HARNESS-CONV4`). Production fan-out uses the
/// unified `task` tool with multiple `tasks[]` items. Keep this type
/// `pub(crate)` so hosts and SDKs cannot reintroduce a dual tool surface.
pub(crate) struct ParallelTaskTool {
    executor: Arc<TaskExecutor>,
}

impl ParallelTaskTool {
    /// Construct the historical fan-out executor for in-crate tests.
    pub(crate) fn new(executor: Arc<TaskExecutor>) -> Self {
        Self { executor }
    }

    pub(super) async fn execute_params(
        &self,
        params: ParallelTaskParams,
        ctx: &ToolContext,
        tool_name: &str,
        min_tasks: usize,
    ) -> Result<ToolOutput> {
        let started_at = std::time::Instant::now();
        let parent_cancellation = ctx.cancellation_token();
        let executor = self.executor.scoped_for_invocation(ctx);
        let watch = if params
            .tasks
            .iter()
            .all(|task| !task.background && executor.is_native_read_only_specialty(&task.agent))
        {
            None
        } else {
            Some(crate::porcelain::Watch::start(&ctx.workspace).await)
        };

        if params.tasks.len() < min_tasks {
            return Ok(invalid_delegation_argument(format!(
                "{tool_name} requires at least {min_tasks} task{}",
                if min_tasks == 1 { "" } else { "s" }
            )));
        }
        if params.tasks.len() > MAX_PARALLEL_TASKS_PER_CALL {
            return Ok(invalid_delegation_argument(format!(
                "{tool_name} accepts at most {MAX_PARALLEL_TASKS_PER_CALL} tasks"
            )));
        }
        if let Some((index, _)) = params
            .tasks
            .iter()
            .enumerate()
            .find(|(_, task)| task.background)
        {
            return Ok(invalid_delegation_argument(format!(
                "{tool_name} task {} cannot set background=true when fan-out options are used or multiple tasks are submitted; every branch is collected by the parent call",
                index + 1
            )));
        }
        if params.timeout_ms == Some(0) {
            return Ok(invalid_delegation_argument(format!(
                "{tool_name} timeout_ms must be at least 1"
            )));
        }
        {
            let mut seen = HashSet::new();
            for (index, task) in params.tasks.iter().enumerate() {
                if let Some(message) = refuse_blank_task_prompt(task) {
                    return Ok(invalid_delegation_argument(format!(
                        "{tool_name} task {}: {message}",
                        index + 1
                    )));
                }
                let fingerprint = task_content_fingerprint(task, &ctx.workspace.to_string_lossy());
                if !seen.insert(fingerprint) {
                    return Ok(invalid_delegation_argument(format!(
                        "{tool_name} task {} duplicates earlier in-call content (same agent/description/prompt/workspace); submit distinct work or a single task",
                        index + 1
                    )));
                }
            }
        }
        if let Some(min_success_count) = params.min_success_count {
            if !params.allow_partial_failure {
                return Ok(invalid_delegation_argument(format!(
                    "{tool_name} min_success_count requires allow_partial_failure=true"
                )));
            }
            if min_success_count == 0 || min_success_count > params.tasks.len() {
                return Ok(invalid_delegation_argument(format!(
                    "{tool_name} min_success_count must be between 1 and the task count ({})",
                    params.tasks.len()
                )));
            }
        }

        let task_count = params.tasks.len();
        let run = executor
            .execute_parallel_for_tool(
                params.tasks.clone(),
                ctx.agent_event_tx.clone(),
                parallel_execution::ParallelToolOptions {
                    parent_session_id: ctx.session_id.as_deref(),
                    timeout_ms: params.timeout_ms,
                    min_success_count: params.min_success_count,
                    allow_partial_failure: params.allow_partial_failure,
                    parent_cancellation: Some(&parent_cancellation),
                    parent_execution_deadline: ctx.execution_deadline(),
                },
            )
            .await;
        let results = run.results;

        let mut output = format!("Executed {} tasks concurrently:\n\n", task_count);
        let mut metadata_results = Vec::new();
        let source_anchor_counts = parallel_source_anchor_counts(&results);
        for (i, result) in results.iter().enumerate() {
            let status = if result.success { "[OK]" } else { "[ERR]" };
            let (formatted, truncated, discarded) = format_task_result_for_context(result);
            let (output_excerpt, _, _) = compact_task_output(&result.output);
            let source_anchors = &result.source_anchors[..source_anchor_counts[i]];
            metadata_results.push(serde_json::json!({
                "task_id": result.task_id,
                "session_id": result.session_id,
                "agent": result.agent,
                "success": result.success,
                "error_message": (!result.success).then(|| {
                    crate::text::truncate_utf8(&result.output, 1024).to_string()
                }),
                "output_excerpt": output_excerpt,
                "structured": result.structured,
                "source_anchors": source_anchors,
                "output_bytes": result.output.len(),
                "truncated_for_context": truncated,
                "discarded_bytes": discarded,
                "artifact_id": task_artifact_id(result),
                "artifact_uri": task_artifact_uri(result),
            }));
            if !result.completion.is_narrative() {
                if let Some(object) = metadata_results
                    .last_mut()
                    .and_then(serde_json::Value::as_object_mut)
                {
                    object.insert(
                        "completion".to_string(),
                        serde_json::to_value(&result.completion).unwrap_or(serde_json::Value::Null),
                    );
                }
            }
            output.push_str(&format!(
                "--- Task {} ({}) {} ---\n{}\n\n",
                i + 1,
                result.agent,
                status,
                formatted
            ));
        }

        let success_count = results.iter().filter(|result| result.success).count();
        let failed_count = results.len().saturating_sub(success_count);
        let all_success = failed_count == 0;
        let partial_failure = failed_count > 0 && success_count > 0;
        if params.allow_partial_failure && partial_failure {
            output.push_str(&format!(
                "Partial failure tolerated: {success_count} succeeded, {failed_count} failed.\n"
            ));
        }
        if run.timed_out {
            output.push_str(&format!(
                "Task fan-out timed out after {} ms; returned completed child results and marked unfinished children failed.\n",
                run.timeout_ms.unwrap_or_default()
            ));
        } else if run.returned_early {
            output.push_str(&format!(
                "Task fan-out returned after reaching min_success_count={}; unfinished children were marked failed.\n",
                run.min_success_count.unwrap_or_default()
            ));
        }

        let tool_success = all_success || (params.allow_partial_failure && success_count > 0);
        let mut output = if tool_success {
            ToolOutput::success(output)
        } else {
            ToolOutput::error(output)
        };
        if !tool_success && failed_count > 0 {
            output.error_kind = Some(crate::tools::ToolErrorKind::PartialFailure {
                failed: failed_count,
                total: results.len(),
            });
        }

        let (changed, observation_incomplete, verifier_complete) = match watch {
            Some(watch) => {
                let observed = watch
                    .finish_observed_with_revision(&ctx.workspace, false)
                    .await;
                (
                    observed.paths,
                    observed.incomplete,
                    !observed.incomplete && !observed.budget_exceeded,
                )
            }
            None => {
                let mut branch_effects = Vec::with_capacity(results.len());
                for result in &results {
                    if run.abandoned_task_ids.contains(&result.task_id) && result.agent != "plan" {
                        branch_effects.push(aster_effect::ToolEffectObservationV1::incomplete(
                            "tool_effect_observation_incomplete: abandoned child task did not settle before timeout",
                        ));
                        continue;
                    }
                    if let Some(effects) = executor.take_child_effects(&result.task_id) {
                        branch_effects.push(effects);
                        continue;
                    }
                    let child_session = if result.session_id.is_empty() {
                        format!("task-run-{}", result.task_id)
                    } else {
                        result.session_id.clone()
                    };
                    if crate::session_folder::child_effect_log_dir(&ctx.workspace, &child_session)
                        .is_ok_and(|dir| dir.exists())
                    {
                        branch_effects.push(crate::fact_control::collect_child_effects_from_log(
                            &ctx.workspace,
                            &child_session,
                        ));
                    } else {
                        branch_effects
                            .push(aster_effect::ToolEffectObservationV1::complete(Vec::new()));
                    }
                }
                let merged = crate::fact_control::merge_child_effect_observations(branch_effects);
                let verifier_complete = merged.completeness
                    == aster_effect::ToolObservationCompleteness::Complete
                    && merged.unresolved_external_operations.is_empty();
                let observation_incomplete = (merged.completeness
                    != aster_effect::ToolObservationCompleteness::Complete
                    && !merged.budget_exceeded)
                    || !merged.unresolved_external_operations.is_empty();
                let changed: Vec<String> = merged
                    .changes
                    .iter()
                    .map(|change| change.path.clone())
                    .collect();
                ctx.record_delegated_child_effects(merged);
                (changed, observation_incomplete, verifier_complete)
            }
        };
        for result in &results {
            adopt_dirtied_paths(
                ctx.session_id.as_deref(),
                &result.session_id,
                &ctx.workspace,
                &changed,
            );
        }
        let mut metadata = Some(serde_json::json!({
            "task_count": task_count,
            "result_count": results.len(),
            "success_count": success_count,
            "failed_count": failed_count,
            "all_success": all_success,
            "partial_failure": partial_failure,
            "allow_partial_failure": params.allow_partial_failure,
            "timeout_ms": params.timeout_ms,
            "timed_out": run.timed_out,
            "min_success_count": params.min_success_count,
            "returned_early": run.returned_early,
            "duration_ms": started_at.elapsed().as_millis().min(u128::from(u64::MAX)) as u64,
            "results": metadata_results,
        }));
        if observation_incomplete {
            if let Some(meta) = metadata.as_mut() {
                meta["observation_incomplete"] = serde_json::Value::Bool(true);
            }
        }
        if verifier_complete {
            executor.attach_verifier_report_if_read_only(&results, &changed, &mut metadata);
        }
        crate::porcelain::attach(&mut metadata, &changed);
        let cancelled_and_settled =
            !tool_success && parent_cancellation.is_cancelled() && !observation_incomplete;
        if cancelled_and_settled {
            if let Some(meta) = metadata.as_mut() {
                meta["command_cancelled"] = serde_json::Value::Bool(true);
            }
            output.error_kind = Some(crate::tools::ToolErrorKind::Cancelled {
                op: tool_name.to_string(),
            });
            let output = output.with_metadata(metadata.unwrap_or_else(|| serde_json::json!({})));
            let effective_exit_code = crate::tools::tool_output_exit_code(&output);
            ctx.record_cancelled_command(effective_exit_code);
            return Ok(output);
        }
        Ok(output.with_metadata(metadata.unwrap_or_else(|| serde_json::json!({}))))
    }
}

#[async_trait]
impl Tool for ParallelTaskTool {
    fn name(&self) -> &str {
        "parallel_task"
    }

    fn description(&self) -> &str {
        PARALLEL_TASK_TOOL_DESCRIPTION
    }

    fn parameters(&self) -> serde_json::Value {
        parallel_params::parallel_task_params_schema_for_agents(&self.executor.visible_agents())
    }

    fn definition(&self) -> ToolDefinition {
        let agents = self.executor.visible_agents();
        ToolDefinition {
            name: self.name().to_string(),
            description: self.description().to_string(),
            parameters: parallel_params::parallel_task_params_schema_for_agents(&agents),
        }
    }

    fn is_model_visible(&self) -> bool {
        false
    }

    fn delegates_causal_child_effects(&self, args: &serde_json::Value) -> bool {
        let Ok(params) = ParallelTaskParams::deserialize(args) else {
            return false;
        };
        !params.tasks.is_empty()
            && params.tasks.iter().all(|task| {
                !task.background && self.executor.is_native_read_only_specialty(&task.agent)
            })
    }

    async fn execute(&self, args: &serde_json::Value, ctx: &ToolContext) -> Result<ToolOutput> {
        let params: ParallelTaskParams = match ParallelTaskParams::deserialize(args) {
            Ok(params) => params,
            Err(error) => {
                return Ok(invalid_delegation_argument(format!(
                    "Invalid parallel_task parameters: {error}"
                )));
            }
        };
        self.execute_params(params, ctx, "parallel_task", 2).await
    }
}
