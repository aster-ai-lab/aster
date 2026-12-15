use super::*;
use crate::error::CodeError;

impl std::fmt::Debug for AgentSession {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("AgentSession")
            .field("session_id", &self.session_id)
            .field("workspace", &self.workspace.display().to_string())
            .field("task_priority", &self.task_priority)
            .field("package_binding", &self.current_package_binding())
            .field("auto_save", &self.auto_save)
            .finish()
    }
}

impl AgentSession {
    /// Return current occupancy of the scheduler shared with sibling sessions.
    pub async fn task_scheduler_stats(
        &self,
    ) -> std::result::Result<
        crate::task_scheduler::TaskSchedulerStats,
        crate::task_scheduler::TaskSchedulerError,
    > {
        self.task_scheduler.stats().await
    }

    /// Return occupancy and bounded cumulative admission/fairness diagnostics
    /// for the scheduler shared with sibling sessions.
    pub async fn task_scheduler_health(
        &self,
    ) -> std::result::Result<
        crate::task_scheduler::TaskSchedulerHealthSnapshot,
        crate::task_scheduler::TaskSchedulerError,
    > {
        self.task_scheduler.health().await
    }

    /// Return secret-free configuration and bounded health for this session's
    /// provider/model generation pool, when the client publishes one.
    pub async fn model_generation_pool_health(
        &self,
    ) -> std::result::Result<
        Option<crate::llm::ModelGenerationPoolHealthSnapshot>,
        crate::task_scheduler::TaskSchedulerError,
    > {
        self.model_generation_admission.pool_health().await
    }

    /// Return secret-free middleware stage counters for this session.
    ///
    /// Counters never retain prompts, tool plaintext, credentials, or digests of
    /// private content—only stage outcomes and trust-label cardinality (`OPT-OBS1`).
    pub fn model_middleware_health(&self) -> crate::agent::ModelMiddlewareHealthSnapshot {
        self.middleware_obs.snapshot()
    }

    /// Get a snapshot of command entries (name, description, optional usage).
    ///
    /// Acquires the command registry lock briefly and returns owned data.
    pub fn command_registry(&self) -> std::sync::MutexGuard<'_, CommandRegistry> {
        session_commands::registry(self)
    }

    /// Register a custom slash command.
    ///
    /// Takes `&self` so it can be called on a shared `Arc<AgentSession>`.
    pub fn register_command(
        &self,
        cmd: Arc<dyn crate::commands::SlashCommand>,
    ) -> crate::error::Result<()> {
        self.close_handle.mutate_immediate(|| {
            self.ensure_compatibility_name_available(
                crate::capability::CapabilityKind::Command,
                cmd.name(),
            )?;
            session_commands::register(self, cmd);
            Ok(())
        })?
    }

    /// Return whether [`close`](Self::close) has been called on this session.
    ///
    /// Once closed, `send`/`stream` and their attachment variants fast-fail
    /// with [`crate::error::CodeError::SessionClosed`] instead of starting a
    /// new run.
    pub fn is_closed(&self) -> bool {
        self.closed.load(std::sync::atomic::Ordering::Acquire)
    }

    /// Fork the session LLM client for an independent side path (reviewer).
    ///
    /// Falls back to the shared session client when the provider cannot fork.
    pub fn fork_llm_client_for_side_path(
        &self,
        side_path_id: &str,
    ) -> Arc<dyn crate::llm::LlmClient> {
        self.llm_client
            .fork_for_session(side_path_id)
            .unwrap_or_else(|| Arc::clone(&self.llm_client))
    }

    /// Clone the session-level [`CancellationToken`](tokio_util::sync::CancellationToken).
    ///
    /// All in-flight runs derive their per-operation token from this one via
    /// `child_token()`, so embedders can:
    ///
    /// - Observe the token (e.g. wire it into a host-side `select!`) to
    ///   react to session shutdown without polling [`is_closed`](Self::is_closed);
    /// - Call `.cancel()` on it to abort every operation in the session
    ///   without going through `close()` (no run-store / hook side effects).
    ///
    /// For graceful shutdown prefer [`close`](Self::close), which requests
    /// cancellation of the original run and drains session resources. The
    /// original worker publishes its terminal state and hook notifications.
    pub fn session_cancel_token(&self) -> tokio_util::sync::CancellationToken {
        self.session_cancel.clone()
    }

    /// Observe asynchronous semantic workspace indexing for this session.
    ///
    /// Disabled sessions return a stable `disabled` status without starting a
    /// background task. Closing a configured session transitions the same
    /// status to `closed` and releases its in-memory vector index.
    pub fn workspace_retrieval_status(&self) -> crate::workspace::WorkspaceRetrievalStatus {
        self.workspace_retrieval
            .as_ref()
            .map(|runtime| runtime.status())
            .unwrap_or_else(crate::workspace::WorkspaceRetrievalStatus::disabled)
    }

    /// Release a catalog reconcile that [`SessionOptions::with_deferred_catalog_reconcile`]
    /// held. The host does this after the session response is assembled.
    /// [`Self::save`] does not. Further calls are no-ops. Drop releases a hold
    /// that was never released explicitly.
    pub fn release_deferred_catalog_reconcile(&self) {
        if let Some(backend) = &self.close_handle.owned_workspace_backend {
            backend.release_deferred_catalog_reconcile();
        }
    }

    /// Start a manifest scan that [`SessionOptions::with_deferred_catalog_reconcile`]
    /// kept inactive. Further calls are no-ops. Drop of the hold also activates it.
    pub fn activate_deferred_manifest(&self) {
        if let Some(backend) = &self.close_handle.owned_workspace_backend {
            backend.activate_deferred_manifest_scan();
        }
    }

    /// Attach the original durable workspace index off the async executor.
    /// Returns before source admission finishes; queries retain their verified
    /// fallback while the same manifest owner builds and updates aster-vec.
    pub async fn prepare_workspace_index(&self) -> crate::error::Result<bool> {
        let boundary = Arc::clone(&self.close_handle);
        let services = Arc::clone(&self.tool_context.workspace_services);
        let span = tracing::Span::current();
        tokio::task::spawn_blocking(move || {
            let _entered = span.enter();
            boundary.mutate_immediate(|| {
                services.capabilities().read && services.persistent_index().is_some()
            })
        })
        .await
        .map_err(|error| crate::error::CodeError::Internal(error.into()))?
    }

    /// Run a structured semantic workspace query against this session.
    ///
    /// Returned source chunks are reread and digest-verified through the
    /// session's workspace backend. Partial indexing, degradation, and
    /// revision races are represented explicitly in the result's status and
    /// fallback fields.
    pub async fn semantic_search(
        &self,
        request: crate::workspace::WorkspaceSemanticSearchRequest,
    ) -> crate::workspace::WorkspaceRetrievalResult<crate::workspace::WorkspaceSemanticSearchResult>
    {
        if self.is_closed() {
            return Err(crate::workspace::WorkspaceRetrievalError::Unavailable);
        }
        self.tool_context
            .workspace_services
            .semantic_search(request, self.session_cancel.child_token())
            .await
    }

    /// Run structured hybrid workspace retrieval for this session.
    ///
    /// Exact literal, BM25, optional Code Intelligence symbols, and semantic
    /// candidates are fused by rank. Returned chunks are current-source
    /// verified and include per-channel status and fallback metadata.
    pub async fn hybrid_search(
        &self,
        request: crate::workspace::WorkspaceHybridSearchRequest,
    ) -> crate::workspace::WorkspaceRetrievalResult<crate::workspace::WorkspaceHybridSearchResult>
    {
        if self.is_closed() {
            return Err(crate::workspace::WorkspaceRetrievalError::Unavailable);
        }
        self.tool_context
            .workspace_services
            .hybrid_search(request, self.session_cancel.child_token())
            .await
    }

    /// Return the host-defined tenant id, if any.
    ///
    /// The framework only transports this string — it never interprets
    /// or enforces tenant boundaries itself. Use this from custom
    /// `HookExecutor` / `PermissionChecker` / `BudgetGuard` impls to route logic
    /// by tenant.
    pub fn tenant_id(&self) -> Option<&str> {
        self.tenant_id.as_deref()
    }

    /// Return the principal that triggered the session, if any.
    pub fn principal(&self) -> Option<&str> {
        self.principal.as_deref()
    }

    /// Return the id of the agent template/definition the session was
    /// instantiated from, if any.
    pub fn agent_template_id(&self) -> Option<&str> {
        self.agent_template_id.as_deref()
    }

    /// Return the distributed-trace correlation id propagated through
    /// this session's events, if any.
    pub fn correlation_id(&self) -> Option<&str> {
        self.correlation_id.as_deref()
    }

    /// Return the Session-static package binding, if configured.
    ///
    /// This compatibility accessor does not observe a later atomic Knowledge
    /// projection. New host code should use
    /// [`current_package_binding`](Self::current_package_binding).
    pub fn package_binding(&self) -> Option<&crate::package_context::PackageBindingV1> {
        self.package_context
            .as_ref()
            .map(crate::package_context::PackageContextSession::binding)
    }

    /// Return the exact package binding visible to the next Run.
    ///
    /// The returned value is owned because the current atomic catalog
    /// generation is pinned only for this read. An admitted Run records its
    /// own binding and remains on that generation across later cutover.
    pub fn current_package_binding(&self) -> Option<crate::package_context::PackageBindingV1> {
        let projection = self.capability_catalog.pin();
        super::agent_loop_runtime::package_binding_for_projection(self, projection.projection())
    }

    /// Proactively close the session and release its in-flight work.
    ///
    /// On the first call this:
    /// 1. flips the session into the **closed** state so further `send`/`stream`
    ///    calls fast-fail with [`crate::error::CodeError::SessionClosed`];
    /// 2. stops the optional lane queue from accepting new commands;
    /// 3. cancels and joins session-owned memory maintenance within its bound;
    /// 4. waits for completed-turn memory extractions accepted before close,
    ///    up to the bounded shutdown deadline;
    /// 5. fires the session-level cancellation token so every derived
    ///    run/subagent token cascades to cancelled;
    /// 5. marks the active run `Cancelled` in the run store and notifies the
    ///    configured hook executor;
    /// 6. cancels every still-running delegated subagent task spawned from
    ///    this session;
    /// 7. cancels all pending human-in-the-loop tool confirmations and external
    ///    queue tasks, then drains commands admitted before close;
    /// 8. disconnects MCP servers owned by this session, without touching
    ///    inherited agent- or host-owned managers.
    ///
    /// Subsequent calls are no-ops and are guaranteed not to panic.
    pub async fn close(&self) {
        // Delegate to the shared handle so this entry point and
        // `Agent::close_session(id)` cannot drift in behaviour.
        self.close_handle.close().await;
    }

    /// Send a prompt and wait for the complete response.
    ///
    /// When `history` is `None`, uses (and auto-updates) the session's
    /// internal conversation history. When `Some`, uses the provided
    /// history instead (the internal history is **not** modified).
    ///
    /// If the prompt starts with `/`, it is dispatched as a slash command
    /// and the result is returned without calling the LLM.
    pub async fn send(&self, prompt: &str, history: Option<&[Message]>) -> Result<AgentResult> {
        conversation_runtime::send(self, prompt, history).await
    }

    /// Resume a previously-checkpointed run on this session.
    ///
    /// Loads the latest [`LoopCheckpoint`](crate::loop_checkpoint::LoopCheckpoint)
    /// stored under `checkpoint_run_id` and replays the agent loop from
    /// that boundary state. A **new** run id is allocated for the
    /// resumed work; the relationship between the old and new run is
    /// host-tracked — the framework does not interpret
    /// it.
    ///
    /// Returns an error when no `SessionStore` is configured on this
    /// session, or when no checkpoint exists for `checkpoint_run_id`.
    pub async fn resume_run(&self, checkpoint_run_id: &str) -> Result<AgentResult> {
        conversation_runtime::resume_run(self, checkpoint_run_id).await
    }

    /// Start one detached run with an exact host-selected run id.
    ///
    /// Replaying the same id, session, and prompt returns the existing run
    /// without executing it again. Reusing the id for different immutable
    /// input fails with [`crate::error::CodeError::RunIdentityConflict`].
    /// This is the canonical entry point for headless `aster code` hosts.
    pub async fn spawn_run_with_id(&self, run_id: &str, prompt: &str) -> Result<AgentRunSpawn> {
        conversation_runtime::spawn_run_with_id(self, run_id, prompt).await
    }

    /// Resume a durable checkpoint into one exact, fresh host-selected run id.
    ///
    /// The checkpoint run remains immutable. Replaying the same recovery run
    /// id returns its existing snapshot and never executes the checkpoint
    /// twice.
    pub async fn spawn_recovery_with_run_id(
        &self,
        checkpoint_run_id: &str,
        run_id: &str,
    ) -> Result<AgentRunSpawn> {
        conversation_runtime::spawn_recovery_with_run_id(self, checkpoint_run_id, run_id).await
    }

    pub(crate) async fn prepare_recovery_with_evidence(
        &self,
        evidence: &crate::session_checkpoint::SessionLogicalResumeEvidenceV1,
        checkpoint_identity: &str,
        run_id: &str,
    ) -> std::result::Result<super::ExactRecoveryPreparation, super::ExactRecoveryError> {
        conversation_runtime::prepare_recovery_with_evidence(
            self,
            evidence,
            checkpoint_identity,
            run_id,
        )
        .await
    }

    pub(crate) async fn prepare_recovery_from_checkpoint(
        &self,
        evidence: &crate::session_checkpoint::SessionLogicalResumeEvidenceV1,
        checkpoint_identity: &str,
        run_id: &str,
        checkpoint: crate::loop_checkpoint::LoopCheckpoint,
    ) -> std::result::Result<super::ExactRecoveryPreparation, super::ExactRecoveryError> {
        conversation_runtime::prepare_recovery_from_checkpoint(
            self,
            evidence,
            checkpoint_identity,
            run_id,
            checkpoint,
        )
        .await
    }

    pub(crate) async fn spawn_prepared_recovery(
        &self,
        prepared: super::PreparedExactRecovery,
    ) -> std::result::Result<AgentRunSpawn, super::ExactRecoveryError> {
        conversation_runtime::spawn_prepared_recovery(self, prepared).await
    }

    pub(crate) async fn record_workspace_change_set(
        &self,
        run_id: &str,
        change_set: crate::run::RunWorkspaceChangeSet,
    ) -> Result<crate::run::RunSnapshot> {
        let snapshot = self
            .run_store
            .record_workspace_change_set(run_id, change_set)
            .await
            .map_err(|error| anyhow::anyhow!(error))?;
        self.save().await?;
        Ok(snapshot)
    }

    /// Send a prompt with image attachments and wait for the complete response.
    ///
    /// Images are included as multi-modal content blocks in the user message.
    /// Requires a vision-capable model (e.g., Claude Sonnet, GPT-4o).
    pub async fn send_with_attachments(
        &self,
        prompt: &str,
        attachments: &[crate::llm::Attachment],
        history: Option<&[Message]>,
    ) -> Result<AgentResult> {
        conversation_runtime::send_with_attachments(self, prompt, attachments, history).await
    }

    /// Stream a prompt with image attachments.
    ///
    /// Images are included as multi-modal content blocks in the user message.
    /// Requires a vision-capable model (e.g., Claude Sonnet, GPT-4o).
    pub async fn stream_with_attachments(
        &self,
        prompt: &str,
        attachments: &[crate::llm::Attachment],
        history: Option<&[Message]>,
    ) -> Result<(mpsc::Receiver<AgentEvent>, JoinHandle<()>)> {
        let stream = self
            .stream_with_attachments_and_run(prompt, attachments, history)
            .await?;
        Ok((stream.events, stream.worker))
    }

    /// Stream image attachments with the exact Run handle captured at admission.
    pub async fn stream_with_attachments_and_run(
        &self,
        prompt: &str,
        attachments: &[crate::llm::Attachment],
        history: Option<&[Message]>,
    ) -> Result<AgentRunStream> {
        conversation_runtime::stream_with_attachments(self, prompt, attachments, history).await
    }

    /// Send a prompt and stream events back.
    ///
    /// Consume events while the Run is active. Cancellation may end live
    /// delivery after its queued prefix when the receiver is full. Observe
    /// the exact Run through `stream_with_run`, `run_snapshot` and `run_events`
    /// for retained terminal state and interactive confirmation results.
    /// Stream EOF alone does not establish successful completion or cleanup.
    ///
    /// When `history` is `None`, uses the session's internal history
    /// and updates it when the stream completes.
    /// When `Some`, uses the provided history instead.
    ///
    /// If the prompt starts with `/`, it is dispatched as a slash command
    /// and the result is emitted as a single `TextDelta` + `End` event.
    pub async fn stream(
        &self,
        prompt: &str,
        history: Option<&[Message]>,
    ) -> Result<(mpsc::Receiver<AgentEvent>, JoinHandle<()>)> {
        let stream = self.stream_with_run(prompt, history).await?;
        Ok((stream.events, stream.worker))
    }

    /// Stream with the Run handle captured at admission, before its worker starts.
    /// The handle grants observation/control of that exact Run, never a later one.
    pub async fn stream_with_run(
        &self,
        prompt: &str,
        history: Option<&[Message]>,
    ) -> Result<AgentRunStream> {
        conversation_runtime::stream(self, prompt, history).await
    }

    /// Freeze a turn's runtime and permission policy before asynchronous admission.
    /// `None` resumes the safely interrupted turn. A prompt and its attachments
    /// in `Some` use the session's conversation history.
    ///
    /// Polling the returned future waits for a scheduler slot, then starts the
    /// owned Run. Cancel its token to withdraw the request or cancel that exact
    /// Run and continue polling to observe its result and worker handle.
    ///
    /// # Errors
    ///
    /// Invalid attachments, a non-resumable turn, or a failed runtime capture
    /// are rejected immediately. The future returns subsequent admission or
    /// launch errors.
    pub fn prepare_stream_with_run<'session>(
        &'session self,
        input: Option<(&str, &[crate::llm::Attachment])>,
    ) -> Result<(
        tokio_util::sync::CancellationToken,
        impl std::future::Future<Output = Result<AgentRunStream>> + use<'session>,
    )> {
        conversation_runtime::prepare_stream(self, input)
    }

    /// Inspect whether this session's durable fact log holds a safely
    /// resumable interrupted turn or unresolved tool debt.
    pub fn interrupted_turn_state(&self) -> Result<crate::fact_control::InterruptedTurnState> {
        let cached_log = self
            .run_admission
            .fact_log_slot()
            .lock()
            .ok()
            .and_then(|slot| slot.clone());
        if let Some(log) = cached_log {
            let thread = crate::fact_control::thread_for_session(&self.session_id);
            let facts = aster_effect::LogStore::read(log.as_ref(), &thread)
                .map_err(|error| CodeError::Session(error.to_string()))?;
            return crate::fact_control::inspect_interrupted_turn_from_facts(&facts)
                .map_err(|error| CodeError::Session(error.to_string()));
        }
        crate::fact_control::inspect_interrupted_turn(&self.workspace, &self.session_id)
            .map_err(|error| CodeError::Session(error.to_string()))
    }

    /// Return the sorted identity-bound obligation keys currently unresolved on
    /// this session's durable fact log without mutating the log.
    pub fn unresolved_effect_obligations(&self) -> Result<Vec<String>> {
        let cached_log = self
            .run_admission
            .fact_log_slot()
            .lock()
            .ok()
            .and_then(|slot| slot.clone());
        if let Some(log) = cached_log {
            let thread = crate::fact_control::thread_for_session(&self.session_id);
            let facts = aster_effect::LogStore::read(log.as_ref(), &thread)
                .map_err(|error| CodeError::Session(error.to_string()))?;
            return Ok(
                crate::fact_control::inspect_unresolved_effect_obligations_from_facts(&facts),
            );
        }
        crate::fact_control::inspect_unresolved_effect_obligations(
            &self.workspace,
            &self.session_id,
        )
        .map_err(|error| CodeError::Session(error.to_string()))
    }

    /// Resume a cleanly interrupted turn directly from the durable fact log
    /// without appending a duplicate `user.message`.
    pub async fn stream_resume_interrupted_turn(&self) -> Result<AgentRunStream> {
        conversation_runtime::stream_resume_interrupted_turn(self).await
    }

    /// Cancel the current ongoing operation (send/stream).
    ///
    /// If an operation is in progress, this will trigger cancellation of the LLM streaming
    /// and tool execution. The operation will terminate as soon as possible.
    ///
    /// Returns `true` if an operation was cancelled, `false` if no operation was in progress.
    pub async fn cancel(&self) -> bool {
        // Cancel the current run token only. The session token stays alive so
        // the next send or stream can start.
        RunControl::from_session(self).cancel_current().await
    }

    /// Cancel the operation observed at entry and wait for its original worker,
    /// accounting and cleanup to release admission. Streaming workers first
    /// receive cooperative cancellation; a worker that exceeds `grace` is
    /// aborted, then given `abort_grace` to finish its original lifecycle.
    ///
    /// Returns `true` when the original operation observed at entry has
    /// actually retired, or when an exclusive admission fence proves that no
    /// operation is executing. A later operation may start after that
    /// observation; a closed session remains closed. A blocking `send` worker
    /// remains cooperative and may return `false` when it cannot prove release
    /// before the deadline. A later operation is never cancelled.
    pub async fn cancel_and_settle(
        &self,
        grace: std::time::Duration,
        abort_grace: std::time::Duration,
    ) -> bool {
        let Some(original) = self.run_admission.current_original() else {
            return self
                .run_admission
                .try_acquire(&self.session_id)
                .is_ok_and(|fence| fence.is_nonexecuting_fence_for(&self.run_admission));
        };
        if let Some(run) = original
            .correlated_current_handle(&self.session_id, &self.run_admission)
            .await
        {
            let _ = run.cancel().await;
        }
        if self
            .run_admission
            .wait_for_original_release(&original, grace)
            .await
            .is_some()
        {
            return true;
        }
        if !self
            .run_admission
            .authorize_fenced_abort(&original, false, false)
        {
            return false;
        }
        let fenced_grace = abort_grace.max(std::time::Duration::from_secs(2));
        self.run_admission
            .wait_for_original_release(&original, fenced_grace)
            .await
            .is_some()
    }

    /// Explicitly authorize epoch-fenced recovery for a session stuck in
    /// `RetainedUnproved` (e.g., via `/recover` or host intervention).
    pub async fn force_fenced_recover(&self, grace: std::time::Duration) -> bool {
        let Some(original) = self.run_admission.current_original() else {
            return !self.run_admission.is_active();
        };
        if !self
            .run_admission
            .authorize_fenced_abort(&original, true, true)
        {
            return false;
        }
        self.run_admission
            .wait_for_original_release(&original, grace)
            .await
            .is_some()
    }

    /// Explicitly reconcile unresolved tool or background effect obligations on
    /// this session after an operator has inspected or acknowledged the live
    /// workspace state.
    ///
    /// Appends a content-addressed `effect.reconciled` audit fact to the
    /// session's immutable fact log while preserving all prior uncertainty
    /// facts. Refuses fail-closed if a run is currently active or retained
    /// (`CodeError::SessionBusy`), if the session is closed, or if the fact
    /// log has integrity errors.
    pub async fn reconcile_unresolved_effects(
        &self,
    ) -> Result<crate::fact_control::EffectReconciliationReport> {
        let _lease =
            super::execution_coordinator::ExecutionCoordinator::admit(self, "reconcile-effects")
                .await?;
        let log = {
            let slot = self.run_admission.fact_log_slot();
            let mut shared = slot
                .lock()
                .map_err(|_| CodeError::Session("original fact log slot is poisoned".into()))?;
            match shared.as_ref() {
                Some(log) => Some(std::sync::Arc::clone(log)),
                None => {
                    let directory =
                        crate::session_folder::effect_log_dir(&self.workspace, &self.session_id);
                    if directory
                        .try_exists()
                        .map_err(|error| CodeError::Session(error.to_string()))?
                    {
                        let log = std::sync::Arc::new(
                            aster_effect::FileLog::open(directory)
                                .map_err(|error| CodeError::Session(error.to_string()))?,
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
            return Ok(crate::fact_control::EffectReconciliationReport {
                reconciled_obligations: Vec::new(),
                workspace_digest: None,
                already_clear: true,
            });
        };
        let snapshot = crate::porcelain::snapshot(&self.workspace).await;
        let workspace_digest = crate::session_checkpoint::canonical_identity_digest(
            "aster.code.effect-reconciled.workspace.v1",
            &snapshot,
        )
        .map_err(|error| CodeError::Session(error.to_string()))?;
        let reconciled_at_ms = self.config.host_env.now_ms();
        self.close_handle.mutate_immediate(|| -> Result<_> {
            let writer = log
                .try_writer_fence()
                .map_err(|error| CodeError::Session(error.to_string()))?;
            crate::fact_control::append_effect_reconciled(
                &log,
                &writer,
                &self.session_id,
                workspace_digest,
                reconciled_at_ms,
            )
            .map_err(|error| CodeError::Session(error.to_string()))
        })?
    }

    /// Return a snapshot of the session's conversation history.
    pub fn history(&self) -> Vec<Message> {
        SessionView::from_session(self).history()
    }

    /// Return whether this session has any messages in its live history.
    pub fn has_history(&self) -> bool {
        !crate::error::read_or_recover(&self.history).is_empty()
    }

    /// Return the current typed plan from the same state saved with the session.
    ///
    /// The owned snapshot is read-only to callers and reflects a resumed session
    /// without requiring hosts to parse historical tool arguments.
    pub async fn plan_snapshot(&self) -> Result<Vec<crate::planning::Task>> {
        Ok(crate::error::read_or_recover(&self.persistence_state).tasks_snapshot())
    }

    /// Product-visible transcript already committed to this session's fact log.
    ///
    /// `history()` is the live in-memory buffer. A resumed session has to show
    /// the log even when that buffer was never copied into the pager.
    pub fn durable_transcript(&self) -> Vec<Message> {
        let slot = self.run_admission.fact_log_slot();
        let log = match slot.lock() {
            Ok(slot) => slot.clone(),
            Err(_) => return Vec::new(),
        };
        let Some(log) = log else {
            return crate::fact_control::compaction_transcript(&self.workspace, &self.session_id)
                .unwrap_or_default();
        };
        // Active runs must read through their existing handle: opening a
        // second FileLog would contend with the original writer's fence.
        aster_effect::LogStore::read(
            log.as_ref(),
            &crate::fact_control::thread_for_session(&self.session_id),
        )
        .map(|facts| crate::fact_control::compaction_transcript_from_facts(&facts))
        .unwrap_or_default()
    }

    /// Fork the conversation at fact `seq`: every fact after `seq` is
    /// discarded and later turns replay only the retained prefix.
    ///
    /// The fact spine rebuilds conversation state by replaying the log, so
    /// truncation alone redirects the next run — the next `send`/`stream`
    /// folds the retained facts and never sees the discarded timeline. The
    /// in-memory history is reset to the retained transcript. This is a
    /// destructive, irreversible cut of the session's own log; vector state
    /// and durable memory written before the fork are not rolled back.
    /// Admitted policy prefixes cannot be cut; Goal-bound histories are read-only.
    /// A no-op cut preserves those bindings and remains allowed.
    ///
    /// Single-flight like every transcript-affecting operation: while a run
    /// or stream holds the session this fails fast with
    /// [`CodeError::SessionBusy`](crate::error::CodeError::SessionBusy).
    /// Cancel or await the in-flight run first — forking under a live run
    /// would let that run re-append the discarded facts. Returns how many
    /// facts were removed; a cut at or beyond the last seq removes nothing.
    pub async fn fork_session_at(&self, seq: u64) -> Result<u64> {
        let _lease =
            super::execution_coordinator::ExecutionCoordinator::admit(self, "fork-session").await?;
        let persistence = super::session_persistence::SessionPersistenceContext::from_session(self);
        let removed = {
            let log = self
                .run_admission
                .fact_log_slot()
                .lock()
                .map_err(|_| CodeError::Session("original fact log slot is poisoned".into()))?
                .clone()
                .ok_or_else(|| CodeError::Session("original fact log is unavailable".into()))?;
            let _writer = log
                .try_writer_fence()
                .map_err(|error| CodeError::Session(error.to_string()))?;
            let thread = crate::fact_control::thread_for_session(&self.session_id);
            let facts = aster_effect::LogStore::read(log.as_ref(), &thread)
                .map_err(|error| CodeError::Session(error.to_string()))?;
            let source = persistence.source_from_facts(&facts)?;
            let goal_bound = facts
                .iter()
                .any(|fact| fact.kind.starts_with("aster.goal."));
            if source.as_ref().is_some_and(|source| seq < source.sequence)
                || (goal_bound && facts.last().is_some_and(|fact| seq < fact.seq))
            {
                return Err(CodeError::Session(
                    "durable session source and Goal history cannot be truncated; use explicit new-session admission".into(),
                ));
            }
            let removed = log
                .truncate_after(&thread, seq)
                .map_err(|error| CodeError::Session(error.to_string()))?;
            let retained = aster_effect::LogStore::read(log.as_ref(), &thread)
                .map_err(|error| CodeError::Session(error.to_string()))?;
            *crate::error::write_or_recover(&self.history) =
                crate::fact_control::compaction_transcript_from_facts(&retained);
            removed
        };
        persistence.auto_save_if_enabled().await;
        Ok(u64::try_from(removed).unwrap_or(u64::MAX))
    }

    /// Provider token totals already accumulated for this session.
    ///
    /// Includes successful reported main, planning, compaction, memory and
    /// delegated calls. Run-local usage remains separate. Restored totals are
    /// taken from the last saved session snapshot.
    ///
    /// `(prompt, completion, total)`.
    pub fn recorded_usage_tokens(&self) -> (u64, u64, u64) {
        let usage = SessionView::from_session(self).recorded_token_usage();
        (
            usage.prompt_tokens as u64,
            usage.completion_tokens as u64,
            usage.total_tokens as u64,
        )
    }

    /// Observe the latest reported cumulative usage, including late helper calls.
    ///
    /// The initial value includes restored usage. Intermediate updates may
    /// coalesce. Dropping the receiver does not cancel work, and the receiver
    /// does not keep the session alive. The channel closes when the session
    /// and its retained workers release their accounting state.
    pub fn subscribe_usage(&self) -> tokio::sync::watch::Receiver<crate::llm::TokenUsage> {
        crate::error::write_or_recover(&self.persistence_state).subscribe_usage()
    }

    /// Tokens, cache share and the tool results that weigh most in this session.
    pub fn context_report(&self) -> crate::error::Result<SessionContextReport> {
        let usage = SessionView::from_session(self).recorded_token_usage();
        let thread = crate::fact_control::thread_for_session(&self.session_id);
        let cached_log = self
            .run_admission
            .fact_log_slot()
            .lock()
            .ok()
            .and_then(|slot| slot.clone());
        let weights = if let Some(log) = cached_log {
            let facts = aster_effect::LogStore::read(log.as_ref(), &thread)
                .map_err(|error| CodeError::Session(format!("context report: {error}")))?;
            crate::fact_control::tool_result_weights_from_facts(&facts)
        } else {
            crate::fact_control::tool_result_weights(&self.workspace, &thread)
                .map_err(|error| CodeError::Session(format!("context report: {error}")))?
        };
        Ok(SessionContextReport::from_parts(usage, weights))
    }

    /// Return a reference to the session's memory.
    ///
    /// Normal sessions always have memory; `None` is reserved for
    /// lower-level/manual construction compatibility.
    pub fn memory(&self) -> Option<&Arc<crate::memory::AgentMemory>> {
        SessionView::from_session(self).memory()
    }

    /// Observe periodic pruning, semantic refresh, and host jobs for this session.
    /// Sessions without configured maintenance return a stable `disabled`
    /// snapshot; a closed runtime remains observable as `closed`.
    pub fn memory_maintenance_health(&self) -> crate::memory::MemoryMaintenanceHealth {
        self.close_handle
            .memory_maintenance
            .as_ref()
            .map(|runtime| runtime.health())
            .unwrap_or_else(crate::memory::MemoryMaintenanceHealth::disabled)
    }

    /// Return the session ID.
    pub fn id(&self) -> &str {
        SessionView::from_session(self).id()
    }

    /// Return the session workspace path.
    pub fn workspace(&self) -> &std::path::Path {
        SessionView::from_session(self).workspace()
    }

    /// Return any deferred init warning (e.g. memory store failed to initialize).
    pub fn init_warning(&self) -> Option<&str> {
        SessionView::from_session(self).init_warning()
    }

    /// Return the session ID.
    pub fn session_id(&self) -> &str {
        SessionView::from_session(self).id()
    }

    /// Return the model identifier bound to this session
    /// (for example `boyue/deepseek-v4-flash`).
    pub fn model_name(&self) -> &str {
        self.model_name.as_str()
    }

    /// The session's persistence store, if one is configured — needed by the
    /// resumable orchestration combinator to journal workflow progress.
    pub fn session_store(&self) -> Option<Arc<dyn crate::store::SessionStore>> {
        self.session_store.clone()
    }

    /// Return the governed source definitions available to this session.
    ///
    /// The list reflects the live state of the tool executor — tools added via
    /// `add_mcp_server()` appear immediately; tools removed via
    /// `remove_mcp_server()` disappear immediately. Hidden host compatibility
    /// aliases remain executable by name but are omitted to avoid schema cost.
    /// A Run applies [`Self::tool_presentation_profile`] and its frozen
    /// permission visibility boundary before sending a subset to the model.
    pub fn tool_definitions(&self) -> Vec<crate::llm::ToolDefinition> {
        DirectToolRuntime::from_session(self).definitions()
    }

    /// Return the exact typed Tool-presentation profile configured for new
    /// Runs in this session.
    pub fn tool_presentation_profile(&self) -> &crate::tools::ToolPresentationProfileV1 {
        &self.config.tool_presentation_profile
    }

    /// Preview the current model-facing definition projection for a prompt.
    ///
    /// Run admission snapshots permission providers, so this live preview is
    /// diagnostic rather than execution authority.
    pub fn presented_tool_definitions(
        &self,
        prompt: &str,
    ) -> std::result::Result<Vec<crate::llm::ToolDefinition>, crate::tools::ToolPresentationError>
    {
        let mut source = self.tool_definitions();
        if let Some(permission_checker) = &self.config.permission_checker {
            source.retain(|tool| permission_checker.expose_to_model(&tool.name));
        }
        self.config
            .tool_presentation_profile
            .present_for_prompt(&source, prompt)
    }

    /// Return the names of all governed source tools on this session.
    ///
    /// Equivalent to `tool_definitions().into_iter().map(|t| t.name).collect()`.
    /// Tools added via [`Self::add_mcp_server`] appear immediately; tools
    /// removed via [`Self::remove_mcp_server`] disappear immediately. Use
    /// [`Self::presented_tool_definitions`] to preview Profile projection.
    pub fn tool_names(&self) -> Vec<String> {
        DirectToolRuntime::from_session(self).names()
    }

    /// Return a stored tool artifact by URI, if it exists in this session.
    pub fn get_artifact(&self, artifact_uri: &str) -> Option<crate::tools::ToolArtifact> {
        DirectToolRuntime::from_session(self).artifact(artifact_uri)
    }

    /// Return compact execution trace events recorded for this session.
    pub fn trace_events(&self) -> Vec<crate::trace::TraceEvent> {
        SessionView::from_session(self).trace_events()
    }

    /// Save the session to the configured store.
    ///
    /// Returns `Ok(())` if saved successfully, or if no store is configured (no-op).
    pub async fn save(&self) -> Result<()> {
        session_save::save(self).await
    }
}

#[cfg(test)]
mod plan_snapshot_tests {
    use super::*;
    use crate::planning::{Task, TaskStatus};
    use crate::store::SessionStore;

    #[tokio::test]
    async fn plan_snapshot_reads_owned_tasks_from_session_persistence_state() {
        let root = tempfile::tempdir().unwrap();
        let agent = Agent::from_config(test_config()).await.unwrap();
        let session = agent
            .session_async(root.path().display().to_string(), None)
            .await
            .unwrap();
        assert!(session.plan_snapshot().await.unwrap().is_empty());

        let tasks = [
            TaskStatus::Pending,
            TaskStatus::InProgress,
            TaskStatus::Completed,
            TaskStatus::Failed,
            TaskStatus::Skipped,
            TaskStatus::Cancelled,
        ]
        .into_iter()
        .enumerate()
        .map(|(index, status)| {
            Task::new(format!("step-{index}"), status.to_string()).with_status(status)
        })
        .collect::<Vec<_>>();
        crate::error::write_or_recover(&session.persistence_state).replace_tasks(tasks.clone());

        let mut snapshot = session.plan_snapshot().await.unwrap();
        assert_eq!(
            snapshot.iter().map(|task| task.status).collect::<Vec<_>>(),
            tasks.iter().map(|task| task.status).collect::<Vec<_>>()
        );
        snapshot.clear();
        assert_eq!(session.plan_snapshot().await.unwrap().len(), tasks.len());
        session.close().await;
    }

    #[tokio::test]
    async fn plan_snapshot_and_resume_follow_the_real_runtime_event_owner() {
        let root = tempfile::tempdir().unwrap();
        let store = Arc::new(crate::store::MemorySessionStore::new());
        let agent = Agent::from_config(test_config()).await.unwrap();
        let client = Arc::new(crate::agent_api::tests::ScriptedStreamingClient::new(vec![
            crate::agent_api::tests::scripted_tool_call_response(
                "plan-call",
                "update_plan",
                serde_json::json!({"plan":[
                    {"id":"pending","step":"Pending","status":"pending"},
                    {"id":"active","step":"Active","status":"in_progress"},
                    {"id":"done","step":"Done","status":"completed"},
                    {"id":"failed","step":"Failed","status":"failed"},
                    {"id":"skipped","step":"Skipped","status":"skipped"},
                    {"id":"cancelled","step":"Cancelled","status":"cancelled"}
                ]}),
            ),
            crate::agent_api::tests::scripted_text_response("Plan recorded"),
        ]));
        let session = agent
            .build_session(
                root.path().display().to_string(),
                client,
                &SessionOptions::new()
                    .with_session_id("plan-snapshot-stream")
                    .with_session_store(store.clone())
                    .with_auto_save(true)
                    .with_permission_policy(
                        crate::permissions::PermissionPolicy::new().allow("update_plan"),
                    )
                    .with_planning_mode(crate::PlanningMode::Disabled),
            )
            .unwrap();
        let stream = session
            .stream_with_run("Record the plan", None)
            .await
            .unwrap();
        let mut events = stream.events;
        let mut task_updates = Vec::new();
        while let Some(event) = events.recv().await {
            if let AgentEvent::TaskUpdated { tasks, .. } = event {
                task_updates.push(tasks.len());
            }
        }
        stream.worker.await.unwrap();
        assert_eq!(
            task_updates,
            [6],
            "no later empty update may reset the plan"
        );
        assert_eq!(session.plan_snapshot().await.unwrap().len(), 6);
        session.save().await.unwrap();
        assert_eq!(
            store
                .load("plan-snapshot-stream")
                .await
                .unwrap()
                .unwrap()
                .tasks
                .len(),
            6
        );
        session.close().await;
        drop(session);

        let resumed = agent
            .resume_session_async(
                "plan-snapshot-stream",
                SessionOptions::new().with_session_store(store),
            )
            .await
            .unwrap();
        assert_eq!(resumed.plan_snapshot().await.unwrap().len(), 6);
        resumed.close().await;
    }
}
