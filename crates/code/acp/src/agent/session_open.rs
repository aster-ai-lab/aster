//! Opening and replacing the core session behind an ACP session.

use super::*;
use tracing::Instrument as _;

pub(super) struct SessionMcpReservation<'a> {
    agent: &'a AsterCodeAgent,
    session_id: &'a str,
}

impl Drop for SessionMcpReservation<'_> {
    fn drop(&mut self) {
        self.agent
            .opening_session_mcp
            .borrow_mut()
            .remove(self.session_id);
    }
}

impl AsterCodeAgent {
    pub(super) async fn ensure_core_agent(&self) -> acp::Result<()> {
        let started = std::time::Instant::now();
        let mut guard = self.core_agent.lock().await;
        if guard.is_some() {
            tracing::info!(
                target: "aster_acp::retrieval_phase",
                phase = "core_agent",
                reused = true,
                elapsed_ms = started.elapsed().as_secs_f64() * 1_000.0,
                "ACP phase completed"
            );
            return Ok(());
        }
        let mut config = self.launch.config.clone();
        // Every ACP session resolves `self.launch.config.skill_dirs` against its own
        // workspace (`session_skill_dirs`). Clearing the shared agent copy prevents
        // `Agent::from_config` from loading relative paths against the process CWD
        // and logging duplicate missing-directory errors.
        config.skill_dirs.clear();
        if self.unattended.is_some() {
            // Unattended single-shot runs use an ephemeral temp state root and exit
            // right after `session/prompt`; background LLM memory extraction wastes
            // tokens and stalls `session_close` drain timeout on shutdown.
            let memory = config.memory.get_or_insert_with(Default::default);
            memory.llm_extraction = false;
        }
        if config.goal_control.is_none() {
            let now = crate::goal::host_clock_ms()
                .map_err(|error| acp::Error::internal_error().data(error.to_string()))?;
            config.goal_control = match &self.unattended {
                Some(profile) => profile.goal_control(now),
                None => crate::goal::default_continuation_policy(now).map(Some),
            }
            .map_err(|error| acp::Error::internal_error().data(error.to_string()))?;
        }
        let agent = Agent::from_config(config)
            .await
            .map_err(|error| acp::Error::internal_error().data(error.to_string()))?;
        // SEC-SAMPLE1 wiring: arm per-server sampling behind all three
        // preconditions (consent bridge, per-server ceiling,
        // generation-enforced cap). Runs once, with the agent.
        if let Err(error) = self.arm_sampling_consent(&agent).await {
            tracing::warn!(error = %error, "sampling stays refused: arming failed");
        }
        *guard = Some(Arc::new(agent));
        tracing::info!(
            target: "aster_acp::retrieval_phase",
            phase = "core_agent",
            reused = false,
            elapsed_ms = started.elapsed().as_secs_f64() * 1_000.0,
            "ACP phase completed"
        );
        Ok(())
    }

    pub(super) fn core_session_options(
        session_id: &str,
        model_id: &str,
        effort: Option<EffortLimits>,
    ) -> SessionOptions {
        let mut options = SessionOptions::new()
            .with_assistant_final_response(true)
            .with_auto_save(true)
            .with_session_id(session_id.to_string());
        if let Ok(model_id) = super::configured_model_id(model_id) {
            options = options.with_model(model_id.to_string());
        }
        options = options
            .with_max_tool_rounds(0)
            .with_auto_compact(true)
            .with_auto_compact_threshold(aster_core::store::DEFAULT_AUTO_COMPACT_THRESHOLD);
        options = options
            .with_planning_mode(aster_core::PlanningMode::Disabled)
            .with_max_parallel_tasks(HOST_PARALLEL_TASKS)
            .with_max_continuation_turns(HOST_CONTINUATION_TURNS);
        let mut guideline = String::new();
        if let Some(limits) = effort {
            options = options
                .with_max_parallel_tasks(limits.max_parallel_tasks)
                .with_max_continuation_turns(limits.max_continuation_turns);
            if limits.token == "ultracode" {
                options = options
                    .with_planning_mode(aster_core::PlanningMode::Auto)
                    .with_auto_delegation_enabled(true)
                    .with_auto_parallel_delegation(true)
                    .with_manual_delegation_enabled(true);
            }
            guideline = format!(
                "The thinking budget is a maximum, not a quota. thinking_budget={}. Do not expand the task or invent checks to spend the budget.",
                limits.thinking_budget
            );
            if !aster_core::llm::model_sends_native_effort(model_id) {
                if let Some(extra) = effort_guideline(limits.token) {
                    guideline.push('\n');
                    guideline.push_str(extra);
                }
            }
        }
        if !guideline.is_empty() {
            guideline.push('\n');
        }
        guideline.push_str(SESSION_OUTCOME_BOUNDARY);
        options = options.with_prompt_slots(
            aster_core::SystemPromptSlots::default()
                .with_role("You are Aster, an expert AI coding agent.")
                .with_guidelines(guideline),
        );
        options
    }

    /// Snapshot directory for the interactive core session.
    ///
    /// ACL `sessions_dir` wins. Otherwise the store sits beside the pager tree
    /// at `<product home>/session-store`, not inside `<product home>/sessions`.
    /// The pager scans every child of `sessions` as a workspace bucket, and the
    /// file store's `v1` directory would be one of those buckets.
    pub(super) fn interactive_session_store_dir(configured: Option<&std::path::Path>) -> PathBuf {
        interactive_session_store_dir_from(
            configured,
            std::env::var_os("ASTER_HOME").as_deref(),
            std::env::var_os("HOME").as_deref(),
        )
    }

    #[cfg(test)]
    pub(super) fn host_session_options(
        session_id: &str,
        setup: &SessionSetup<'_>,
        config: &aster_core::CodeConfig,
        session_store_dir: &std::path::Path,
    ) -> acp::Result<SessionOptions> {
        Self::host_session_options_with_embedding(
            session_id,
            setup,
            config,
            session_store_dir,
            None,
        )
    }

    fn host_session_options_with_embedding(
        session_id: &str,
        setup: &SessionSetup<'_>,
        config: &aster_core::CodeConfig,
        session_store_dir: &std::path::Path,
        embedding: Option<Arc<dyn aster_core::EmbeddingProvider>>,
    ) -> acp::Result<SessionOptions> {
        let mut options = Self::core_session_options(session_id, setup.model_id, setup.effort);
        if let Some(compaction) = config.compaction {
            options = options.with_compaction_config_defaults(compaction);
        }
        if let Some(effort) = setup.effort {
            if let Some((provider_id, model_id)) = setup.model_id.split_once('/') {
                if config
                    .find_provider(provider_id)
                    .and_then(|provider| {
                        provider.find_model(model_id).and_then(|model| {
                            model.reasoning_capabilities(
                                provider.model_protocol(model),
                                provider.get_base_url(model),
                            )
                        })
                    })
                    .is_some_and(|caps| caps.supports(effort.token))
                {
                    options = options.with_reasoning_effort(effort.token);
                }
            }
        }
        let mut slots = crate::host_context::merge_studio_host(
            options.prompt_slots.clone().unwrap_or_default(),
            &setup.host,
        );
        let options = match setup.host.completion_attestation {
            Some(crate::host_context::CompletionAttestation::DiskContent)
                if !setup.host.source_review =>
            {
                options.with_completion_attestor(std::sync::Arc::new(
                    aster_core::completion_attestor::DiskContentAttestor::new(&setup.workspace),
                ))
            }
            _ => options,
        };
        let home = aster_core::hooks::command_hook_home();
        let trust = match aster_core::hooks::command_hook_trust_path(&setup.workspace) {
            Ok(path) => Some(path),
            Err(error) => {
                tracing::error!(%error, "hook trust path is unavailable");
                None
            }
        };
        Self::host_session_options_with_hook_roots(
            options,
            &mut slots,
            setup,
            config,
            session_store_dir,
            home.as_deref(),
            trust.as_deref(),
            embedding,
        )
    }

    pub(super) async fn session_options_for(
        &self,
        session_id: &str,
        setup: &SessionSetup<'_>,
        session_store_dir: &std::path::Path,
    ) -> acp::Result<SessionOptions> {
        let config = self.effective_model_config(setup.model_id);
        let started = std::time::Instant::now();
        let retrieval = self
            .launch
            .config
            .workspace_retrieval
            .filter(|_| !setup.host.source_review && setup.host.knowledge_compile.is_none());
        let (embedding, unavailable) = match retrieval {
            Some(retrieval) if retrieval.enabled && retrieval.local_cpu => {
                local_cpu_embedding().await
            }
            Some(retrieval) if retrieval.enabled => (
                None,
                Some(
                    "workspace_retrieval requires an explicitly selected local_cpu backend"
                        .to_owned(),
                ),
            ),
            _ => (None, None),
        };
        tracing::info!(
            target: "aster_acp::retrieval_phase",
            phase = "session_embedding",
            session_id,
            available = embedding.is_some(),
            elapsed_ms = started.elapsed().as_secs_f64() * 1_000.0,
            "ACP phase completed"
        );
        let options = match &self.unattended {
            Some(unattended) => unattended
                .session_options(
                    session_id,
                    setup.model_id,
                    session_skill_dirs(&setup.workspace, &self.launch.config.skill_dirs),
                )
                .map(|options| match embedding {
                    Some(provider) => options.with_workspace_retrieval(
                        super::host_workspace_retrieval_options(provider),
                    ),
                    None => options,
                })
                .map_err(|error| acp::Error::internal_error().data(error)),
            None => {
                let session_id_owned = session_id.to_owned();
                let workspace_owned = setup.workspace.clone();
                let model_id_owned = setup.model_id.to_owned();
                let effort = setup.effort;
                let host_owned = setup.host.clone();
                let components_owned = setup.components.to_vec();
                let mcp_servers_owned = setup.mcp_servers.clone();
                let store_dir_owned = session_store_dir.to_path_buf();
                let config_owned = config.clone();
                tokio::task::spawn_blocking(move || {
                    let owned_setup = SessionSetup {
                        workspace: workspace_owned,
                        model_id: &model_id_owned,
                        effort,
                        host: host_owned,
                        components: &components_owned,
                        mcp_servers: mcp_servers_owned,
                    };
                    Self::host_session_options_with_embedding(
                        &session_id_owned,
                        &owned_setup,
                        &config_owned,
                        &store_dir_owned,
                        embedding,
                    )
                })
                .await
                .map_err(|error| acp::Error::internal_error().data(error.to_string()))?
            }
        }?;
        let mut options = match &self.launch.config.tool_presentation_profile {
            Some(profile) => options.with_tool_presentation_profile(profile.clone()),
            None => options,
        };
        if let Some(compaction) = self.launch.config.compaction {
            options = options.with_compaction_config_defaults(compaction);
        }
        if self.unattended.is_some() {
            options.reasoning_effort = setup.effort.map(|effort| effort.token.to_string());
        }
        options.reasoning_effort = options
            .reasoning_effort
            .filter(|token| self.model_supports_effort(setup.model_id, token));
        if self.client_terminal_markdown.get() {
            let mut slots = options.prompt_slots.clone().unwrap_or_default();
            append_slot_extra(&mut slots, TERMINAL_MARKDOWN_PRESENTATION);
            options = options.with_prompt_slots(slots);
        }
        // First-run placeholder ACL: open the session so the host can show
        // Models (`openModelConfig`) without inventing credentials. Generation
        // still fails closed until a real key replaces the template.
        if self.first_run_config {
            if let Some(client) =
                crate::unconfigured_model::first_run_placeholder_client(&config, setup.model_id)
            {
                options = options.with_llm_client(client);
            }
        }
        if let Some(rules) = self.client_rules.borrow().as_ref() {
            let mut slots = options.prompt_slots.clone().unwrap_or_default();
            append_slot_extra(
                &mut slots,
                &format!("<human_rules>\n{rules}\n</human_rules>"),
            );
            options = options.with_prompt_slots(slots);
        }
        if let Some(reason) = unavailable {
            tracing::error!(%reason, "configured local workspace retrieval is unavailable");
            let mut slots = options.prompt_slots.clone().unwrap_or_default();
            append_slot_extra(
                &mut slots,
                &format!(
                    "Workspace semantic retrieval unavailable: {reason}. grep, glob, bm25 and hybrid remain available; hybrid uses available evidence channels. No remote backend was activated."
                ),
            );
            options = options.with_prompt_slots(slots);
        }
        let mcp_names = self
            .launch
            .config
            .mcp_servers
            .iter()
            .chain(&setup.mcp_servers)
            .filter(|server| server.enabled)
            .map(|server| server.name.clone());
        let options = self.with_client_reads(
            options.with_global_mcp_scope(mcp_names),
            session_id,
            &setup.workspace,
        );
        if setup.host.source_review {
            // A fixed checker keeps the capability ceiling empty even after a mode change.
            let mut options = options;
            options.hook_executor = None;
            Ok(options
                .with_isolated_context()
                .with_permission_policy(aster_core::permissions::PermissionPolicy::new().deny("*")))
        } else if let Some(scope) = &setup.host.knowledge_compile {
            let mut options = options;
            options.hook_executor = None;
            let guard = crate::knowledge_compile::CompileGuard::new(scope, &setup.workspace)
                .map_err(|error| acp::Error::invalid_params().data(error))?;
            Ok(options
                .with_isolated_context()
                .with_completion_policy(
                    aster_core::harness_loop::CompletionPolicy::ContractEnforced,
                )
                .with_completion_attestor(Arc::new(
                    aster_core::completion_attestor::DiskContentAttestor::new(&setup.workspace),
                ))
                .with_permission_policy(crate::knowledge_compile::policy(&[]))
                .with_permission_checker(Arc::new(guard)))
        } else {
            Ok(options)
        }
    }

    #[tracing::instrument(target = "aster_acp::retrieval_phase", skip_all, fields(session_id = session_id, restore = restore))]
    pub(super) async fn open_core_session(
        &self,
        session_id: &str,
        setup: SessionSetup<'_>,
        restore: bool,
    ) -> acp::Result<LiveSession> {
        let started = std::time::Instant::now();
        let store_dir =
            Self::interactive_session_store_dir(self.launch.config.sessions_dir.as_deref());
        let stored = if restore {
            Some(Self::resume_snapshot_store(&store_dir, session_id, &setup.workspace).await?)
        } else {
            None
        };
        let model_id = match super::configured_model_id(setup.model_id) {
            Ok(model_id) => model_id,
            Err(message) => return Err(acp::Error::invalid_params().data(message)),
        };
        if self.unattended.is_none() {
            let Some((provider_name, model_name)) = model_id.split_once('/') else {
                return Err(acp::Error::invalid_params().data(format!(
                    "model '{model_id}' must use 'provider/model' format"
                )));
            };
            let placeholder = self.first_run_config
                && crate::unconfigured_model::first_run_placeholder_client(
                    &self.launch.config,
                    model_id,
                )
                .is_some();
            if !placeholder
                && self
                    .launch
                    .config
                    .llm_config(provider_name, model_name)
                    .is_none()
            {
                return Err(acp::Error::invalid_params().data(format!(
                    "Invalid session configuration for 'model': provider '{provider_name}' or model '{model_name}' was not found, or has no API key"
                )));
            }
        }
        self.ensure_core_agent().await?;
        let mut options = self
            .session_options_for(session_id, &setup, &store_dir)
            .await?;
        // Both new and resumed sessions defer the manifest scan and catalog
        // reconcile. The caller releases them after the response is assembled.
        // Resume does not save again. Model replacement does not use this path.
        options = options.with_deferred_catalog_reconcile();
        let agent = self
            .core_agent
            .lock()
            .await
            .clone()
            .ok_or_else(|| acp::Error::internal_error().data("core agent missing"))?;
        let options = match &self.plugin_selection {
            Some(selection) => selection.session_options(options),
            None => options,
        };
        let options = crate::harness_assemble::apply(options, setup.components)
            .map_err(|error| acp::Error::invalid_params().data(error))?;
        let options = self.apply_detected_model(setup.model_id, session_id, options)?;
        let assembly_started = std::time::Instant::now();
        let session = match stored {
            Some(store) => {
                agent
                    .resume_session_async(session_id, options.with_session_store(store))
                    .await
            }
            None => {
                debug_assert!(!restore);
                agent
                    .session_async(setup.workspace.to_string_lossy().to_string(), Some(options))
                    .await
            }
        }
        .map_err(|error| match error {
            aster_core::CodeError::SessionConfiguration { .. } => {
                acp::Error::invalid_params().data(error.to_string())
            }
            other => acp::Error::internal_error().data(other.to_string()),
        })?;
        tracing::info!(
            target: "aster_acp::retrieval_phase",
            phase = "core_session_build",
            session_id,
            elapsed_ms = assembly_started.elapsed().as_secs_f64() * 1_000.0,
            "ACP phase completed"
        );
        let names = session.tool_names();
        let command_tool = if names.iter().any(|name| name == "bash") {
            "bash"
        } else if names.iter().any(|name| name == "run_terminal_command") {
            "run_terminal_command"
        } else {
            "none"
        };
        tracing::info!(
            command_tool,
            model = %setup.model_id,
            "acp session ready"
        );
        if session
            .work_policy_digest()
            .map_err(|error| acp::Error::internal_error().data(error.to_string()))?
            .is_some()
        {
            crate::engineering::register_scenarios(&session)
                .map_err(|error| acp::Error::internal_error().data(error))?;
        }
        let asset_denies = std::sync::Arc::new(std::sync::Mutex::new(Vec::new()));
        let permissions =
            SessionPermissions::with_client_rules(self.client_permissions.borrow().clone());
        if !setup.host.source_review
            && setup.host.knowledge_compile.is_none()
            && (self
                .attach_local_assets(&session, &setup.host, &asset_denies)
                .await?
                || !permissions.client_rules.is_empty())
        {
            session
                .set_permission_policy(permissions.policy())
                .map_err(|error| acp::Error::internal_error().data(error.to_string()))?;
        }
        let live = LiveSession {
            turn_started: std::sync::Mutex::new(None),
            turn_started_ms: std::sync::Mutex::new(None),
            session: Arc::new(session),
            workspace: setup.workspace,
            model_id: setup.model_id.to_string(),
            effort: setup.effort,
            permissions: Arc::new(std::sync::Mutex::new(permissions)),
            asset_denies,
            host: setup.host,
            plugin_tools: Vec::new(),
            components: setup.components.to_vec(),
            turn_queue: Arc::new(TurnQueue::new()),
            mcp_servers: setup.mcp_servers,
        };
        tracing::info!(
            target: "aster_acp::retrieval_phase",
            phase = "core_session",
            session_id,
            restore,
            elapsed_ms = started.elapsed().as_secs_f64() * 1_000.0,
            "ACP phase completed"
        );
        Ok(live)
    }

    /// Register each installed plugin executable on the live session.
    pub(super) fn admit_plugin_tools(
        session: &AgentSession,
        entries: &[serde_json::Value],
    ) -> acp::Result<()> {
        for tool in crate::plugin_tools::from_entries(entries) {
            session
                .register_dynamic_tool(tool)
                .map_err(|error| acp::Error::internal_error().data(error.to_string()))?;
        }
        Ok(())
    }

    pub(super) fn text_only_model(&self, id: &str) -> bool {
        self.launch
            .config
            .list_models()
            .iter()
            .any(|(provider, model)| {
                format!("{}/{}", provider.name, model.id) == id
                    && !model.modalities.input.is_empty()
                    && !model.modalities.input.iter().any(|input| input == "image")
            })
    }

    pub(super) fn sync_computer_tool(&self, live: &LiveSession, enabled: bool) -> acp::Result<()> {
        if live.host.source_review
            || live.host.knowledge_compile.is_some()
            || self.unattended.is_some()
        {
            return Ok(());
        }
        let bridge = self.computer.borrow();
        let Some(bridge) = bridge.as_ref() else {
            return Ok(());
        };
        use permission_state::ComputerApproval;
        let approval = if !enabled {
            ComputerApproval::Unregistered
        } else if self.computer_local_approval.get() {
            ComputerApproval::Local
        } else {
            ComputerApproval::Interactive
        };
        let mut permissions = live
            .permissions
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if permissions.computer == approval {
            return Ok(());
        }
        let result = if enabled {
            live.session
                .register_dynamic_tool(Arc::new(crate::computer_use::ComputerUse {
                    bridge: bridge.clone(),
                    session: live.session.session_id().to_owned(),
                    text_only: self.text_only_model(&live.model_id),
                    local_approval: approval == ComputerApproval::Local,
                }))
        } else {
            live.session.unregister_dynamic_tool("computer_use")
        };
        result.map_err(|error| acp::Error::internal_error().data(error.to_string()))?;
        permissions.computer = approval;
        live.session
            .set_permission_policy(permissions.policy())
            .map_err(|error| acp::Error::internal_error().data(error.to_string()))?;
        Ok(())
    }

    pub(super) async fn finish_plugin_tools(
        &self,
        mut live: LiveSession,
        entries: Vec<serde_json::Value>,
    ) -> acp::Result<LiveSession> {
        let result = async {
            if !live.host.source_review && live.host.knowledge_compile.is_none() {
                if live.host.office_tools {
                    live.session
                        .register_dynamic_tool(Arc::new(
                            crate::office_read::OfficeReadTool::new(&live.workspace)
                                .map_err(|error| {
                                    acp::Error::internal_error().data(error.to_string())
                                })?
                                .with_host(
                                    self.client_reads_files
                                        .get()
                                        .then(|| self.document_bridge())
                                        .flatten(),
                                    live.session.session_id().to_owned(),
                                ),
                        ))
                        .map_err(|error| acp::Error::internal_error().data(error.to_string()))?;
                    live.session
                        .register_dynamic_tool(Arc::new(
                            crate::office_file::OfficeFileTool::new(&live.workspace).map_err(
                                |error| acp::Error::internal_error().data(error.to_string()),
                            )?,
                        ))
                        .map_err(|error| acp::Error::internal_error().data(error.to_string()))?;
                }
                if !self.computer_per_turn.get() {
                    self.sync_computer_tool(&live, true)?;
                }
                if live.host.user_browser_pane {
                    if let Some(bridge) = self.document_bridge() {
                        live.session
                            .register_dynamic_tool(Arc::new(
                                crate::workspace_browser::OpenWorkspaceBrowserTool::new(
                                    bridge,
                                    live.session.session_id(),
                                ),
                            ))
                            .map_err(|error| {
                                acp::Error::internal_error().data(error.to_string())
                            })?;
                    }
                }
                live.session
                    .register_dynamic_tool(Arc::new(crate::output_check::OutputCheckTool))
                    .map_err(|error| acp::Error::internal_error().data(error.to_string()))?;
            }
            if let Some(host) = &self.plugin_selection {
                host.apply(&live.session)
                    .await
                    .map_err(|error| acp::Error::internal_error().data(error.to_string()))
            } else {
                Self::admit_plugin_tools(&live.session, &entries)
            }
        }
        .await;
        if let Err(error) = result {
            live.session.close().await;
            return Err(error);
        }
        if let Some(documents) = self.document_bridge() {
            let result = documents
                .tool(&live.workspace, live.session.session_id())
                .and_then(|tool| live.session.register_dynamic_tool(tool).map_err(Into::into));
            if let Err(error) = result {
                live.session.close().await;
                return Err(acp::Error::internal_error().data(error.to_string()));
            }
        }
        live.plugin_tools = entries;
        Ok(live)
    }

    /// Rebuild a session that is already registered. `session_async` rejects a
    /// live id (`session is already live or being built`); model and effort
    /// changes have to replace that session in place.
    pub(super) async fn replace_core_session<T>(
        &self,
        current: &LiveSession,
        setup: SessionSetup<'_>,
        defer_workspace_index: bool,
        prepare: impl AsyncFnOnce(LiveSession) -> acp::Result<T>,
    ) -> acp::Result<T> {
        self.ensure_core_agent().await?;
        let store_dir =
            Self::interactive_session_store_dir(self.launch.config.sessions_dir.as_deref());
        let mut options = self
            .session_options_for(current.session.session_id(), &setup, &store_dir)
            .await?;
        if defer_workspace_index {
            options = options.with_deferred_catalog_reconcile();
        }
        let agent = self
            .core_agent
            .lock()
            .await
            .clone()
            .ok_or_else(|| acp::Error::internal_error().data("core agent missing"))?;
        if let Some(selection) = &self.plugin_selection {
            options = selection.session_options(options);
        }
        options = crate::harness_assemble::apply(options, setup.components)
            .map_err(|error| acp::Error::invalid_params().data(error))?;
        options =
            self.apply_detected_model(setup.model_id, current.session.session_id(), options)?;
        if let Some(store) = current.session.session_store() {
            options = options.with_session_store(store);
        }
        agent
            .replace_session_after(&current.session, options, async |session| {
                if session
                    .work_policy_digest()
                    .map_err(|error| acp::Error::internal_error().data(error.to_string()))?
                    .is_some()
                {
                    crate::engineering::register_scenarios(&session)
                        .map_err(|error| acp::Error::internal_error().data(error))?;
                }
                let asset_denies = Arc::clone(&current.asset_denies);
                if setup.host.knowledge_compile.is_none() {
                    self.attach_local_assets(&session, &setup.host, &asset_denies)
                        .await?;
                }
                let live = LiveSession {
                    turn_started: std::sync::Mutex::new(None),
                    turn_started_ms: std::sync::Mutex::new(None),
                    session,
                    workspace: setup.workspace,
                    model_id: setup.model_id.to_string(),
                    effort: setup.effort,
                    permissions: Arc::clone(&current.permissions),
                    asset_denies,
                    host: setup.host,
                    plugin_tools: Vec::new(),
                    components: setup.components.to_vec(),
                    turn_queue: Arc::clone(&current.turn_queue),
                    mcp_servers: setup.mcp_servers,
                };
                let posture = live
                    .permissions
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .posture;
                live.set_posture(posture, Vec::new())?;
                prepare(live).await
            })
            .await
            .map_err(|error| acp::Error::internal_error().data(error.to_string()))?
    }

    pub(super) async fn publish_replacement(
        &self,
        session_id: String,
        live: LiveSession,
        reservation: OwnedMutexGuard<()>,
        turn_permit: OwnedMutexGuard<()>,
    ) -> acp::Result<OwnedMutexGuard<()>> {
        let sessions = Arc::clone(&self.sessions);
        // Core has committed the new owner. Keep both permits through publication
        // even if the RPC stops waiting for its response.
        tokio::spawn(async move {
            sessions.lock().await.insert(session_id, Arc::new(live));
            drop(reservation);
            turn_permit
        })
        .await
        .map_err(|error| acp::Error::internal_error().data(error.to_string()))
    }

    /// Register `open_local_asset` when the tenant catalog is non-empty.
    pub(super) async fn attach_local_assets(
        &self,
        session: &AgentSession,
        host: &crate::host_context::StudioHost,
        denies: &std::sync::Arc<std::sync::Mutex<Vec<String>>>,
    ) -> acp::Result<bool> {
        if host.source_review || host.knowledge_compile.is_some() {
            return Ok(false);
        }
        let bridge = host
            .workspace_wiki_search
            .then(|| self.document_bridge())
            .flatten();
        let memory_bridge = host
            .workspace_memory_search
            .then(|| self.document_bridge())
            .flatten();
        let roots = host.assets.clone().unwrap_or_default();
        let roots_for_scan = roots.clone();
        let (catalog_empty, wiki) = tokio::task::spawn_blocking(move || {
            let catalog_empty = crate::local_assets::load_catalog(&roots_for_scan).is_empty();
            let wiki =
                roots_for_scan.wiki.as_ref().and_then(
                    |path| match crate::wiki_search::shared_index(path) {
                        Ok(index) => Some(index),
                        Err(error) => {
                            tracing::warn!(%error, "wiki index did not start");
                            None
                        }
                    },
                );
            (catalog_empty, wiki)
        })
        .await
        .map_err(|error| acp::Error::internal_error().data(error.to_string()))?;
        if catalog_empty && wiki.is_none() && bridge.is_none() && memory_bridge.is_none() {
            return Ok(false);
        }
        if !catalog_empty {
            session
                .register_dynamic_tool(Arc::new(crate::local_assets::OpenLocalAssetTool::new(
                    roots,
                    std::sync::Arc::clone(denies),
                )))
                .map_err(|error| acp::Error::internal_error().data(error.to_string()))?;
        }
        if wiki.is_some() || bridge.is_some() {
            let mut tool =
                crate::wiki_search::SearchWikiTool::new(wiki, std::sync::Arc::clone(denies));
            if let Some(bridge) = bridge {
                tool = tool
                    .with_host(bridge, session.session_id(), session.workspace())
                    .map_err(|error| acp::Error::internal_error().data(error.to_string()))?;
            }
            session
                .register_dynamic_tool(Arc::new(tool))
                .map_err(|error| acp::Error::internal_error().data(error.to_string()))?;
        }
        if let Some(bridge) = memory_bridge {
            let tool = crate::memory_search::SearchMemoryTool::new(
                bridge,
                session.session_id(),
                session.workspace(),
                Arc::clone(denies),
            )
            .map_err(|error| acp::Error::internal_error().data(error.to_string()))?;
            session
                .register_dynamic_tool(Arc::new(tool))
                .map_err(|error| acp::Error::internal_error().data(error.to_string()))?;
        }
        Ok(true)
    }

    /// Sync the agent-global MCP manager to the UNION of the config baseline
    /// and every live session's server set. Previously the last session's
    /// desired set won alone, so opening a second session with different
    /// `mcp_servers` silently deleted the first session's servers.
    pub(super) async fn sync_session_mcp_servers<'a>(
        &'a self,
        for_session: Option<&'a str>,
        servers: &[acp::McpServer],
    ) -> acp::Result<Option<SessionMcpReservation<'a>>> {
        self.ensure_core_agent().await?;
        // Serialize snapshots and publication. The connector handshakes run
        // after releasing both this guard and the shared Core handle lock.
        let mut configuration = self.config_mcp.lock().await;
        let live = {
            let sessions = self.sessions.lock().await;
            let opening = self.opening_session_mcp.borrow();
            sessions
                .iter()
                .map(|(id, live)| (id.clone(), live.mcp_servers.clone()))
                .chain(
                    opening
                        .iter()
                        .map(|(id, servers)| (id.clone(), servers.clone())),
                )
                .collect::<HashMap<_, _>>()
        };
        let agent = self
            .core_agent
            .lock()
            .await
            .clone()
            .ok_or_else(|| acp::Error::internal_error().data("core agent missing"))?;
        if configuration.is_none() {
            *configuration = Some(agent.global_mcp_configs().await);
        }
        let baseline = configuration.as_deref().unwrap_or_default();
        let desired = union_mcp_desired(
            baseline.to_vec(),
            &live.into_iter().collect::<Vec<_>>(),
            for_session,
            servers,
        )
        .map_err(|conflict| acp::Error::invalid_params().data(conflict))?;
        let session_configs = session_mcp_configs(servers);
        let names: std::collections::BTreeSet<_> = session_configs
            .iter()
            .chain(baseline)
            .filter(|server| server.enabled)
            .map(|server| server.name.clone())
            .collect();
        let reservation = for_session.map(|session_id| {
            self.opening_session_mcp
                .borrow_mut()
                .insert(session_id.to_owned(), session_configs);
            SessionMcpReservation {
                agent: self,
                session_id,
            }
        });
        agent
            .reconcile_global_mcp_servers(desired)
            .await
            .map_err(|error| acp::Error::internal_error().data(error.to_string()))?;
        drop(configuration);
        if for_session.is_some() && !names.is_empty() {
            agent
                .connect_global_mcp_servers(names.into_iter().collect())
                .await
                .map_err(|error| acp::Error::internal_error().data(error.to_string()))?;
        }
        Ok(reservation)
    }
}

pub(super) fn start_workspace_indexing(live: &LiveSession) {
    if live.host.source_review || live.host.knowledge_compile.is_some() {
        return;
    }
    let session = Arc::downgrade(&live.session);
    tokio::spawn(
        async move {
            let Some(session) = session.upgrade() else {
                return;
            };
            match session.prepare_workspace_index().await {
                Ok(true) | Err(aster_core::CodeError::SessionClosed { .. }) => {}
                Ok(false) => tracing::warn!(
                "workspace aster-vec index unavailable; verified retrieval fallback remains active"
            ),
                Err(error) => tracing::warn!(%error, "workspace index preparation failed"),
            }
        }
        .instrument(tracing::info_span!(
            target: "aster_acp::retrieval_phase",
            "workspace_indexing",
            session_id = live.session.session_id()
        )),
    );
}

/// Open aster-vec, start the deferred manifest scan, then admit catalog bytes.
///
/// Indexing is spawned first so its runtime parks on the catalog gate. The
/// scan is activated next. The catalog hold is released last, so content
/// reads wait until the scan can publish.
pub(super) fn release_deferred_workspace_startup(live: &LiveSession) {
    start_workspace_indexing(live);
    live.session.activate_deferred_manifest();
    live.session.release_deferred_catalog_reconcile();
}

/// The desired global set: baseline ∪ every live session's servers,
/// skipping the session being re-modeled (its new set merges in via
/// `add` instead). With no skip and no additions this is exactly the
/// session-close resync: baseline ∪ the remaining sessions.
///
/// Same-name merges follow the ORIGIN: within one origin (the baseline
/// or one session) later-wins is the update rule, and two origins
/// holding the SAME definition dedupe to one entry — but a name held by
/// one origin under a DIFFERENT definition than another origin's is a
/// cross-session takeover of that name and is REFUSED, naming both
/// origins. The `mcp__<server>__<tool>` prefix routes by name, so
/// silently re-pointing it would redirect another live session's tool
/// source.
pub(super) fn union_mcp_desired(
    baseline: Vec<aster_core::mcp::McpServerConfig>,
    live: &[(String, Vec<aster_core::mcp::McpServerConfig>)],
    skip: Option<&str>,
    add: &[acp::McpServer],
) -> Result<Vec<aster_core::mcp::McpServerConfig>, String> {
    let mut desired: Vec<(aster_core::mcp::McpServerConfig, &str)> = baseline
        .into_iter()
        .map(|server| (server, "the configuration baseline"))
        .collect();
    for (key, servers) in live {
        if skip == Some(key.as_str()) {
            continue;
        }
        for server in servers {
            merge_with_origin(&mut desired, server.clone(), key)?;
        }
    }
    let add_origin = skip.unwrap_or("the new session");
    for server in session_mcp_configs(add) {
        merge_with_origin(&mut desired, server, add_origin)?;
    }
    Ok(desired.into_iter().map(|(server, _)| server).collect())
}

/// Merge one server into the desired set by name, tracking which origin
/// holds the name: a same-origin collision is that origin updating
/// itself (later wins), a same-definition collision across origins
/// dedupes, and a different-definition collision across origins refuses.
pub(super) fn merge_with_origin<'a>(
    desired: &mut Vec<(aster_core::mcp::McpServerConfig, &'a str)>,
    server: aster_core::mcp::McpServerConfig,
    origin: &'a str,
) -> Result<(), String> {
    match desired
        .iter()
        .position(|(entry, _)| entry.name == server.name)
    {
        Some(index) => {
            let (existing, held_by) = &desired[index];
            if held_by == &origin || same_server_definition(existing, &server) {
                desired[index] = (server, origin);
                Ok(())
            } else {
                Err(format!(
                    "mcp server name `{}` is already held by {held_by:?} with a different \
                     definition; {origin:?} must use another name (the mcp__{0}__ tool \
                     prefix routes by name)",
                    server.name,
                ))
            }
        }
        None => {
            desired.push((server, origin));
            Ok(())
        }
    }
}

/// Canonical-definition equality: `McpServerConfig` carries a custom
/// `Deserialize` and no `PartialEq`, so definitions compare through
/// their serialization (serde_json maps are ordered — deterministic for
/// this plain-data type).
pub(super) fn same_server_definition(
    left: &aster_core::mcp::McpServerConfig,
    right: &aster_core::mcp::McpServerConfig,
) -> bool {
    match (serde_json::to_value(left), serde_json::to_value(right)) {
        (Ok(left), Ok(right)) => left == right,
        // Serialize cannot fail for this type; treat a failure as
        // inequality rather than silently merging unknowns.
        _ => false,
    }
}

pub(super) fn session_mcp_configs(
    servers: &[acp::McpServer],
) -> Vec<aster_core::mcp::McpServerConfig> {
    servers.iter().filter_map(acp_mcp_to_config).collect()
}

pub(super) fn acp_mcp_to_config(
    server: &acp::McpServer,
) -> Option<aster_core::mcp::McpServerConfig> {
    use aster_core::mcp::{McpServerConfig, McpTransportConfig};

    let hosted = |name: &str,
                  url: &str,
                  headers: &[acp::HttpHeader],
                  meta: Option<&acp::Meta>,
                  sse: bool|
     -> Option<aster_core::mcp::McpServerConfig> {
        if name.is_empty() || url.is_empty() {
            return None;
        }
        let headers = headers
            .iter()
            .filter(|header| !header.name.is_empty())
            .map(|header| (header.name.clone(), header.value.clone()))
            .collect();
        let transport = if sse {
            McpTransportConfig::Http {
                url: url.to_string(),
                headers,
            }
        } else {
            McpTransportConfig::StreamableHttp {
                url: url.to_string(),
                headers,
            }
        };
        Some(McpServerConfig {
            name: name.to_string(),
            transport,
            enabled: true,
            env: HashMap::new(),
            oauth: None,
            tool_timeout_secs: mcp_tool_timeout(meta)?,
        })
    };

    match server {
        acp::McpServer::Stdio(stdio) => {
            let command = stdio.command.to_string_lossy();
            if stdio.name.is_empty() || command.is_empty() {
                return None;
            }
            let env = stdio
                .env
                .iter()
                .filter(|variable| !variable.name.is_empty())
                .map(|variable| (variable.name.clone(), variable.value.clone()))
                .collect();
            Some(McpServerConfig {
                name: stdio.name.clone(),
                transport: McpTransportConfig::Stdio {
                    command: command.into_owned(),
                    args: stdio.args.clone(),
                },
                enabled: true,
                env,
                oauth: None,
                tool_timeout_secs: mcp_tool_timeout(stdio.meta.as_ref())?,
            })
        }
        acp::McpServer::Http(http) => hosted(
            &http.name,
            &http.url,
            &http.headers,
            http.meta.as_ref(),
            false,
        ),
        acp::McpServer::Sse(sse) => {
            hosted(&sse.name, &sse.url, &sse.headers, sse.meta.as_ref(), true)
        }
        _ => None,
    }
}

fn mcp_tool_timeout(meta: Option<&acp::Meta>) -> Option<u64> {
    match meta.and_then(|meta| meta.get("aster/toolTimeoutSecs")) {
        None => Some(60),
        Some(value) => value
            .as_u64()
            .filter(|seconds| (1..=3600).contains(seconds)),
    }
}

#[cfg(test)]
#[path = "session_mcp_timeout_tests.rs"]
mod session_mcp_timeout_tests;

/// A registered host provider or the bundled light tier serves the trusted local_cpu opt-in.
async fn local_cpu_embedding() -> (
    Option<Arc<dyn aster_core::EmbeddingProvider>>,
    Option<String>,
) {
    match super::local_embedding::local_embedding_provider(
        tokio_util::sync::CancellationToken::new(),
    )
    .await
    {
        Ok(provider) => (Some(provider), None),
        Err(error) => (None, Some(error.to_string())),
    }
}
