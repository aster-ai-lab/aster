//! Typed host definition commands reuse original nonexecuting admission and log resources.

use super::AgentSession;
use crate::error::{CodeError, Result};
use crate::goal_control::{
    DurableGoalDefinitionV1, GoalCommandKindV1, GoalControlCommandV1, GoalDefinitionCommandV1,
    GoalPlanCommandV1, GoalWaitCommandV1,
};
use crate::permissions::PermissionChecker;
use aster_effect::LogStore;

impl AgentSession {
    /// Generate a proposal for the bound Goal without accepting it or running tools.
    ///
    /// Uses the Goal's exact scope facts and the session's governed provider,
    /// scheduler and budget. Provider and parsing failures retain their sources.
    /// The Goal deadline includes scheduler waiting and structured repair calls.
    /// Closing the session or dropping this future cancels the request; no Goal
    /// facts or accepted progress are written by this method. An already running
    /// bounded fact read finishes before its admission lease is released.
    pub async fn generate_goal_plan(&self) -> Result<crate::planning::ExecutionPlan> {
        self.run_goal_plan(None, &mut || {}).await
    }

    /// Generate a proposal for a brand-new or revised Goal in memory without
    /// appending any Goal facts to the durable log.
    ///
    /// If planning fails, times out, or is cancelled, no half-baked Goal
    /// definition is left in the session log.
    pub async fn preview_goal_plan(
        &self,
        command: &GoalDefinitionCommandV1,
    ) -> Result<crate::planning::ExecutionPlan> {
        self.preview_goal_plan_with_activity(command, || {}).await
    }

    /// Streaming counterpart of [`Self::preview_goal_plan`] that invokes
    /// `on_activity` whenever the model emits reasoning, text, or tool deltas.
    pub async fn preview_goal_plan_with_activity(
        &self,
        command: &GoalDefinitionCommandV1,
        mut on_activity: impl FnMut() + Send,
    ) -> Result<crate::planning::ExecutionPlan> {
        if command.import_source.is_some() {
            return Err(goal_error(
                "goal.conflict: imported definitions require explicit source admission",
            ));
        }
        self.run_goal_plan(Some(command), &mut on_activity).await
    }

    /// Streaming counterpart of [`Self::generate_goal_plan`] that invokes
    /// `on_activity` whenever the model emits reasoning, text, or tool deltas.
    pub async fn generate_goal_plan_with_activity(
        &self,
        mut on_activity: impl FnMut() + Send,
    ) -> Result<crate::planning::ExecutionPlan> {
        self.run_goal_plan(None, &mut on_activity).await
    }

    async fn run_goal_plan(
        &self,
        draft: Option<&GoalDefinitionCommandV1>,
        on_activity: &mut (dyn FnMut() + Send),
    ) -> Result<crate::planning::ExecutionPlan> {
        let cancellation = self.session_cancel.child_token();
        let _cancel_on_drop = cancellation.clone().drop_guard();
        let planning = Box::pin(self.generate_goal_plan_request(draft, &cancellation, on_activity));
        if let Some(policy) = &self.config.goal_control {
            let expired = || {
                CodeError::Internal(
                    crate::goal_control::GoalControlError::Refused {
                        refusal: crate::goal_control::GoalRefusal::DeadlineExpired,
                        reason: "the Goal deadline also bounds planning",
                    }
                    .into(),
                )
            };
            let remaining = policy
                .deadline_unix_ms
                .get()
                .saturating_sub(host_clock_unix_ms()?);
            if remaining == 0 {
                return Err(expired());
            }
            tokio::time::timeout(std::time::Duration::from_millis(remaining), planning)
                .await
                .map_err(|_| expired())?
        } else {
            planning.await
        }
    }

    async fn generate_goal_plan_request(
        &self,
        draft: Option<&GoalDefinitionCommandV1>,
        cancellation: &tokio_util::sync::CancellationToken,
        on_activity: &mut (dyn FnMut() + Send),
    ) -> Result<crate::planning::ExecutionPlan> {
        let lease =
            super::execution_coordinator::ExecutionCoordinator::admit(self, "goal-plan").await?;
        let log = {
            let slot = self.run_admission.fact_log_slot();
            let mut shared = slot.lock().map_err(|_| {
                goal_error("goal.source_unavailable: original log slot is poisoned")
            })?;
            match shared.as_ref() {
                Some(log) => Some(std::sync::Arc::clone(log)),
                None if draft.is_some() => {
                    let directory =
                        crate::session_folder::effect_log_dir(&self.workspace, &self.session_id);
                    if directory.try_exists().map_err(goal_error)? {
                        let log = std::sync::Arc::new(
                            aster_effect::FileLog::open(directory).map_err(goal_log_error)?,
                        );
                        *shared = Some(std::sync::Arc::clone(&log));
                        Some(log)
                    } else {
                        None
                    }
                }
                None => {
                    return Err(goal_error(
                        "goal.not_found: plan generation requires a bound Goal",
                    ));
                }
            }
        };
        let session_id = self.session_id.clone();
        let workspace = self.tool_context.workspace_services.workspace_ref().clone();
        let saved_source = self.saved_durable_source();
        let configured_policy = self.config.work_policy.clone();
        let draft = draft.cloned();
        let planning = GoalPlanningContext::from_session(self);
        let read_cancellation = cancellation.clone();
        let read = tokio::task::spawn_blocking(move || -> Result<_> {
            // A cancelled bounded read retains admission until its actual completion.
            if read_cancellation.is_cancelled() {
                return Err(CodeError::TaskAdmissionCancelled { session_id });
            }
            let thread = crate::fact_control::thread_for_session(&session_id);
            let facts = match log {
                Some(log) => log
                    .read(&thread)
                    .map_err(|error| CodeError::Internal(error.into()))?,
                None => Vec::new(),
            };
            if let Some(source) = saved_source {
                source
                    .verify(&session_id, &facts)
                    .map_err(CodeError::Internal)?;
            }
            let goal = if let Some(command) = draft.as_ref() {
                let policy =
                    crate::work_policy::prepare_policy(&facts, &thread, configured_policy.as_ref())
                        .map_err(goal_error)?;
                let digest = policy
                    .policy
                    .as_ref()
                    .map(crate::WorkPolicyV1::digest)
                    .transpose()
                    .map_err(goal_error)?;
                crate::goal_control::prepare_definition(
                    &facts,
                    &session_id,
                    &workspace,
                    digest.as_deref(),
                    command,
                )
                .map_err(goal_error)?
                .definition
            } else {
                let policy = crate::work_policy::prepare_policy(&facts, &thread, None)
                    .map_err(|error| CodeError::Internal(error.into()))?;
                let digest = policy
                    .policy
                    .as_ref()
                    .map(crate::WorkPolicyV1::digest)
                    .transpose()
                    .map_err(|error| CodeError::Internal(error.into()))?;
                crate::goal_control::definition_from_facts(
                    &facts,
                    &session_id,
                    &workspace,
                    digest.as_deref(),
                )
                .map_err(|error| CodeError::Internal(error.into()))?
                .ok_or_else(|| {
                    goal_error("goal.not_found: plan generation requires a bound Goal")
                })?
            };
            if read_cancellation.is_cancelled() {
                return Err(CodeError::TaskAdmissionCancelled { session_id });
            }
            let (prompt, request) = planning.build_request(&goal, &facts, true)?;
            Ok((goal, prompt, request, lease))
        });
        let (goal, prompt, request, _lease) = tokio_util::task::AbortOnDropHandle::new(read)
            .await
            .map_err(|error| CodeError::Internal(error.into()))??;
        let agent_loop = super::agent_loop_runtime::build_agent_loop(self);
        let client =
            agent_loop.scoped_llm_client_for_parts(Some(&self.session_id), &None, cancellation);
        let analysis = crate::planning::LlmPlanner::pre_analyze_goal_streaming(
            &client,
            &request,
            &prompt,
            cancellation.clone(),
            Some(goal_planning_stream_idle_timeout()),
            on_activity,
        )
        .await;
        super::session_persistence::SessionPersistenceContext::from_session(self)
            .auto_save_if_enabled()
            .await;
        let analysis = analysis.map_err(|error| {
            error
                .downcast::<CodeError>()
                .unwrap_or_else(CodeError::Internal)
        })?;
        let mut plan = if analysis.requires_planning {
            analysis.execution_plan
        } else {
            let mut plan = crate::planning::ExecutionPlan::new(
                &goal.goal.description,
                crate::planning::Complexity::Simple,
            );
            plan.add_step(
                crate::planning::Task::new("task", &goal.goal.description)
                    .with_success_criteria(goal.goal.success_criteria.join("; ")),
            );
            plan
        };
        normalize_generated_goal_plan(&mut plan, &goal.goal);
        self.close_handle.mutate_immediate(|| plan)
    }

    /// Serialize a host's legacy goal state access against original Goal admission.
    /// The callback may access host metadata; it cannot start a Run or create a Goal.
    pub async fn with_legacy_goal_state<T, F, Fut>(&self, access: F) -> Result<T>
    where
        F: FnOnce() -> Fut,
        Fut: std::future::Future<Output = Result<T>>,
    {
        let lease = self
            .close_handle
            .mutate_immediate(|| self.run_admission.try_acquire(&self.session_id))??;
        let log = lease.nonexecuting_fact_log(&self.run_admission, &self.session_id)?;
        let _writer = log.try_writer_fence().map_err(goal_log_error)?;
        if self.goal_definition()?.is_some() {
            return Err(goal_error(
                "goal.host_driver_conflict: bound Goal excludes legacy state",
            ));
        }
        let value = access().await?;
        self.close_handle.mutate_immediate(|| value)
    }

    /// Admit a create/revise definition without starting a Run or calling a model.
    /// A bound definition does not grant execution; the goal driver has separate admission.
    pub fn apply_goal_definition(
        &self,
        command: GoalDefinitionCommandV1,
    ) -> Result<DurableGoalDefinitionV1> {
        self.apply_goal_definition_inner(command, false)
    }

    /// Admit an explicit Goal only when its initial structured planning request
    /// fits the selected model. An oversized request writes no new definition.
    pub fn apply_goal_definition_for_planning(
        &self,
        command: GoalDefinitionCommandV1,
    ) -> Result<DurableGoalDefinitionV1> {
        self.apply_goal_definition_inner(command, true)
    }

    fn apply_goal_definition_inner(
        &self,
        command: GoalDefinitionCommandV1,
        check_planning_context: bool,
    ) -> Result<DurableGoalDefinitionV1> {
        if command.import_source.is_some() {
            return Err(goal_error(
                "goal.conflict: imported definitions require explicit source admission",
            ));
        }
        self.close_handle.mutate_immediate(|| {
            let lease = self.run_admission.try_acquire(&self.session_id)?;
            let log = lease.nonexecuting_fact_log(&self.run_admission, &self.session_id)?;
            let writer = log.try_writer_fence().map_err(goal_log_error)?;
            let thread = crate::fact_control::thread_for_session(&self.session_id);
            let facts = log.read(&thread).map_err(goal_log_error)?;
            let (policy, prepared) = self.prepare_goal_definition(&facts, &thread, &command)?;
            let Some(pending) = prepared.pending else {
                return Ok(prepared.definition);
            };

            if check_planning_context {
                GoalPlanningContext::from_session(self).build_request(
                    &prepared.definition,
                    &facts,
                    false,
                )?;
            }
            self.admit_nonexecuting_standing(log.as_ref(), &facts, &thread)?;
            crate::work_policy::commit_policy(&log, &writer, &thread, &policy)
                .map_err(goal_error)?;
            let definition = append_goal(log.as_ref(), &thread, pending, prepared.definition)?;
            let previous = self.reply_language();
            let language = crate::prompts::resolve_product_output_language(
                previous
                    .as_deref()
                    .or(self.config.prompt_slots.output_language.as_deref()),
                &definition.goal.description,
            );
            self.tool_context.set_reply_language(language.as_deref());
            Ok(definition)
        })?
    }

    /// Import through the original owner/writer with a host's read-only source verifier.
    /// The verifier must check original bytes, description and pause posture against
    /// `command.import_source`. It is not exposed to tools and grants no Run authority.
    /// Exact replay needs no new source read. Close or dropping this future forbids commit.
    pub async fn apply_goal_import<F, Fut>(
        &self,
        command: GoalDefinitionCommandV1,
        verify_source: F,
    ) -> Result<DurableGoalDefinitionV1>
    where
        F: FnOnce() -> Fut,
        Fut: std::future::Future<Output = Result<()>>,
    {
        if command.import_source.is_none() {
            return Err(goal_error(
                "goal.conflict: import requires an explicit source",
            ));
        }
        let lease = self
            .close_handle
            .mutate_immediate(|| self.run_admission.try_acquire(&self.session_id))??;
        let log = lease.nonexecuting_fact_log(&self.run_admission, &self.session_id)?;
        let writer = log.try_writer_fence().map_err(goal_log_error)?;
        let thread = crate::fact_control::thread_for_session(&self.session_id);
        let facts = log.read(&thread).map_err(goal_log_error)?;
        let (policy, prepared) = self.prepare_goal_definition(&facts, &thread, &command)?;
        let Some(pending) = prepared.pending else {
            return self.close_handle.mutate_immediate(|| prepared.definition);
        };
        verify_source().await?;
        self.close_handle.mutate_immediate(|| {
            self.admit_nonexecuting_standing(log.as_ref(), &facts, &thread)?;
            crate::work_policy::commit_policy(&log, &writer, &thread, &policy)
                .map_err(goal_error)?;
            append_goal(log.as_ref(), &thread, pending, prepared.definition)
        })?
    }

    fn prepare_goal_definition(
        &self,
        facts: &[aster_effect::Fact],
        thread: &str,
        command: &GoalDefinitionCommandV1,
    ) -> Result<(
        crate::work_policy::PreparedPolicy,
        crate::goal_control::PreparedDefinition,
    )> {
        self.verify_saved_source(facts)?;
        let policy =
            crate::work_policy::prepare_policy(facts, thread, self.config.work_policy.as_ref())
                .map_err(goal_error)?;
        let digest = policy
            .policy
            .as_ref()
            .map(crate::WorkPolicyV1::digest)
            .transpose()
            .map_err(goal_error)?;
        let prepared = crate::goal_control::prepare_definition(
            facts,
            &self.session_id,
            self.tool_context.workspace_services.workspace_ref(),
            digest.as_deref(),
            command,
        )
        .map_err(goal_error)?;
        Ok((policy, prepared))
    }

    /// Propose or explicitly accept an original plan; no step result is accepted here.
    pub fn apply_goal_plan(&self, command: GoalPlanCommandV1) -> Result<DurableGoalDefinitionV1> {
        self.apply_goal_update(|facts, digest| {
            crate::goal_control::prepare_plan(
                facts,
                &self.session_id,
                self.tool_context.workspace_services.workspace_ref(),
                digest,
                &command,
            )
        })
    }

    /// Cancel a bound definition without deleting history or claiming Run settlement.
    /// An occupied session must first stop through its existing Run control path.
    pub fn apply_goal_control(
        &self,
        command: GoalControlCommandV1,
    ) -> Result<DurableGoalDefinitionV1> {
        self.apply_goal_update(|facts, digest| {
            crate::goal_control::prepare_control(
                facts,
                &self.session_id,
                self.tool_context.workspace_services.workspace_ref(),
                digest,
                &command,
            )
        })
    }

    /// Pause or cancel even while a Run is executing: in a goal-bound session that
    /// Run is a goal slice (possibly not yet recorded), so the original RunControl
    /// cancels and settles it first, then the control is recorded. A control the
    /// goal refuses, or an already recorded one replayed, cancels nothing. If the
    /// slice is recorded between that check and the record, the control conflicts
    /// with the Run already settled; re-read and retry. An old tick then refuses on
    /// its stale sequence. Resume only re-opens the goal; every later tick
    /// re-checks current host bounds.
    pub async fn control_goal(
        &self,
        command: GoalControlCommandV1,
        grace: std::time::Duration,
    ) -> Result<DurableGoalDefinitionV1> {
        if matches!(
            command.kind,
            GoalCommandKindV1::Pause | GoalCommandKindV1::Cancel
        ) {
            let facts = self.goal_facts()?;
            let prepared = crate::goal_control::prepare_control(
                &facts,
                &self.session_id,
                self.tool_context.workspace_services.workspace_ref(),
                self.configured_policy_digest(&facts)?.as_deref(),
                &command,
            )
            .map_err(goal_error)?;
            if prepared.pending.is_none() {
                return Ok(prepared.definition);
            }
            if !self.cancel_and_settle(grace, grace).await {
                return Err(goal_error(
                    "goal.receipt_unsettled: the running goal Run did not settle",
                ));
            }
        }
        self.apply_goal_control(command)
    }

    /// Declare a step wait, or observe one. Due waits read only this host's clock;
    /// a not-due or unchanged observation appends nothing (`recorded=false`).
    /// An observation makes its step ready again; it never accepts progress or starts a Run.
    pub fn apply_goal_wait(
        &self,
        command: GoalWaitCommandV1,
    ) -> Result<crate::goal_control::GoalWaitResultV1> {
        let now = host_clock_unix_ms()?;
        let mut recorded = false;
        let definition = self.apply_goal_update(|facts, digest| {
            let (admitted, prepared) = crate::goal_control::prepare_wait(
                facts,
                &self.session_id,
                self.tool_context.workspace_services.workspace_ref(),
                digest,
                &command,
                now,
            )?;
            recorded = admitted;
            Ok(prepared)
        })?;
        Ok(crate::goal_control::GoalWaitResultV1 {
            recorded,
            definition,
        })
    }

    fn apply_goal_update(
        &self,
        prepare: impl FnOnce(
            &[aster_effect::Fact],
            Option<&str>,
        ) -> std::result::Result<
            crate::goal_control::PreparedDefinition,
            crate::goal_control::GoalControlError,
        >,
    ) -> Result<DurableGoalDefinitionV1> {
        self.close_handle.mutate_immediate(|| {
            let lease = self.run_admission.try_acquire(&self.session_id)?;
            let log = lease.nonexecuting_fact_log(&self.run_admission, &self.session_id)?;
            let _writer = log.try_writer_fence().map_err(goal_log_error)?;
            let thread = crate::fact_control::thread_for_session(&self.session_id);
            let facts = log.read(&thread).map_err(goal_log_error)?;
            self.verify_saved_source(&facts)?;
            let policy = crate::work_policy::prepare_policy(
                &facts,
                &thread,
                self.config.work_policy.as_ref(),
            )
            .map_err(goal_error)?;
            let digest = policy
                .policy
                .as_ref()
                .map(crate::WorkPolicyV1::digest)
                .transpose()
                .map_err(goal_error)?;
            let prepared = prepare(&facts, digest.as_deref()).map_err(goal_error)?;
            let Some(pending) = prepared.pending else {
                return Ok(prepared.definition);
            };
            self.admit_nonexecuting_standing(log.as_ref(), &facts, &thread)?;
            append_goal(log.as_ref(), &thread, pending, prepared.definition)
        })?
    }

    pub(super) fn admit_nonexecuting_standing(
        &self,
        log: &aster_effect::FileLog,
        facts: &[aster_effect::Fact],
        thread: &str,
    ) -> Result<()> {
        let permission = self
            .runtime_permission_policy()
            .or_else(|| self.config.permission_policy.clone())
            .unwrap_or_default();
        let lanes = self
            .config
            .confirmation_policy
            .as_ref()
            .map(|policy| policy.yolo_lanes.iter().copied().collect::<Vec<_>>())
            .unwrap_or_default();
        let permission = permission.allow_yolo_lanes(lanes);
        let specs = crate::fact_control::lease_generation_specs(
            crate::fact_control::exposed_tool_specs(&self.tool_executor.definitions(), |name| {
                self.config.permission_checker.as_ref().map_or_else(
                    || permission.expose_to_model(name),
                    |checker| checker.expose_to_model(name),
                )
            }),
            &self.tool_executor,
        );
        let admitted_tools = specs
            .iter()
            .map(|spec| spec.name.clone())
            .collect::<Vec<_>>();
        let harness = self.config.harness.as_ref();
        let config = crate::fact_control::session_harness_config_with(
            self.config.max_tool_rounds,
            1_000_000,
            specs,
            harness.and_then(|options| options.step_limit),
            harness.and_then(|options| options.model_attempts),
        )
        .map_err(goal_error)?;
        crate::standing_context::admit(
            log,
            facts,
            &self.workspace,
            thread,
            None,
            &[],
            &admitted_tools,
            harness
                .and_then(|options| options.tool_budget)
                .or(config.tool_budget_limit()),
            config.step_limit_option(),
            config.model_attempts(),
        )
        .map_err(goal_error)?;
        Ok(())
    }

    /// Read the original definition source; snapshots and summaries cannot replace it.
    pub fn goal_definition(&self) -> Result<Option<DurableGoalDefinitionV1>> {
        let facts = self.goal_facts()?;
        let digest = self.policy_digest_from(&facts)?;
        crate::goal_control::definition_from_facts(
            &facts,
            &self.session_id,
            self.tool_context.workspace_services.workspace_ref(),
            digest.as_deref(),
        )
        .map_err(goal_error)
    }

    /// Conversation fact sequences eligible to bound a new Goal, read through
    /// the session's cached `FileLog` handle so a second handle never races
    /// the writer fence.
    pub fn goal_scope_sequences(&self) -> Result<Vec<u64>> {
        let facts = self.goal_facts()?;
        crate::fact_control::goal_scope_sequences_from_facts(&facts).map_err(goal_error)
    }

    /// Digest of the work policy admitted into this session's facts. A session
    /// built with a policy admits it before its first Run.
    pub fn work_policy_digest(&self) -> Result<Option<String>> {
        self.policy_digest_from(&self.goal_facts()?)
    }

    /// Exact host policy configured for this session. Fork callers use this to
    /// explicitly accept the identical policy instead of reconstructing it
    /// from optional transport metadata.
    pub fn work_policy(&self) -> Option<crate::WorkPolicyV1> {
        self.config.work_policy.clone()
    }

    /// Record the configured policy when the session is admitted, through the
    /// same owner and writer a goal definition uses. No policy writes nothing.
    pub(super) fn admit_configured_policy(&self) -> Result<()> {
        let Some(requested) = self.config.work_policy.as_ref() else {
            return Ok(());
        };
        let thread = crate::fact_control::thread_for_session(&self.session_id);
        // Replacement already holds the idle fence; an admitted immutable policy needs no write lease.
        if !crate::work_policy::prepare_policy(&self.goal_facts()?, &thread, Some(requested))
            .map_err(goal_error)?
            .is_pending()
        {
            return Ok(());
        }
        self.close_handle.mutate_immediate(|| {
            let lease = self.run_admission.try_acquire(&self.session_id)?;
            let log = lease.nonexecuting_fact_log(&self.run_admission, &self.session_id)?;
            let writer = log.try_writer_fence().map_err(goal_log_error)?;
            let thread = crate::fact_control::thread_for_session(&self.session_id);
            let facts = log.read(&thread).map_err(goal_log_error)?;
            self.verify_saved_source(&facts)?;
            let policy = crate::work_policy::prepare_policy(&facts, &thread, Some(requested))
                .map_err(goal_error)?;
            if !policy.is_pending() {
                return Ok(());
            }
            self.admit_nonexecuting_standing(log.as_ref(), &facts, &thread)?;
            crate::work_policy::commit_policy(&log, &writer, &thread, &policy).map_err(goal_error)
        })?
    }

    fn policy_digest_from(&self, facts: &[aster_effect::Fact]) -> Result<Option<String>> {
        let thread = crate::fact_control::thread_for_session(&self.session_id);
        let policy =
            crate::work_policy::prepare_policy(facts, &thread, None).map_err(goal_error)?;
        policy
            .policy
            .as_ref()
            .map(crate::WorkPolicyV1::digest)
            .transpose()
            .map_err(goal_error)
    }

    /// Refuse unless `step_id` is the current step of the bound Goal and
    /// `run_id` is the original Run its current slice admitted. A reference
    /// check only: it grants no authority and accepts no progress.
    pub fn check_goal_step_run(
        &self,
        goal_id: &str,
        goal_revision: u32,
        plan_revision: u32,
        step_id: &str,
        run_id: &str,
    ) -> Result<()> {
        let facts = self.goal_facts()?;
        let digest = self.policy_digest_from(&facts)?;
        let view = crate::goal_control::definition_from_facts(
            &facts,
            &self.session_id,
            self.tool_context.workspace_services.workspace_ref(),
            digest.as_deref(),
        )
        .map_err(goal_error)?
        .ok_or_else(|| goal_error("goal.not_found: no bound Goal"))?;
        if view.binding.goal_id != goal_id
            || view.binding.goal_revision != goal_revision
            || view.plan_revision != Some(plan_revision)
        {
            return Err(goal_error(
                "goal.evidence_stale: Goal or plan revision changed",
            ));
        }
        crate::goal_control::check_step_run(&facts, &view, step_id, run_id).map_err(goal_error)
    }

    /// Close goal slices whose original Run stopped before its owner's closeout:
    /// prepared but never executed, or stopped after its step was accepted.
    /// Nothing runs, replays or is re-accepted, and their usage stays unknown.
    /// An unknown tool outcome refuses (`goal.receipt_unsettled`) until the
    /// original receipt path settles it. A goal whose closure then holds is
    /// recorded completed. Returns how many facts were appended.
    pub fn reconcile_goal_slices(&self) -> Result<usize> {
        self.close_handle.mutate_immediate(|| {
            let lease = self.run_admission.try_acquire(&self.session_id)?;
            let log = lease.nonexecuting_fact_log(&self.run_admission, &self.session_id)?;
            let _writer = log.try_writer_fence().map_err(goal_log_error)?;
            let thread = crate::fact_control::thread_for_session(&self.session_id);
            let facts = log.read(&thread).map_err(goal_log_error)?;
            self.verify_saved_source(&facts)?;
            let digest = self.policy_digest_from(&facts)?;
            let workspace = self.tool_context.workspace_services.workspace_ref();
            let pending = crate::goal_control::reconcile_slices(
                &facts,
                &self.session_id,
                workspace,
                digest.as_deref(),
            )
            .map_err(goal_error)?;
            if !pending.is_empty() {
                log.append(&thread, &pending, None)
                    .map_err(goal_log_error)?;
            }
            let facts = log.read(&thread).map_err(goal_log_error)?;
            let completed = crate::goal_control::prepare_completion(
                &facts,
                &self.session_id,
                workspace,
                digest.as_deref(),
            )
            .map_err(goal_error)?;
            if let Some(completed) = &completed {
                log.append(&thread, std::slice::from_ref(completed), None)
                    .map_err(goal_log_error)?;
            }
            Ok(pending.len() + usize::from(completed.is_some()))
        })?
    }

    /// Inspect a tick without reserving, recovering or executing a Run.
    /// This is a point-in-time view, never execution authority. Without
    /// trusted host `goal_control` bounds a ready step reports `BudgetExhausted`.
    pub async fn preview_goal_tick(
        &self,
        command: &GoalControlCommandV1,
    ) -> Result<crate::goal_control::GoalTickDecisionV1> {
        let source = self.goal_tick_source()?;
        self.preview_goal_tick_with(command, source.as_ref()).await
    }

    /// Admit at most one original Run for an automatic tick, named by its
    /// operation id. The original Run re-validates the same tick, trusted host
    /// bounds and host clock under its writer before any model call.
    /// The absolute deadline also cancels an in-flight automatic Run, including
    /// its goal assessment; the original worker still owns settlement and cleanup.
    pub async fn tick_goal(
        &self,
        command: &GoalControlCommandV1,
    ) -> Result<super::GoalTickAdmission> {
        match self.advancing_goal_tick(command).await? {
            Ok((source, step)) => {
                super::conversation_runtime::spawn_goal_tick(self, command.clone(), source, &step)
                    .await
                    .map(super::GoalTickAdmission::Admitted)
            }
            Err(decision) => Ok(super::GoalTickAdmission::Decided(decision)),
        }
    }

    /// [`Self::tick_goal`] for an interactive host: the started slice's events
    /// (text, tools, confirmations, the terminal) reach the caller as a stream.
    pub async fn stream_goal_tick(
        &self,
        command: &GoalControlCommandV1,
    ) -> Result<super::GoalTickStream> {
        match self.advancing_goal_tick(command).await? {
            Ok((source, step)) => {
                super::conversation_runtime::stream_goal_tick(self, command.clone(), source, &step)
                    .await
            }
            Err(decision) => Ok(super::GoalTickStream::Decided(decision)),
        }
    }

    /// The trusted source and current step of an `Advance` tick, or the decision.
    async fn advancing_goal_tick(
        &self,
        command: &GoalControlCommandV1,
    ) -> Result<
        std::result::Result<
            (crate::goal_control::ContinuationSource, String),
            crate::goal_control::GoalTickDecisionV1,
        >,
    > {
        let source = self.goal_tick_source()?;
        let decision = self
            .preview_goal_tick_with(command, source.as_ref())
            .await?;
        match source {
            Some(source) if decision == crate::goal_control::GoalTickDecisionV1::Advance => {
                // The writer refuses another sequence, so this is the step it binds.
                let step = self
                    .goal_definition()?
                    .filter(|goal| goal.goal_sequence == command.expected_goal_sequence)
                    .and_then(|goal| goal.ready_steps().first().map(|step| step.id.clone()))
                    .ok_or_else(|| {
                        goal_error("goal.conflict: tick source changed before admission")
                    })?;
                Ok(Ok((source, step)))
            }
            _ => Ok(Err(decision)),
        }
    }

    fn goal_tick_source(&self) -> Result<Option<crate::goal_control::ContinuationSource>> {
        let Some(policy) = self.config.goal_control.clone() else {
            return Ok(None);
        };
        Ok(Some(
            crate::goal_control::ContinuationSource::turn_progress(policy, host_clock_unix_ms()?),
        ))
    }

    async fn preview_goal_tick_with(
        &self,
        command: &GoalControlCommandV1,
        source: Option<&crate::goal_control::ContinuationSource>,
    ) -> Result<crate::goal_control::GoalTickDecisionV1> {
        if self.is_closed() {
            return Err(crate::error::CodeError::SessionClosed {
                session_id: self.session_id.clone(),
            });
        }
        let runs = self.runs().await;
        let facts = self.goal_facts()?;
        let digest = self.configured_policy_digest(&facts)?;
        crate::goal_control::preview_tick(
            &facts,
            &self.session_id,
            self.tool_context.workspace_services.workspace_ref(),
            digest.as_deref(),
            command,
            self.run_admission.is_active() || runs.iter().any(|run| !run.status.is_terminal()),
            source,
        )
        .map_err(|error| CodeError::Internal(error.into()))
    }

    fn configured_policy_digest(&self, facts: &[aster_effect::Fact]) -> Result<Option<String>> {
        let thread = crate::fact_control::thread_for_session(&self.session_id);
        crate::work_policy::prepare_policy(facts, &thread, self.config.work_policy.as_ref())
            .map_err(goal_error)?
            .policy
            .as_ref()
            .map(crate::WorkPolicyV1::digest)
            .transpose()
            .map_err(goal_error)
    }

    /// Read advisory unmet criteria for the exact bound goal step.
    ///
    /// This does not admit execution or accept progress. Invalid source or
    /// goal/plan bindings return an error; absent matching feedback returns `None`.
    pub fn goal_tick_feedback(
        &self,
        command: &crate::goal_control::GoalControlCommandV1,
        step_id: &str,
    ) -> Result<Option<crate::goal_control::GoalStepFeedback>> {
        let facts = self.goal_facts()?;
        crate::goal_control::definition_from_facts(
            &facts,
            &self.session_id,
            self.tool_context.workspace_services.workspace_ref(),
            self.configured_policy_digest(&facts)?.as_deref(),
        )
        .map_err(goal_error)?;
        crate::goal_control::tick_feedback(&facts, command, step_id).map_err(goal_error)
    }

    fn goal_facts(&self) -> Result<Vec<aster_effect::Fact>> {
        let thread = crate::fact_control::thread_for_session(&self.session_id);
        // Cache the handle the Run lease reuses: a second handle would take the
        // log lock during this read and could refuse a concurrent first Run.
        let log = {
            let slot = self.run_admission.fact_log_slot();
            let mut shared = slot.lock().map_err(|_| {
                goal_error("goal.writer_unavailable: original log slot is poisoned")
            })?;
            match shared.as_ref() {
                Some(log) => Some(std::sync::Arc::clone(log)),
                None => {
                    let directory =
                        crate::session_folder::effect_log_dir(&self.workspace, &self.session_id);
                    if directory.try_exists().map_err(goal_error)? {
                        let log = std::sync::Arc::new(
                            aster_effect::FileLog::open(directory).map_err(goal_log_error)?,
                        );
                        *shared = Some(std::sync::Arc::clone(&log));
                        Some(log)
                    } else {
                        None
                    }
                }
            }
        };
        let Some(log) = log else {
            self.verify_saved_source(&[])?;
            return Ok(Vec::new());
        };
        let facts = log.read(&thread).map_err(goal_log_error)?;
        self.verify_saved_source(&facts)?;
        Ok(facts)
    }
}

fn append_goal(
    log: &aster_effect::FileLog,
    thread: &str,
    pending: aster_effect::NewFact,
    mut view: DurableGoalDefinitionV1,
) -> Result<DurableGoalDefinitionV1> {
    let appended = log
        .append(thread, std::slice::from_ref(&pending), None)
        .map_err(goal_log_error)?;
    view.goal_sequence = appended
        .iter()
        .find(|fact| fact.key == pending.key && fact.kind == pending.kind)
        .map(|fact| fact.seq)
        .ok_or_else(|| goal_error("goal.conflict: committed goal reference is absent"))?;
    if pending.kind == crate::goal_control::GoalFactKindV1::PlanProposed.as_str() {
        view.plan_fact_sequence = Some(view.goal_sequence);
    }
    // Prepared wait references carry sequence 0 until the append assigns one.
    for wait in &mut view.waits {
        if wait.declared_sequence == 0 {
            wait.declared_sequence = view.goal_sequence;
        }
        if let Some(observed) = wait
            .observed
            .as_mut()
            .filter(|observed| observed.sequence == 0)
        {
            observed.sequence = view.goal_sequence;
        }
    }
    Ok(view)
}

pub(super) fn host_clock_unix_ms() -> Result<u64> {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .ok()
        .and_then(|elapsed| u64::try_from(elapsed.as_millis()).ok())
        .filter(|now| *now > 0)
        .ok_or_else(|| goal_error("goal.conflict: host clock is unavailable"))
}

fn goal_log_error(error: aster_effect::ActorError) -> CodeError {
    goal_error(crate::goal_control::GoalControlError::from(error))
}

struct GoalPlanningContext {
    session_id: String,
    workspace: std::path::PathBuf,
    context_window: usize,
    output_reserve: usize,
    reply_language: Option<String>,
    default_language: Option<String>,
    support: crate::llm::structured::NativeStructuredSupport,
    verification_contracts: Vec<crate::verification::VerificationContractV1>,
}

const MAX_WORKSPACE_SNAPSHOT_BYTES: usize = 8 * 1024;
const MAX_SNAPSHOT_TOP_LEVEL_ENTRIES: usize = 64;
const MAX_SNAPSHOT_DIR_SCAN: usize = 2048;
const MAX_SNAPSHOT_MANIFEST_BYTES: usize = 64 * 1024;
const MAX_SNAPSHOT_MANIFEST_ITEMS: usize = 32;
const SNAPSHOT_IGNORED_DIRS: &[&str] =
    &[".git", "target", "node_modules", ".venv", "dist", "build"];

fn goal_planning_stream_idle_timeout() -> std::time::Duration {
    if let Some(ms) = std::env::var("ASTER_GOAL_PLANNING_IDLE_TIMEOUT_MS")
        .ok()
        .and_then(|value| value.trim().parse::<u64>().ok())
    {
        return std::time::Duration::from_millis(if ms == 0 { u64::MAX } else { ms });
    }
    crate::llm::http::stream_idle_timeout()
}

fn read_root_manifest_bounded(path: &std::path::Path) -> Option<String> {
    let meta = std::fs::symlink_metadata(path).ok()?;
    if meta.file_type().is_symlink() || !meta.is_file() {
        return None;
    }
    crate::bounded_io::read_utf8_file_bounded(path, MAX_SNAPSHOT_MANIFEST_BYTES).ok()
}

fn toml_string_array_bounded(val: Option<&toml::Value>) -> (Vec<String>, bool) {
    let Some(items) = val.and_then(|v| v.as_array()) else {
        return (Vec::new(), false);
    };
    let strings: Vec<String> = items
        .iter()
        .filter_map(|v| v.as_str().map(str::to_owned))
        .collect();
    let truncated = strings.len() > MAX_SNAPSHOT_MANIFEST_ITEMS;
    (
        strings
            .into_iter()
            .take(MAX_SNAPSHOT_MANIFEST_ITEMS)
            .collect(),
        truncated,
    )
}

fn toml_table_keys_bounded(val: Option<&toml::Value>) -> Vec<String> {
    let Some(table) = val.and_then(|v| v.as_table()) else {
        return Vec::new();
    };
    let mut keys: Vec<String> = table.keys().cloned().collect();
    keys.sort();
    keys.truncate(MAX_SNAPSHOT_MANIFEST_ITEMS);
    keys
}

fn parse_cargo_toml_summary(text: &str) -> Option<serde_json::Value> {
    let parsed: toml::Value = toml::from_str(text).ok()?;
    let mut out = serde_json::Map::new();
    if let Some(pkg) = parsed.get("package").and_then(|v| v.as_table()) {
        if let Some(name) = pkg.get("name").and_then(|v| v.as_str()) {
            out.insert("package_name".into(), serde_json::json!(name));
        }
        if let Some(version) = pkg.get("version").and_then(|v| v.as_str()) {
            out.insert("package_version".into(), serde_json::json!(version));
        }
        if let Some(edition) = pkg.get("edition").and_then(|v| v.as_str()) {
            out.insert("edition".into(), serde_json::json!(edition));
        }
    }
    if let Some(ws) = parsed.get("workspace").and_then(|v| v.as_table()) {
        let (members, truncated) = toml_string_array_bounded(ws.get("members"));
        if !members.is_empty() {
            out.insert("workspace_members".into(), serde_json::json!(members));
            if truncated {
                out.insert(
                    "workspace_members_truncated".into(),
                    serde_json::json!(true),
                );
            }
        }
        if let Some(version) = ws
            .get("package")
            .and_then(|v| v.get("version"))
            .and_then(|v| v.as_str())
        {
            out.insert(
                "workspace_package_version".into(),
                serde_json::json!(version),
            );
        }
    }
    (!out.is_empty()).then_some(serde_json::Value::Object(out))
}

fn parse_package_json_summary(text: &str) -> Option<serde_json::Value> {
    let parsed: serde_json::Value = serde_json::from_str(text).ok()?;
    let obj = parsed.as_object()?;
    let mut out = serde_json::Map::new();
    if let Some(name) = obj.get("name").and_then(|v| v.as_str()) {
        out.insert("name".into(), serde_json::json!(name));
    }
    if let Some(version) = obj.get("version").and_then(|v| v.as_str()) {
        out.insert("version".into(), serde_json::json!(version));
    }
    if let Some(scripts) = obj.get("scripts").and_then(|v| v.as_object()) {
        let mut keys: Vec<String> = scripts.keys().cloned().collect();
        keys.sort();
        keys.truncate(MAX_SNAPSHOT_MANIFEST_ITEMS);
        if !keys.is_empty() {
            out.insert("scripts".into(), serde_json::json!(keys));
        }
    }
    let workspace_values = obj.get("workspaces").and_then(|v| {
        v.as_array()
            .or_else(|| v.get("packages").and_then(|p| p.as_array()))
    });
    if let Some(arr) = workspace_values {
        let members: Vec<String> = arr
            .iter()
            .filter_map(|v| v.as_str().map(str::to_owned))
            .take(MAX_SNAPSHOT_MANIFEST_ITEMS)
            .collect();
        if !members.is_empty() {
            out.insert("workspaces".into(), serde_json::json!(members));
        }
    }
    (!out.is_empty()).then_some(serde_json::Value::Object(out))
}

fn parse_pyproject_summary(text: &str) -> Option<serde_json::Value> {
    let parsed: toml::Value = toml::from_str(text).ok()?;
    let mut out = serde_json::Map::new();
    if let Some(project) = parsed.get("project").and_then(|v| v.as_table()) {
        if let Some(name) = project.get("name").and_then(|v| v.as_str()) {
            out.insert("name".into(), serde_json::json!(name));
        }
        if let Some(version) = project.get("version").and_then(|v| v.as_str()) {
            out.insert("version".into(), serde_json::json!(version));
        }
        let scripts = toml_table_keys_bounded(project.get("scripts"));
        if !scripts.is_empty() {
            out.insert("scripts".into(), serde_json::json!(scripts));
        }
    }
    let (uv_members, _) = toml_string_array_bounded(
        parsed
            .get("tool")
            .and_then(|t| t.get("uv"))
            .and_then(|u| u.get("workspace"))
            .and_then(|w| w.get("members")),
    );
    if !uv_members.is_empty() {
        out.insert("workspace_members".into(), serde_json::json!(uv_members));
    }
    (!out.is_empty()).then_some(serde_json::Value::Object(out))
}

fn extract_recipe_names(text: &str) -> Vec<String> {
    let mut names = std::collections::BTreeSet::new();
    for line in text.lines() {
        if line.is_empty()
            || line.starts_with(char::is_whitespace)
            || line.starts_with(['#', '.', '@', '!'])
        {
            continue;
        }
        let Some((lhs, rhs)) = line.split_once(':') else {
            continue;
        };
        if rhs.starts_with('=') {
            continue;
        }
        let head = lhs.split_whitespace().next().unwrap_or("");
        if !head.is_empty()
            && !head.contains('=')
            && head
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
        {
            names.insert(head.to_string());
            if names.len() >= MAX_SNAPSHOT_MANIFEST_ITEMS {
                break;
            }
        }
    }
    names.into_iter().collect()
}

pub(crate) fn collect_workspace_planning_snapshot(
    workspace: &std::path::Path,
) -> Option<serde_json::Value> {
    let read_dir = std::fs::read_dir(workspace).ok()?;
    let mut entries = Vec::new();
    let mut scan_truncated = false;
    for (scanned, entry) in read_dir.flatten().enumerate() {
        if scanned >= MAX_SNAPSHOT_DIR_SCAN {
            scan_truncated = true;
            break;
        }
        let raw_name = entry.file_name();
        let Some(name) = raw_name.to_str() else {
            continue;
        };
        if SNAPSHOT_IGNORED_DIRS.contains(&name) {
            continue;
        }
        let Ok(file_type) = entry.file_type() else {
            continue;
        };
        let label = if file_type.is_dir() {
            format!("{name}/")
        } else if file_type.is_symlink() {
            format!("{name}@")
        } else {
            name.to_string()
        };
        entries.push(label);
    }
    entries.sort();
    let mut entries_truncated = scan_truncated || entries.len() > MAX_SNAPSHOT_TOP_LEVEL_ENTRIES;
    entries.truncate(MAX_SNAPSHOT_TOP_LEVEL_ENTRIES);

    let mut manifests = serde_json::Map::new();
    if let Some(text) = read_root_manifest_bounded(&workspace.join("Cargo.toml")) {
        if let Some(summary) = parse_cargo_toml_summary(&text) {
            manifests.insert("Cargo.toml".into(), summary);
        }
    }
    if let Some(text) = read_root_manifest_bounded(&workspace.join("package.json")) {
        if let Some(summary) = parse_package_json_summary(&text) {
            manifests.insert("package.json".into(), summary);
        }
    }
    if let Some(text) = read_root_manifest_bounded(&workspace.join("pyproject.toml")) {
        if let Some(summary) = parse_pyproject_summary(&text) {
            manifests.insert("pyproject.toml".into(), summary);
        }
    }
    for candidate in ["justfile", "Justfile"] {
        if let Some(text) = read_root_manifest_bounded(&workspace.join(candidate)) {
            let recipes = extract_recipe_names(&text);
            if !recipes.is_empty() {
                manifests.insert(candidate.into(), serde_json::json!({ "recipes": recipes }));
            }
            break;
        }
    }
    for candidate in ["Makefile", "makefile"] {
        if let Some(text) = read_root_manifest_bounded(&workspace.join(candidate)) {
            let targets = extract_recipe_names(&text);
            if !targets.is_empty() {
                manifests.insert(candidate.into(), serde_json::json!({ "targets": targets }));
            }
            break;
        }
    }

    if entries.is_empty() && manifests.is_empty() {
        return None;
    }

    let build_snapshot =
        |entries: &[String],
         entries_truncated: bool,
         manifests: &serde_json::Map<String, serde_json::Value>| {
            let mut root = serde_json::Map::new();
            root.insert("entries".into(), serde_json::json!(entries));
            if entries_truncated {
                root.insert("entries_truncated".into(), serde_json::json!(true));
            }
            if !manifests.is_empty() {
                root.insert(
                    "manifests".into(),
                    serde_json::Value::Object(manifests.clone()),
                );
            }
            serde_json::Value::Object(root)
        };

    // Shrink deterministically within MAX_WORKSPACE_SNAPSHOT_BYTES if dense manifests push it over.
    let drop_order = [
        "Makefile",
        "makefile",
        "justfile",
        "Justfile",
        "pyproject.toml",
        "package.json",
        "Cargo.toml",
    ];
    let mut snapshot = build_snapshot(&entries, entries_truncated, &manifests);
    for key in drop_order {
        if serde_json::to_vec(&snapshot)
            .is_ok_and(|bytes| bytes.len() <= MAX_WORKSPACE_SNAPSHOT_BYTES)
        {
            return Some(snapshot);
        }
        if manifests.remove(key).is_some() {
            snapshot = build_snapshot(&entries, entries_truncated, &manifests);
        }
    }
    while serde_json::to_vec(&snapshot)
        .is_ok_and(|bytes| bytes.len() > MAX_WORKSPACE_SNAPSHOT_BYTES)
    {
        if entries.is_empty() {
            return None;
        }
        let next_len = entries.len() / 2;
        entries.truncate(next_len);
        entries_truncated = true;
        snapshot = build_snapshot(&entries, entries_truncated, &manifests);
    }
    serde_json::to_vec(&snapshot)
        .ok()
        .filter(|bytes| bytes.len() <= MAX_WORKSPACE_SNAPSHOT_BYTES)
        .map(|_| snapshot)
}

impl GoalPlanningContext {
    fn from_session(session: &AgentSession) -> Self {
        Self {
            session_id: session.session_id.clone(),
            workspace: session.workspace.clone(),
            context_window: session.config.max_context_tokens,
            output_reserve: session.llm_client.context_output_reserve(),
            reply_language: session.reply_language(),
            default_language: session.config.prompt_slots.output_language.clone(),
            support: session.llm_client.native_structured_support(),
            verification_contracts: session.config.verification_contracts.clone(),
        }
    }

    fn build_request(
        &self,
        goal: &DurableGoalDefinitionV1,
        facts: &[aster_effect::Fact],
        allow_compacted_scope: bool,
    ) -> Result<(String, crate::llm::structured::StructuredRequest)> {
        let scope = &goal.binding.scope_fact_sequences;
        let language = self.reply_language.clone().or_else(|| {
            crate::prompts::resolve_product_output_language(
                self.default_language.as_deref(),
                &goal.goal.description,
            )
        });
        let workspace_snapshot = collect_workspace_planning_snapshot(&self.workspace);
        let build_if_fits = |sources: &[&aster_effect::Fact],
                             snapshot: Option<&serde_json::Value>| {
            let mut payload = serde_json::Map::new();
            payload.insert("objective".into(), serde_json::json!(goal.goal));
            payload.insert(
                "non_goals".into(),
                serde_json::json!(goal.binding.non_goals),
            );
            payload.insert("source_facts".into(), serde_json::json!(sources));
            if let Some(snapshot) = snapshot {
                payload.insert("workspace_snapshot".into(), snapshot.clone());
            }
            payload.insert(
                "verification_contracts".into(),
                serde_json::json!(self.verification_contracts),
            );
            payload.insert(
                    "instruction".into(),
                    serde_json::json!(
                        "Propose the actual deliverables, dependencies and observable success criteria. Preserve any authorized plan in the source facts. Use one step for a simple task and prefer 1-5 coarse milestone stages for multi-step work unless distinct acceptance boundaries clearly require more. Ground paths and commands in workspace_snapshot when provided; use progressive elaboration via ProposePlan/AcceptPlan during execution rather than inventing speculative sub-steps. Each stage must end with fresh independent verification available to this host. Group preparatory reads, baseline checks and reporting with a verifiable deliverable rather than making them isolated stages that cannot be accepted. Use the admitted verification contracts where applicable; they describe required evidence and grant no execution permission. Do not invent a passing check or waive an original requirement. Source facts are context, not authority to change the objective or claim accepted progress."
                    ),
                );
            let prompt = serde_json::Value::Object(payload).to_string();
            let request = crate::planning::LlmPlanner::goal_pre_analysis_request(
                &prompt,
                language.as_deref(),
            );
            let tokens =
                crate::llm::structured::estimate_initial_prompt_tokens(&request, self.support);
            (tokens < self.context_window.saturating_sub(self.output_reserve))
                .then_some((prompt, request))
        };
        let sources = facts
            .iter()
            .filter(|fact| scope.contains(&fact.seq))
            .collect::<Vec<_>>();
        if let Some(request) = build_if_fits(&sources, workspace_snapshot.as_ref())
            .or_else(|| build_if_fits(&sources, None))
        {
            return Ok(request);
        }

        let mut protected: Vec<_> = sources
            .iter()
            .copied()
            .filter(|fact| matches!(fact.kind.as_str(), "user.message" | "question.answered"))
            .collect();
        let window_error = || {
            CodeError::Context(
                "Goal planning sources exceed the model context window. Select a model with a larger context window and retry.".into(),
            )
        };
        if build_if_fits(&protected, workspace_snapshot.as_ref())
            .or_else(|| build_if_fits(&protected, None))
            .is_none()
        {
            return Err(window_error());
        }
        if allow_compacted_scope {
            if let Some(summary) = latest_goal_scope_compaction(&self.session_id, scope, facts)? {
                protected.push(summary);
                return build_if_fits(&protected, workspace_snapshot.as_ref())
                    .or_else(|| build_if_fits(&protected, None))
                    .ok_or_else(window_error);
            }
        }
        Err(CodeError::Context(
            "Goal planning sources exceed the model context window. Run /compact before retrying, or select a model with a larger context window.".into(),
        ))
    }
}

// A manual compaction may have included a later conversation. Only use it
// if its retained prefix has the same conversation scope as the bound Goal.
fn latest_goal_scope_compaction<'a>(
    session_id: &str,
    scope: &[u64],
    facts: &'a [aster_effect::Fact],
) -> Result<Option<&'a aster_effect::Fact>> {
    let Some(&last_scope) = scope.iter().max() else {
        return Ok(None);
    };
    for (index, fact) in facts.iter().enumerate().rev() {
        if fact.seq <= last_scope {
            break;
        }
        if fact.kind != "compaction.done" {
            continue;
        }
        let Some(payload) = fact.payload.get("goalScopeSource") else {
            continue;
        };
        let source: crate::store::SessionFactSourceV1 =
            serde_json::from_value(payload.clone()).map_err(goal_error)?;
        let prefix = &facts[..index];
        if source.sequence < last_scope {
            continue;
        }
        source.verify(session_id, prefix).map_err(goal_error)?;
        let summarized_scope =
            crate::fact_control::goal_scope_sequences_from_facts(prefix).map_err(goal_error)?;
        // Older bindings can also contain tool-only model decisions, which
        // carry no user or assistant prose in the summary.
        if summarized_scope.iter().all(|seq| scope.contains(seq))
            && summarized_scope.last() == Some(&last_scope)
        {
            return Ok(Some(fact));
        }
    }
    Ok(None)
}

fn truncate_utf8_with_ellipsis(text: &str, max_bytes: usize) -> String {
    if text.len() <= max_bytes {
        return text.to_string();
    }
    const ELLIPSIS: &str = "…";
    if max_bytes <= ELLIPSIS.len() {
        let mut end = max_bytes;
        while end > 0 && !text.is_char_boundary(end) {
            end -= 1;
        }
        return text[..end].to_string();
    }
    let mut end = max_bytes - ELLIPSIS.len();
    while end > 0 && !text.is_char_boundary(end) {
        end -= 1;
    }
    let prefix = text[..end].trim_end();
    if prefix.is_empty() {
        return text[..end].to_string();
    }
    format!("{prefix}{ELLIPSIS}")
}

fn normalize_durable_text(raw: &str, max_bytes: usize, fallback: &str) -> String {
    let cleaned = raw.replace('\0', "");
    let trimmed = cleaned.trim();
    let candidate = if trimmed.is_empty() {
        fallback
    } else {
        trimmed
    };
    let candidate = candidate.replace('\0', "");
    let candidate = candidate.trim();
    if candidate.is_empty() {
        return "complete".to_string();
    }
    truncate_utf8_with_ellipsis(candidate, max_bytes)
}

fn normalize_durable_id(raw: &str, max_bytes: usize, fallback: &str) -> String {
    let cleaned: String = raw.chars().filter(|ch| !ch.is_control()).collect();
    let trimmed = cleaned.trim();
    let candidate = if trimmed.is_empty() {
        fallback
    } else {
        trimmed
    };
    if candidate.len() <= max_bytes {
        return candidate.to_string();
    }
    let mut end = max_bytes;
    while end > 0 && !candidate.is_char_boundary(end) {
        end -= 1;
    }
    let truncated = candidate[..end].trim();
    if truncated.is_empty() {
        fallback.to_string()
    } else {
        truncated.to_string()
    }
}

/// Normalize an LLM-generated `ExecutionPlan` so every durable Goal invariant
/// (`validate_goal_plan`) holds: nonblank NUL-free bounded UTF-8 text fields
/// (including multi-byte CJK `step.success_criteria` <= 1024 bytes), unique
/// bounded IDs, valid deduplicated dependencies, and an acyclic step graph.
pub(crate) fn normalize_generated_goal_plan(
    plan: &mut crate::planning::ExecutionPlan,
    goal: &crate::planning::AgentGoal,
) {
    const MAX_GOAL_BYTES: usize = 4096;
    const MAX_STEP_CONTENT_BYTES: usize = 4096;
    const MAX_STEP_CRITERIA_BYTES: usize = 1024;
    const MAX_EXECUTION_CONTEXT_BYTES: usize = 32768;
    const MAX_ID_BYTES: usize = 128;
    const MAX_STEPS: usize = 64;
    const MAX_REQUIRED_TOOLS: usize = 64;
    const MAX_DEPENDENCIES: usize = 64;

    let default_criterion = goal.success_criteria.join("; ");
    plan.goal = normalize_durable_text(&plan.goal, MAX_GOAL_BYTES, &goal.description);
    plan.execution_context = plan.execution_context.take().and_then(|ctx| {
        let cleaned = ctx.replace('\0', "");
        let trimmed = cleaned.trim();
        (!trimmed.is_empty())
            .then(|| truncate_utf8_with_ellipsis(trimmed, MAX_EXECUTION_CONTEXT_BYTES))
    });

    let mut seen_tools = std::collections::BTreeSet::new();
    let mut tools = Vec::new();
    for tool in std::mem::take(&mut plan.required_tools) {
        let cleaned: String = tool.chars().filter(|ch| !ch.is_control()).collect();
        let trimmed = cleaned.trim();
        if trimmed.is_empty() {
            continue;
        }
        let bounded = normalize_durable_id(trimmed, MAX_ID_BYTES, "tool");
        if seen_tools.insert(bounded.clone()) {
            tools.push(bounded);
            if tools.len() >= MAX_REQUIRED_TOOLS {
                break;
            }
        }
    }
    plan.required_tools = tools;

    plan.steps.truncate(MAX_STEPS);
    if plan.steps.is_empty() {
        plan.add_step(
            crate::planning::Task::new("task", &goal.description)
                .with_success_criteria(default_criterion.clone()),
        );
    }

    let mut used_ids = std::collections::BTreeSet::new();
    let mut id_remap = std::collections::HashMap::new();
    for (idx, step) in plan.steps.iter_mut().enumerate() {
        let raw_id = step.id.clone();
        let fallback_id = format!("step-{}", idx + 1);
        let base_id = normalize_durable_id(&raw_id, MAX_ID_BYTES, &fallback_id);
        let mut unique_id = base_id.clone();
        let mut suffix = 2usize;
        while !used_ids.insert(unique_id.clone()) {
            let tag = format!("-{suffix}");
            let prefix_max = MAX_ID_BYTES.saturating_sub(tag.len());
            let prefix = normalize_durable_id(&base_id, prefix_max, "s");
            unique_id = format!("{prefix}{tag}");
            suffix += 1;
        }
        id_remap.entry(raw_id).or_insert_with(|| unique_id.clone());
        step.id = unique_id;

        step.content = normalize_durable_text(&step.content, MAX_STEP_CONTENT_BYTES, &step.id);
        let criteria_fallback = if default_criterion.trim().is_empty() {
            step.content.as_str()
        } else {
            default_criterion.as_str()
        };
        let raw_criteria = step.success_criteria.as_deref().unwrap_or("");
        step.success_criteria = Some(normalize_durable_text(
            raw_criteria,
            MAX_STEP_CRITERIA_BYTES,
            criteria_fallback,
        ));
        step.tool = step.tool.take().and_then(|tool| {
            let cleaned: String = tool.chars().filter(|ch| !ch.is_control()).collect();
            let trimmed = cleaned.trim();
            (!trimmed.is_empty()).then(|| normalize_durable_id(trimmed, MAX_ID_BYTES, "tool"))
        });
    }

    // Remap and deduplicate dependencies against known step IDs.
    for step in &mut plan.steps {
        let mut seen = std::collections::BTreeSet::new();
        let mut deps = Vec::new();
        for dep in std::mem::take(&mut step.dependencies) {
            let mapped = id_remap.get(&dep).cloned().unwrap_or(dep);
            if mapped == step.id || !used_ids.contains(&mapped) || !seen.insert(mapped.clone()) {
                continue;
            }
            deps.push(mapped);
            if deps.len() >= MAX_DEPENDENCIES {
                break;
            }
        }
        step.dependencies = deps;
    }

    // Break any model-hallucinated dependency cycle deterministically by
    // keeping only edges that advance a valid topological order.
    let mut resolved = std::collections::BTreeSet::new();
    let mut remaining: Vec<usize> = (0..plan.steps.len()).collect();
    while !remaining.is_empty() {
        let ready: Vec<usize> = remaining
            .iter()
            .copied()
            .filter(|&i| {
                plan.steps[i]
                    .dependencies
                    .iter()
                    .all(|dep| resolved.contains(dep))
            })
            .collect();
        if ready.is_empty() {
            // Every remaining step is in or blocked by a cycle: drop unresolved
            // back-edges on the earliest remaining step to break the cycle.
            let break_idx = remaining[0];
            plan.steps[break_idx]
                .dependencies
                .retain(|dep| resolved.contains(dep));
            resolved.insert(plan.steps[break_idx].id.clone());
            remaining.remove(0);
        } else {
            for idx in ready {
                resolved.insert(plan.steps[idx].id.clone());
                remaining.retain(|&r| r != idx);
            }
        }
    }
}

fn goal_error(error: impl std::fmt::Display) -> CodeError {
    CodeError::Session(error.to_string())
}

#[cfg(test)]
mod tests;
