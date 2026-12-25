use super::*;
use std::path::Path;

fn log_acp_phase(phase: &'static str, started: std::time::Instant) {
    tracing::info!(
        target: "aster_acp::retrieval_phase",
        phase,
        elapsed_ms = started.elapsed().as_secs_f64() * 1_000.0,
        "ACP phase completed"
    );
}

async fn load_legacy_goal_if_needed(
    session: &AgentSession,
    workspace: &Path,
    session_id: &str,
) -> acp::Result<Option<crate::goal::DurableGoal>> {
    if session
        .goal_definition()
        .map_err(|error| acp::Error::invalid_params().data(error.to_string()))?
        .is_some()
    {
        return Ok(None);
    }
    crate::goal::load_goal(workspace, session_id)
        .await
        .map_err(|error| acp::Error::invalid_params().data(error.to_string()))
}

#[async_trait::async_trait(?Send)]
impl acp::Agent for AsterCodeAgent {
    async fn initialize(
        &self,
        args: acp::InitializeRequest,
    ) -> acp::Result<acp::InitializeResponse> {
        let started = std::time::Instant::now();
        let rules = initialize_rules_from_meta(args.meta.as_ref())?;
        let permissions = ClientPermissionRules::from_meta(args.meta.as_ref())?;
        let english_ui = args
            .meta
            .as_ref()
            .and_then(|meta| meta.get(aster_acp_lib::ENGLISH_UI_META))
            .and_then(serde_json::Value::as_bool)
            == Some(true);
        let terminal_markdown = match args
            .meta
            .as_ref()
            .and_then(|meta| meta.get("aster/terminalMarkdown"))
        {
            None => false,
            Some(serde_json::Value::Bool(value)) => *value,
            Some(_) => {
                return Err(
                    acp::Error::invalid_params().data("aster/terminalMarkdown must be a boolean")
                );
            }
        };
        let discovery = match args
            .meta
            .as_ref()
            .and_then(|meta| meta.get("aster/modelDiscovery"))
        {
            None => false,
            Some(serde_json::Value::Bool(value)) => *value,
            Some(_) => {
                return Err(
                    acp::Error::invalid_params().data("aster/modelDiscovery must be a boolean")
                );
            }
        };
        let capability = |key| {
            args.meta
                .as_ref()
                .and_then(|meta| meta.get(key))
                .and_then(serde_json::Value::as_bool)
                == Some(true)
        };
        self.computer_per_turn
            .set(capability("aster/computerUsePerTurn"));
        self.computer_local_approval
            .set(self.computer_per_turn.get() && capability("aster/computerUseLocalApproval"));
        if (self.computer_per_turn.get() || capability("aster/computerUse"))
            && self.computer.borrow().is_none()
        {
            let bridge = crate::document_read::DocumentBridge::new();
            if let Some(client) = self.client.borrow().as_ref() {
                bridge.connect(client.clone());
            }
            *self.computer.borrow_mut() = Some(bridge);
        }
        self.client_model_discovery.set(discovery);
        *self.client_rules.borrow_mut() = rules;
        *self.client_permissions.borrow_mut() = permissions;
        self.client_terminal_markdown.set(terminal_markdown);
        self.client_english_ui.set(english_ui);
        self.client_reads_files
            .set(args.client_capabilities.fs.read_text_file);
        let cwd = self.launch.workspace.to_string_lossy().to_string();
        let current = self.model_id.lock().await.clone();
        let effort_token = self.effort.lock().await.map(|limits| limits.token);
        let model_state = self.model_state_with(&current, effort_token);
        let response = acp::InitializeResponse::new(acp::ProtocolVersion::V1)
            .agent_capabilities(
                acp::AgentCapabilities::new()
                    .load_session(true)
                    .prompt_capabilities(acp::PromptCapabilities::new().image(true)),
            )
            .auth_methods(Vec::new())
            .meta(
                serde_json::json!({
                    "grokShell": false,
                    "asterCode": true,
                    "sessionModelSelection": true,
                    "sessionResumeModelSelection": true,
                    "agentVersion": env!("CARGO_PKG_VERSION"),
                    "currentWorkingDirectory": cwd,
                    "modelState": model_state,
                    // Legacy initialize extension: global ACP handlers only. Core
                    // commands are session-specific and arrive after new/load.
                    "availableCommands": commands::acp_commands(),
                    // Discovery must not start servers or expose launch arguments.
                    "configuredMcpServers": self.launch.config.mcp_servers.iter()
                        .filter(|server| server.enabled)
                        .map(|server| server.name.as_str())
                        .collect::<Vec<_>>(),
                    "cancelRewind": false,
                    "sessionRecap": false,
                    "aster/sessionPrefixFork": true,
                    "aster/scopeTree": true,
                    "feedbackTraceOffer": false,
                    "aster": self.workspace_admission_meta(),
                    "openModelConfig": self.first_run_config,
                    // P1-8 / P7: mechanism feature-stage registry digest + per-switch
                    // admission (Removed → false). Not a remote rollout percentage.
                    "featureSwitchRegistryDigest": aster_core::capability::feature_switch_registry_digest()
                        .map(|digest| digest.to_string())
                        .unwrap_or_else(|_| String::new()),
                    "featureSwitches": feature_switch_admission_meta(),
                    // P7 deepen: stage map so hosts can distinguish Stable vs
                    // Experimental without mistaking enabled=true for Stable.
                    "featureSwitchStages": feature_switch_stage_meta(),
                })
                .as_object()
                .cloned(),
            );
        tracing::info!(
            target: "aster_acp::retrieval_phase",
            phase = "initialize",
            elapsed_ms = started.elapsed().as_secs_f64() * 1_000.0,
            "ACP phase completed"
        );
        Ok(response)
    }

    async fn authenticate(
        &self,
        _args: acp::AuthenticateRequest,
    ) -> acp::Result<acp::AuthenticateResponse> {
        Ok(acp::AuthenticateResponse::default())
    }

    async fn new_session(
        &self,
        args: acp::NewSessionRequest,
    ) -> acp::Result<acp::NewSessionResponse> {
        let started = std::time::Instant::now();
        let selected = args
            .meta
            .as_ref()
            .and_then(|meta| meta.get("aster/modelId"));
        let model_id = match selected {
            Some(value) => value
                .as_str()
                .filter(|id| !id.is_empty() && self.known_model(id))
                .ok_or_else(|| acp::Error::invalid_params().data("Unknown aster/modelId"))?
                .to_owned(),
            None => self.model_id.lock().await.clone(),
        };
        let posture = PermissionPosture::from_meta(args.meta.as_ref())?;
        let confirmation_timeout =
            permission_ask::ConfirmationTimeout::from_meta(args.meta.as_ref())?;
        let mut host = crate::host_context::studio_host_from_meta(args.meta.as_ref())
            .map_err(|error| acp::Error::invalid_params().data(error))?;
        if self.unattended.is_none()
            && !args
                .meta
                .as_ref()
                .is_some_and(|meta| meta.contains_key("asterEngineering"))
        {
            host.work_policy = Some(
                crate::engineering::named_policy(crate::engineering::DEFAULT_INTERACTIVE_POLICY)
                    .map_err(|error| acp::Error::internal_error().data(error))?,
            );
        }
        self.validate_plugin_selection(args.meta.as_ref(), &args.mcp_servers)?;
        let plugin_tools = crate::plugin_tools::entries_from_meta(args.meta.as_ref());
        let components = crate::harness_assemble::components_from_meta(args.meta.as_ref())
            .map_err(|error| acp::Error::invalid_params().data(error))?;
        self.admit_studio_documents(args.meta.as_ref());
        let workspace = if args.cwd.as_os_str().is_empty() {
            self.launch.workspace.clone()
        } else {
            args.cwd.clone()
        };
        if let Some(host) = &self.plugin_selection {
            host.validate_workspace(&self.launch.workspace)
                .and_then(|_| host.validate_workspace(&workspace))
                .map_err(|_| {
                    acp::Error::invalid_params().data("native plugin workspace is not admitted")
                })?;
        }
        let session_id = match args.meta.as_ref().and_then(|meta| meta.get("sessionId")) {
            None => uuid::Uuid::new_v4().to_string(),
            Some(serde_json::Value::String(raw)) => {
                let parsed = uuid::Uuid::try_parse(raw).map_err(|error| {
                    acp::Error::invalid_params()
                        .data(format!("invalid _meta.sessionId '{raw}': {error}"))
                })?;
                let candidate = parsed.to_string();
                if self.sessions.lock().await.contains_key(&candidate) {
                    return Err(acp::Error::invalid_params()
                        .data(format!("sessionId already exists: {candidate}")));
                }
                let exists_in_workspace = {
                    let workspace_for_check = workspace.clone();
                    let candidate_for_check = candidate.clone();
                    tokio::task::spawn_blocking(move || {
                        aster_core::session_folder::resolve_workspace_session(
                            &workspace_for_check,
                            &candidate_for_check,
                        )
                    })
                    .await
                    .map_err(|error| acp::Error::internal_error().data(error.to_string()))?
                    .map_err(|error| acp::Error::internal_error().data(error.to_string()))?
                    .is_some()
                };
                if exists_in_workspace {
                    return Err(acp::Error::invalid_params()
                        .data(format!("sessionId already exists: {candidate}")));
                }
                let store_dir =
                    Self::interactive_session_store_dir(self.launch.config.sessions_dir.as_deref());
                if store_dir
                    .try_exists()
                    .map_err(|error| acp::Error::internal_error().data(error.to_string()))?
                {
                    use aster_core::store::{FileSessionStore, SessionStore};
                    let store = FileSessionStore::new(&store_dir)
                        .await
                        .map_err(|error| acp::Error::internal_error().data(error.to_string()))?;
                    if store
                        .load_snapshot(&candidate)
                        .await
                        .map_err(|error| acp::Error::internal_error().data(error.to_string()))?
                        .is_some()
                    {
                        return Err(acp::Error::invalid_params()
                            .data(format!("sessionId already exists: {candidate}")));
                    }
                }
                candidate
            }
            Some(_) => {
                return Err(acp::Error::invalid_params()
                    .data("invalid _meta.sessionId: expected UUID string"));
            }
        };
        let session_kind = match args.meta.as_ref().and_then(|meta| meta.get("sessionKind")) {
            None => None,
            Some(serde_json::Value::String(kind)) if kind == "interactive" => {
                Some(aster_core::session_folder::SessionKind::Interactive)
            }
            Some(serde_json::Value::String(kind)) if kind == "headless" => {
                Some(aster_core::session_folder::SessionKind::Headless)
            }
            Some(_) => {
                return Err(acp::Error::invalid_params().data("unsupported session kind"));
            }
        };
        {
            let workspace_for_home = workspace.clone();
            let session_id_for_home = session_id.clone();
            tokio::task::spawn_blocking(move || match session_kind {
                Some(kind) => aster_core::session_folder::prepare_session_home_with_kind(
                    &workspace_for_home,
                    &session_id_for_home,
                    kind,
                ),
                None => aster_core::session_folder::prepare_session_home(
                    &workspace_for_home,
                    &session_id_for_home,
                ),
            })
            .await
            .map_err(|error| acp::Error::internal_error().data(error.to_string()))?
            .map_err(|error| acp::Error::internal_error().data(error.to_string()))?;
        }
        let session_mcp = session_mcp_configs(&args.mcp_servers);
        let mcp_reservation = self
            .sync_session_mcp_servers(Some(session_id.as_ref()), &args.mcp_servers)
            .await?;
        self.refresh_model(&model_id, false).await;
        let effort = *self.effort.lock().await;
        let live = self
            .open_core_session(
                &session_id,
                SessionSetup {
                    workspace: workspace.clone(),
                    model_id: &model_id,
                    effort,
                    host,
                    components: &components,
                    mcp_servers: session_mcp,
                },
                false,
            )
            .await?;
        let phase_started = std::time::Instant::now();
        let live = self.finish_plugin_tools(live, plugin_tools).await?;
        log_acp_phase("new_session_plugin_tools", phase_started);
        if let Some(posture) = posture {
            live.set_posture(posture, Vec::new())?;
        }
        if let Some(timeout) = confirmation_timeout {
            live.set_confirmation_timeout(timeout).await;
        }
        let modes = live
            .permissions
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .posture
            .modes();
        let effort_token = live.effort.map(|limits| limits.token);
        let models = self.model_state_with(&live.model_id, effort_token);
        let phase_started = std::time::Instant::now();
        let goal = match live.session.goal_definition() {
            Ok(Some(_)) => Ok(None),
            Ok(None) => crate::goal::load_goal(&workspace, &session_id)
                .await
                .map_err(|error| acp::Error::invalid_params().data(error.to_string())),
            Err(error) => Err(acp::Error::invalid_params().data(error.to_string())),
        };
        log_acp_phase("new_session_goal", phase_started);
        let goal = match goal {
            Ok(goal) => goal,
            Err(error) => {
                live.session.close().await;
                return Err(error);
            }
        };
        let phase_started = std::time::Instant::now();
        let available_commands = commands::session_commands(&live.session)?;
        log_acp_phase("new_session_commands", phase_started);
        let phase_started = std::time::Instant::now();
        let tooling = session_tooling_projection(&live.session).await;
        log_acp_phase("new_session_tooling", phase_started);
        let usage_session = Arc::clone(&live.session);
        // A session may be resumed before its first turn triggers auto-save.
        // Indexing stays deferred until the response below is assembled.
        let phase_started = std::time::Instant::now();
        if let Err(error) = live.session.save().await {
            log_acp_phase("new_session_save", phase_started);
            live.session.close().await;
            return Err(acp::Error::internal_error().data(error.to_string()));
        }
        log_acp_phase("new_session_save", phase_started);
        self.sessions
            .lock()
            .await
            .insert(session_id.clone(), Arc::new(live));
        drop(mcp_reservation);
        if let Some(goal) = goal {
            self.goals.lock().await.insert(session_id.clone(), goal);
        } else {
            self.goals.lock().await.remove(&session_id);
        }
        self.reapply_active_goal(&session_id).await;

        let config_options = Self::model_config_options(&models);
        self.announce_commands(&session_id, available_commands);
        self.announce_tooling(&session_id, tooling);
        self.announce_session_usage(&session_id, &usage_session);
        let response = acp::NewSessionResponse::new(acp::SessionId::new(session_id.clone()))
            .modes(modes)
            .models(models)
            .config_options(config_options);
        {
            let sessions = self.sessions.lock().await;
            if let Some(live) = sessions.get(&session_id) {
                session_open::release_deferred_workspace_startup(live);
            }
        }
        tracing::info!(
            target: "aster_acp::retrieval_phase",
            phase = "new_session",
            session_id = %response.session_id,
            elapsed_ms = started.elapsed().as_secs_f64() * 1_000.0,
            "ACP phase completed"
        );
        Ok(response)
    }

    async fn load_session(
        &self,
        args: acp::LoadSessionRequest,
    ) -> acp::Result<acp::LoadSessionResponse> {
        let posture = PermissionPosture::from_meta(args.meta.as_ref())?;
        let confirmation_timeout =
            permission_ask::ConfirmationTimeout::from_meta(args.meta.as_ref())?;
        let host = crate::host_context::studio_host_from_meta(args.meta.as_ref())
            .map_err(|error| acp::Error::invalid_params().data(error))?;
        self.validate_plugin_selection(args.meta.as_ref(), &args.mcp_servers)?;
        let session_id = args.session_id.0.to_string();
        let loading = self
            .session_loads
            .begin(&session_id)
            .map_err(|_| acp::Error::invalid_params().data("session load already in progress"))?;
        let (workspace, automatic_title) = self.admit_resume(&session_id, &args.cwd).await?;
        let queue = self
            .sessions
            .lock()
            .await
            .get(&session_id)
            .map(|live| Arc::clone(&live.turn_queue));
        let mut turn_permit = match &queue {
            Some(queue) => Some(queue.acquire_owned().await.ok_or_else(|| {
                acp::Error::invalid_params().data("session operation queue is full")
            })?),
            None => None,
        };
        if let Some(host) = &self.plugin_selection {
            host.validate_workspace(&self.launch.workspace)
                .and_then(|_| host.validate_workspace(&workspace))
                .map_err(|_| {
                    acp::Error::invalid_params().data("native plugin workspace is not admitted")
                })?;
        }
        let components = crate::harness_assemble::components_from_meta(args.meta.as_ref())
            .map_err(|error| acp::Error::invalid_params().data(error))?;
        let current = self.sessions.lock().await.get(&session_id).map(|live| {
            (
                live.model_id.clone(),
                live.effort,
                Arc::clone(&live.session),
            )
        });
        let restore_selection = current.is_none() && self.unattended.is_none();
        let (model_id, mut effort, legacy_goal) = match current {
            Some((model_id, effort, session)) => (
                model_id,
                effort,
                Some(load_legacy_goal_if_needed(&session, &workspace, &session_id).await?),
            ),
            None => {
                let default_model = self.model_id.lock().await.clone();
                let saved_model = args
                    .meta
                    .as_ref()
                    .filter(|_| restore_selection && !self.launch_model_override)
                    .and_then(|meta| meta.get("aster/sessionModelId"))
                    .and_then(serde_json::Value::as_str);
                if let Some(saved_model) = saved_model.filter(|model| !self.known_model(model)) {
                    return Err(acp::Error::invalid_params()
                        .data(format!("saved session model is unavailable: {saved_model}")));
                }
                let model_id = saved_model.unwrap_or(&default_model);
                let effort = if model_id == default_model || self.launch_effort_override {
                    *self.effort.lock().await
                } else {
                    None
                };
                (model_id.to_owned(), effort, None)
            }
        };
        self.refresh_model(&model_id, false).await;
        if restore_selection
            && !self.launch_effort_override
            && args
                .meta
                .as_ref()
                .and_then(|meta| meta.get("reasoningEffortModelId"))
                .and_then(serde_json::Value::as_str)
                == Some(model_id.as_str())
        {
            effort = models::selected_effort(args.meta.as_ref(), effort)?
                .filter(|saved| self.model_supports_effort(&model_id, saved.token));
        }
        let plugin_tools = crate::plugin_tools::entries_from_meta(args.meta.as_ref());
        self.admit_studio_documents(args.meta.as_ref());
        let session_mcp = session_mcp_configs(&args.mcp_servers);
        let mcp_reservation = self
            .sync_session_mcp_servers(Some(session_id.as_ref()), &args.mcp_servers)
            .await?;
        let setup = SessionSetup {
            workspace: workspace.clone(),
            model_id: &model_id,
            effort,
            host,
            components: &components,
            mcp_servers: session_mcp,
        };
        let prepare = async |live: LiveSession| {
            let live = self.finish_plugin_tools(live, plugin_tools).await?;
            let goal = match legacy_goal {
                Some(goal) => goal,
                None => load_legacy_goal_if_needed(&live.session, &workspace, &session_id).await?,
            };
            let commands = commands::session_commands(&live.session)?;
            if let Some(posture) = posture {
                live.set_posture(posture, Vec::new())?;
            }
            if let Some(timeout) = confirmation_timeout {
                live.set_confirmation_timeout(timeout).await;
            } else {
                live.sync_confirmation_timeout().await;
            }
            Ok((live, goal, commands))
        };
        let replacement = {
            let sessions = self.sessions.lock().await;
            sessions
                .get(&session_id)
                .map(|current| {
                    let permit = turn_permit
                        .take()
                        .filter(|_| {
                            queue
                                .as_ref()
                                .is_some_and(|queue| Arc::ptr_eq(queue, &current.turn_queue))
                        })
                        .ok_or_else(|| {
                            acp::Error::invalid_params().data("session changed during load; retry")
                        })?;
                    Ok::<_, acp::Error>((
                        Arc::clone(current),
                        current.turn_queue.reserve_replacement()?,
                        permit,
                    ))
                })
                .transpose()?
        };
        let ((live, goal, commands), owner) = match replacement {
            Some((current, reservation, permit)) => (
                self.replace_core_session(&current, setup, true, prepare)
                    .await?,
                Some((reservation, permit)),
            ),
            None => {
                let built = self.open_core_session(&session_id, setup, true).await?;
                let session = Arc::clone(&built.session);
                match prepare(built).await {
                    Ok(prepared) => (prepared, None),
                    Err(error) => {
                        session.close().await;
                        return Err(error);
                    }
                }
            }
        };
        let (modes, models, transcript, goal, available_commands) = {
            let modes = live
                .permissions
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .posture
                .modes();
            let effort_token = live.effort.map(|limits| limits.token);
            let models = self.model_state_with(&live.model_id, effort_token);
            let transcript = Arc::clone(&live.session);
            (modes, models, transcript, goal, commands)
        };
        let _turn_permit = match owner {
            Some((reservation, permit)) => Some(
                self.publish_replacement(session_id.clone(), live, reservation, permit)
                    .await?,
            ),
            None => {
                self.sessions
                    .lock()
                    .await
                    .insert(session_id.clone(), Arc::new(live));
                turn_permit
            }
        };
        drop(mcp_reservation);
        loading.ready();
        use aster_core::fact_control::InterruptedTurnState;
        let transcript_for_probe = Arc::clone(&transcript);
        let session_id_for_log = session_id.clone();
        let (interrupted_state, unresolved_obligations, bound_goal_for_load) =
            tokio::task::spawn_blocking(move || {
                let interrupted = transcript_for_probe
                    .interrupted_turn_state()
                    .inspect_err(|error| {
                        tracing::warn!(session_id = %session_id_for_log, %error, "could not inspect interrupted execution on load");
                    })
                    .ok();
                let unresolved = if interrupted == Some(InterruptedTurnState::UnresolvedTool) {
                    transcript_for_probe
                        .unresolved_effect_obligations()
                        .unwrap_or_default()
                } else {
                    Vec::new()
                };
                let bound_goal = transcript_for_probe.goal_definition();
                (interrupted, unresolved, bound_goal)
            })
            .await
            .map_err(|error| acp::Error::internal_error().data(error.to_string()))?;
        let active_goal_resumable = match bound_goal_for_load {
            Ok(Some(goal)) => {
                goal.state == aster_core::goal_control::GoalState::Active
                    && goal.plan_accepted
                    && !goal.ready_steps().is_empty()
            }
            Ok(None) => goal.as_ref().is_some_and(|legacy| !legacy.paused),
            Err(_) => false,
        };
        if let Some(goal) = goal {
            self.goals.lock().await.insert(session_id.clone(), goal);
        } else {
            self.goals.lock().await.remove(&session_id);
        }
        self.reapply_active_goal(&session_id).await;
        // The pager keeps `isReplay` updates only while this load is in flight
        // (and for a short grace after). Emit before the response returns.
        if let Err(error) = self
            .replay_loaded_transcript(&args.session_id, &transcript)
            .await
        {
            tracing::warn!(%session_id, %error, "session committed but transcript replay delivery failed");
        }
        if let (true, Some(title)) = (self.client_terminal_markdown.get(), automatic_title) {
            self.emit_automatic_title(&args.session_id, &title).await;
        }
        let config_options = Self::model_config_options(&models);
        self.announce_commands(&session_id, available_commands);
        self.announce_tooling(&session_id, session_tooling_projection(&transcript).await);
        self.announce_session_usage(&session_id, &transcript);
        let mut meta = acp::Meta::new();
        meta.insert(
            "interruptedTurnResumable".into(),
            serde_json::json!(interrupted_state == Some(InterruptedTurnState::Resumable)),
        );
        meta.insert(
            "interruptedTurnUnresolvedTool".into(),
            serde_json::json!(interrupted_state == Some(InterruptedTurnState::UnresolvedTool)),
        );
        meta.insert(
            "unresolvedObligationIds".into(),
            serde_json::json!(unresolved_obligations),
        );
        meta.insert(
            "activeGoalResumable".into(),
            serde_json::json!(
                active_goal_resumable
                    && matches!(
                        interrupted_state,
                        Some(InterruptedTurnState::Idle | InterruptedTurnState::Resumable)
                    )
            ),
        );
        {
            let sessions = self.sessions.lock().await;
            if let Some(live) = sessions.get(&session_id) {
                session_open::release_deferred_workspace_startup(live);
            }
        }
        Ok(acp::LoadSessionResponse::new()
            .modes(modes)
            .models(models)
            .config_options(config_options)
            .meta(Some(meta)))
    }

    /// ACP session modes: the Aster permission/mode surface. `plan` enables
    /// maker planning; every other mode runs with the session's configured
    /// planning default.
    async fn set_session_mode(
        &self,
        args: acp::SetSessionModeRequest,
    ) -> acp::Result<acp::SetSessionModeResponse> {
        let session_key = args.session_id.0.to_string();
        let posture = PermissionPosture::parse(args.mode_id.0.as_ref())?;
        self.update_session_posture(&session_key, posture, Vec::new())
            .await?;
        self.emit_permission_mode(args.session_id, posture).await;
        Ok(acp::SetSessionModeResponse::new())
    }

    async fn set_session_model(
        &self,
        args: acp::SetSessionModelRequest,
    ) -> acp::Result<acp::SetSessionModelResponse> {
        let model_id = args.model_id.0.to_string();
        if !self.known_model(&model_id) {
            return Err(acp::Error::invalid_params().data(format!("unknown model id: {model_id}")));
        }

        let session_key = args.session_id.0.to_string();
        let turn_queue = self
            .sessions
            .lock()
            .await
            .get(&session_key)
            .map(|live| Arc::clone(&live.turn_queue))
            .ok_or_else(|| acp::Error::invalid_params().data("unknown session id"))?;
        let turn_permit = turn_queue
            .acquire_owned()
            .await
            .ok_or_else(|| acp::Error::invalid_params().data("session operation queue is full"))?;
        let changed = self
            .sessions
            .lock()
            .await
            .get(&session_key)
            .is_some_and(|live| live.model_id != model_id);
        self.refresh_model(&model_id, changed).await;
        let (current, reservation) = {
            let sessions = self.sessions.lock().await;
            let current = sessions
                .get(&session_key)
                .ok_or_else(|| acp::Error::invalid_params().data("unknown session id"))?;
            if !Arc::ptr_eq(&turn_queue, &current.turn_queue) {
                return Err(acp::Error::invalid_params()
                    .data("session was replaced while waiting to switch model"));
            }
            (
                Arc::clone(current),
                current.turn_queue.reserve_replacement()?,
            )
        };
        let effort = self.select_model_effort(&model_id, args.meta.as_ref(), current.effort)?;
        let live = self
            .replace_core_session(
                &current,
                SessionSetup {
                    workspace: current.workspace.clone(),
                    model_id: &model_id,
                    effort,
                    host: current.host.clone(),
                    components: &current.components,
                    mcp_servers: current.mcp_servers.clone(),
                },
                false,
                async |live| {
                    live.sync_confirmation_timeout().await;
                    self.finish_plugin_tools(live, current.plugin_tools.clone())
                        .await
                },
            )
            .await?;
        session_open::start_workspace_indexing(&live);
        let _turn_permit = self
            .publish_replacement(session_key.clone(), live, reservation, turn_permit)
            .await?;
        self.reapply_active_goal(&session_key).await;
        *self.model_id.lock().await = model_id;
        *self.effort.lock().await = effort;
        let tooling = {
            let sessions = self.sessions.lock().await;
            sessions
                .get(&session_key)
                .map(|live| Arc::clone(&live.session))
        };
        if let Some(session) = tooling {
            self.announce_tooling(&session_key, session_tooling_projection(&session).await);
        }

        self.emit_model_catalog().await;
        Ok(acp::SetSessionModelResponse::new().meta(Some(
            [(
                "reasoningEffort".into(),
                serde_json::json!(effort.map_or("default", |selection| selection.token)),
            )]
            .into_iter()
            .collect(),
        )))
    }

    async fn set_session_config_option(
        &self,
        args: acp::SetSessionConfigOptionRequest,
    ) -> acp::Result<acp::SetSessionConfigOptionResponse> {
        if args.config_id.0.as_ref() != MODEL_CONFIG_ID {
            return Err(acp::Error::invalid_params().data(format!(
                "unknown config option: {} (expected {MODEL_CONFIG_ID})",
                args.config_id.0
            )));
        }
        let acp::SessionConfigOptionValue::ValueId { value } = args.value else {
            return Err(acp::Error::invalid_params().data("model config option takes a model id"));
        };
        let model_id = value.0.to_string();
        self.set_session_model(
            acp::SetSessionModelRequest::new(args.session_id, acp::ModelId::new(model_id.clone()))
                .meta(args.meta),
        )
        .await?;
        let effort_token = self.effort.lock().await.map(|limits| limits.token);
        let models = self.model_state_with(&model_id, effort_token);
        Ok(acp::SetSessionConfigOptionResponse::new(
            Self::model_config_options(&models),
        ))
    }

    async fn prompt(&self, args: acp::PromptRequest) -> acp::Result<acp::PromptResponse> {
        tracing::info!(target: "perf_probe", "prompt_enter");
        let requested_posture = PermissionPosture::from_meta(args.meta.as_ref())?;
        let requested_timeout = permission_ask::ConfirmationTimeout::from_meta(args.meta.as_ref())?;
        let send_now = match args.meta.as_ref().and_then(|meta| meta.get("sendNow")) {
            Some(serde_json::Value::Bool(value)) => *value,
            Some(_) => {
                return Err(acp::Error::invalid_params().data("sendNow must be a boolean"));
            }
            None => false,
        };
        let generate_title = match args
            .meta
            .as_ref()
            .and_then(|meta| meta.get("generateTitle"))
        {
            Some(serde_json::Value::Bool(value)) => *value,
            Some(_) => {
                return Err(acp::Error::invalid_params().data("generateTitle must be a boolean"));
            }
            None => false,
        };
        let resume_interrupted = match args
            .meta
            .as_ref()
            .and_then(|meta| meta.get("aster/resumeInterruptedTurn"))
        {
            Some(serde_json::Value::Bool(value)) => *value,
            Some(_) => {
                return Err(acp::Error::invalid_params()
                    .data("aster/resumeInterruptedTurn must be a boolean"));
            }
            None => false,
        };
        let session_key = args.session_id.0.to_string();
        let turn_started = std::time::Instant::now();
        let turn_started_ms = super::emit::unix_now_ms() as i64;
        let turn_queue = self
            .sessions
            .lock()
            .await
            .get(&session_key)
            .map(|live| Arc::clone(&live.turn_queue))
            .ok_or_else(|| acp::Error::invalid_params().data("unknown session id"))?;

        let (prompt, attachments) = Self::prompt_content(&args.prompt)?;
        let goal_op = crate::goal::parse_goal_command(&prompt);
        let inspection = inspection_commands::parse(&prompt);
        let core_command = goal_op.is_none()
            && inspection.is_none()
            && aster_core::commands::CommandRegistry::is_command(&prompt);
        let generate_title = generate_title && !core_command;
        if !attachments.is_empty() {
            let sessions = self.sessions.lock().await;
            let live = sessions
                .get(&session_key)
                .ok_or_else(|| acp::Error::invalid_params().data("unknown session id"))?;
            if self.text_only_model(&live.model_id) {
                return Err(acp::Error::invalid_params()
                    .data("the selected model does not support image input; select an image-capable model"));
            }
        }
        if !attachments.is_empty()
            && (self.unattended.is_some() || goal_op.is_some() || inspection.is_some())
        {
            return Err(acp::Error::invalid_params()
                .data("image attachments are supported for ordinary model turns"));
        }
        if prompt.trim().is_empty() && attachments.is_empty() && !resume_interrupted {
            return Ok(acp::PromptResponse::new(acp::StopReason::EndTurn));
        }
        if resume_interrupted && (!attachments.is_empty() || self.unattended.is_some()) {
            return Err(acp::Error::invalid_params()
                .data("aster/resumeInterruptedTurn only supports interactive text turns"));
        }
        let output_schema = match args.meta.as_ref().and_then(|meta| meta.get("outputSchema")) {
            Some(schema) if schema.is_object() => {
                aster_core::validate_output_schema(schema)
                    .map_err(|error| acp::Error::invalid_params().data(error.to_string()))?;
                Some(schema.clone())
            }
            Some(_) => {
                return Err(
                    acp::Error::invalid_params().data("outputSchema must be a JSON Schema object")
                );
            }
            None => None,
        };
        if output_schema.is_some()
            && (self.unattended.is_some() || goal_op.is_some() || inspection.is_some())
        {
            return Err(acp::Error::invalid_params()
                .data("outputSchema is supported only for ordinary model turns"));
        }
        if let Err(message) = configured_model_id(&self.model_id.lock().await) {
            return Err(acp::Error::invalid_params().data(message));
        }
        // Reserve the queue slot before cancelling an active turn for `sendNow`,
        // so a prompt rejected by MAX_QUEUED_PROMPTS never disrupts the running turn.
        // Owned permit so a cancelled turn can move the guard into a detached join.
        let slot = match turn_queue.reserve() {
            Some(slot) => slot,
            None => {
                return Err(acp::Error::invalid_params().data(format!(
                    "prompt queue is full ({MAX_QUEUED_PROMPTS} waiting behind the active \
                     turn); the session is still working through queued prompts"
                )));
            }
        };
        // Echo the client's prompt id on every notification (the ACP
        // prompt-ack contract): the pager disarms its ack watch on the
        // first update naming the prompt, including immediate queue entry
        // while another turn or detached cancel hold owns `turn_queue`.
        let client_prompt_id = args
            .meta
            .as_ref()
            .and_then(|meta| meta.get("promptId"))
            .and_then(|v| v.as_str())
            .map(str::to_string);
        let queued_guard = if turn_queue.is_locked() {
            if let Some(prompt_id) = client_prompt_id.as_deref() {
                let (guard, queued_entries) =
                    turn_queue.register_queued(prompt_id.to_owned(), prompt.clone());
                let client = self.client.borrow().clone();
                if let Some(client) = client {
                    let running_prompt_id = self
                        .turn_generation
                        .lock()
                        .await
                        .get(&session_key)
                        .and_then(|turn| turn.prompt_id.clone());
                    let entries: Vec<serde_json::Value> = queued_entries
                        .into_iter()
                        .enumerate()
                        .map(|(position, (id, text))| {
                            serde_json::json!({
                                "id": id,
                                "version": 0,
                                "kind": "prompt",
                                "text": text,
                                "position": position,
                            })
                        })
                        .collect();
                    let mut payload = serde_json::json!({
                        "sessionId": session_key,
                        "entries": entries,
                    });
                    if let Some(running_pid) = running_prompt_id {
                        payload["runningPromptId"] = serde_json::Value::String(running_pid);
                    }
                    if let Ok(params) = serde_json::value::to_raw_value(&payload) {
                        if let Err(error) = client
                            .ext_notification(acp::ExtNotification::new(
                                "aster/queue/changed",
                                params.into(),
                            ))
                            .await
                        {
                            tracing::warn!(
                                session_id = %session_key,
                                %error,
                                "failed to emit immediate queued aster/queue/changed ack"
                            );
                        }
                    }
                }
                Some(guard)
            } else {
                None
            }
        } else {
            None
        };
        if send_now {
            self.cancel(acp::CancelNotification::new(args.session_id.clone()))
                .await?;
        }
        // Snapshot the session-wide cancel epoch AFTER `send_now`'s own cancel
        // so any subsequent `cancel(None)` arriving while this prompt waits in
        // `turn_queue` reliably cancels it instead of only re-cancelling the
        // previous generation.
        let entry_cancel_epoch = turn_queue.cancel_all_epoch();
        let turn_permit = turn_queue.lock_reserved_with_priority(slot, send_now).await;
        drop(queued_guard);
        let _active_prompt_guard = turn_queue.enter_prompt();
        // The preceding turn must finish before its tool set can change.
        if self.computer_per_turn.get() {
            let enabled = args
                .meta
                .as_ref()
                .and_then(|m| m.get("aster/computerUse"))
                .and_then(serde_json::Value::as_bool)
                == Some(true);
            let live = self
                .sessions
                .lock()
                .await
                .get(&session_key)
                .cloned()
                .ok_or_else(|| acp::Error::invalid_params().data("unknown session id"))?;
            self.sync_computer_tool(&live, enabled)?;
        }
        let terminal_user_text = if self.client_terminal_markdown.get()
            && self.unattended.is_none()
            && !resume_interrupted
            && output_schema.is_none()
            && inspection.is_none()
            && !core_command
        {
            match &goal_op {
                Some(crate::goal::GoalOp::Set(objective)) => Some(objective.as_str()),
                None => Some(prompt.as_str()),
                _ => None,
            }
            .filter(|text| !text.trim().is_empty())
        } else {
            None
        };
        let (generation, pre_cancelled) = {
            let mut generations = self.turn_generation.lock().await;
            let slot = generations.entry(session_key.clone()).or_default();
            slot.number = slot.number.saturating_add(1);
            // Only a preempting `sendNow` prompt is invalidated by a subsequent
            // nameless `session/cancel`; ordinary queued prompts must survive
            // cancelling the running turn (`turn-queue-order` ACP v1 contract).
            let mut pre_cancelled = send_now && turn_queue.cancel_all_epoch() > entry_cancel_epoch;
            if let Some(prompt_id) = &client_prompt_id {
                slot.completed_prompts.retain(|(id, _)| id != prompt_id);
                if let Some(pos) = slot
                    .cancelled_prompt_ids
                    .iter()
                    .position(|id| id == prompt_id)
                {
                    slot.cancelled_prompt_ids.remove(pos);
                    pre_cancelled = true;
                }
            }
            slot.prompt_id = client_prompt_id.clone();
            slot.follow_up = terminal_user_text.map(|prompt| follow_up::TurnFollowUp {
                prompt: prompt.chars().take(4_000).collect(),
                response: None,
            });
            (slot.number, pre_cancelled)
        };
        if pre_cancelled {
            let finished = self
                .finish_prompt(
                    &session_key,
                    generation,
                    client_prompt_id.as_deref(),
                    Ok(acp::PromptResponse::new(acp::StopReason::Cancelled)),
                )
                .await;
            drop(turn_permit);
            return finished;
        }
        let session = {
            let mut sessions = self.sessions.lock().await;
            let session_result: acp::Result<(Arc<LiveSession>, Arc<AgentSession>)> =
                match sessions.get_mut(&session_key) {
                    Some(live) => {
                        if let Some(posture) = requested_posture {
                            live.set_posture(posture, Vec::new())
                                .map(|()| (Arc::clone(live), Arc::clone(&live.session)))
                        } else {
                            Ok((Arc::clone(live), Arc::clone(&live.session)))
                        }
                    }
                    None => Err(acp::Error::invalid_params().data("unknown session id")),
                };
            drop(sessions);
            match session_result {
                Ok((live, session)) => {
                    if let Some(timeout) = requested_timeout {
                        live.set_confirmation_timeout(timeout).await;
                    }
                    session
                }
                Err(error) => {
                    let finished = self
                        .finish_prompt(
                            &session_key,
                            generation,
                            client_prompt_id.as_deref(),
                            Err(error),
                        )
                        .await;
                    drop(turn_permit);
                    return finished;
                }
            }
        };
        if let Some(live) = self.sessions.lock().await.get(&session_key) {
            *live
                .turn_started
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner) = Some(turn_started);
            *live
                .turn_started_ms
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner) = Some(turn_started_ms);
        }
        let notify_result: acp::Result<()> = async {
            let client = self.client.borrow().clone();
            if let (Some(prompt_id), Some(client)) = (client_prompt_id.as_deref(), client) {
                // The pager adopts a queued turn from the running queue identity
                // before accepting its deltas; the prompt response alone is too late.
                let remaining_queued = turn_queue.queued_snapshot();
                let mut payload = serde_json::json!({
                    "sessionId": session_key,
                    "runningPromptId": prompt_id,
                    "runningText": prompt,
                    "runningKind": "prompt",
                });
                if !remaining_queued.is_empty() {
                    payload["entries"] = serde_json::Value::Array(
                        remaining_queued
                            .into_iter()
                            .enumerate()
                            .map(|(position, (id, text))| {
                                serde_json::json!({
                                    "id": id,
                                    "version": 0,
                                    "kind": "prompt",
                                    "text": text,
                                    "position": position,
                                })
                            })
                            .collect(),
                    );
                }
                let params = serde_json::value::to_raw_value(&payload)
                    .map_err(|error| acp::Error::internal_error().data(error.to_string()))?;
                client
                    .ext_notification(acp::ExtNotification::new(
                        "aster/queue/changed",
                        params.into(),
                    ))
                    .await?;
            }
            Ok(())
        }
        .await;
        if let Err(error) = notify_result {
            let result = self
                .finish_prompt(
                    &session_key,
                    generation,
                    client_prompt_id.as_deref(),
                    Err(error),
                )
                .await;
            drop(turn_permit);
            return result;
        }
        // After queue identity: unlock Thinking / streamStartMs before hooks/LLM.
        // Must not precede `_aster/queue/changed` (ACP `queue-running-identity`).
        self.emit_turn_started_chrome(&args.session_id).await;
        if let Some(posture) = requested_posture {
            self.emit_permission_mode(args.session_id.clone(), posture)
                .await;
        }
        let automatic_title = terminal_user_text
            .filter(|_| !generate_title && !session.has_history())
            .map(str::to_owned);
        if let Some(unattended) = &self.unattended {
            if let Some(user_text) = automatic_title.as_deref() {
                self.start_automatic_title(&session, user_text);
            }
            // A task that starts with `/goal` is task text, not a goal command.
            // Keep `turn_permit` alive until `finish_prompt` completes so a queued
            // prompt cannot interleave and steal `prompt_id`.
            let mut held_permit = Some(turn_permit);
            let response = self
                .unattended_prompt(
                    &args.session_id,
                    &session,
                    &prompt,
                    generation,
                    &mut held_permit,
                    unattended,
                )
                .await;
            let finished = self
                .finish_prompt(
                    &session_key,
                    generation,
                    client_prompt_id.as_deref(),
                    response,
                )
                .await;
            drop(held_permit);
            return finished;
        }
        let turn = crate::host_context::turn_context_from_meta(args.meta.as_ref());
        let observation = crate::run_observation::Binding::from_meta(args.meta.as_ref());
        let title_cancel = tokio_util::sync::CancellationToken::new();
        let _cancel_title_on_drop = title_cancel.clone().drop_guard();
        let mut inflight_title: Option<tokio::task::JoinHandle<Option<String>>> = None;
        // Capture the starting cut while holding the same permit as the prompt.
        // A successful reply alone does not prove a new turn.complete was committed.
        let boundary_start = if args.meta.as_ref().and_then(|m| m.get("aster/turnBoundary"))
            == Some(&serde_json::Value::Bool(true))
        {
            let source = Arc::clone(&session);
            tokio::task::spawn_blocking(move || {
                source
                    .transcript_page(aster_core::store::TranscriptPageRequest {
                        cursor: None,
                        limit: 1,
                    })
                    .ok()
                    .map(|page| page.source_cut.seq)
            })
            .await
            .ok()
            .flatten()
        } else {
            None
        };
        let (mut response, held_permit) = if resume_interrupted {
            if output_schema.is_some() {
                (
                    Err(acp::Error::invalid_params()
                        .data("aster/resumeInterruptedTurn does not accept outputSchema")),
                    Some(turn_permit),
                )
            } else {
                let (retry_observer, retry_forwarder) =
                    self.provider_retry_forwarder(&args.session_id);
                let (response, returned_permit) = aster_core::llm::with_retry_observer(
                    retry_observer,
                    self.stream_turn(
                        &args.session_id,
                        &session,
                        "",
                        &[],
                        generation,
                        turn_permit,
                        observation.as_ref(),
                        None,
                        requested_posture,
                        None,
                        true,
                        None,
                    ),
                )
                .await;
                retry_forwarder.finish().await;
                (response, returned_permit)
            }
        } else if let Some(op) = goal_op {
            if let Some(user_text) = automatic_title.as_deref() {
                self.start_automatic_title(&session, user_text);
            }
            tracing::info!(target: "perf_probe", "goal_command_branch");
            let mut goal_permit = Some(turn_permit);
            let (retry_observer, retry_forwarder) = self.provider_retry_forwarder(&args.session_id);
            let result = aster_core::llm::with_retry_observer(
                retry_observer,
                self.handle_goal(
                    &args.session_id,
                    &session,
                    op,
                    generation,
                    &mut goal_permit,
                    observation.as_ref(),
                ),
            )
            .await;
            retry_forwarder.finish().await;
            (result, goal_permit)
        } else if let Some(command) = inspection {
            let result = self.handle_inspection_command(&session, command).await;
            let response = match result {
                Ok(text) => {
                    self.emit_text(&args.session_id, &text, false).await;
                    Ok(acp::PromptResponse::new(acp::StopReason::EndTurn))
                }
                Err(error) => Err(error),
            };
            (response, Some(turn_permit))
        } else {
            if generate_title && output_schema.is_none() && !session.has_history() {
                let title_session = Arc::clone(&session);
                let title_prompt = prompt.clone();
                let cancel = title_cancel.clone();
                inflight_title = Some(tokio::spawn(async move {
                    title_session
                        .generate_first_turn_title(&title_prompt, cancel)
                        .await
                }));
            }
            let session_for_goal = Arc::clone(&session);
            let bound_goal_result =
                tokio::task::spawn_blocking(move || session_for_goal.goal_definition())
                    .await
                    .map_err(|error| acp::Error::internal_error().data(error.to_string()))
                    .and_then(|res| {
                        res.map_err(|error| acp::Error::invalid_params().data(error.to_string()))
                    });
            match bound_goal_result {
                Err(error) => (Err(error), Some(turn_permit)),
                Ok(bound_goal) => {
                    let guard_err = if let Some(bound) = bound_goal.as_ref() {
                        self.bound_goal_prompt_guard(&args.session_id, &prompt, bound)
                            .await
                    } else {
                        None
                    };
                    if let Some(err) = guard_err {
                        (Err(err), Some(turn_permit))
                    } else {
                        let prepared: acp::Result<(String, Option<ResearchGate>)> = async {
                            let goal = if bound_goal.is_some() {
                                None
                            } else {
                                crate::goal::apply_session_goal(
                                    &session,
                                    crate::goal::GoalOp::Status,
                                )
                                .await
                                .map_err(|error| {
                                    acp::Error::invalid_params().data(error.to_string())
                                })?
                                .next
                            };
                            {
                                let mut goals = self.goals.lock().await;
                                if let Some(goal) = &goal {
                                    goals.insert(session_key.clone(), goal.clone());
                                } else {
                                    goals.remove(&session_key);
                                }
                            }
                            let prompt = crate::goal::standing_goal_prompt(goal.as_ref(), &prompt);
                            let prompt = crate::host_context::apply_turn_directives(&prompt, &turn);
                            let gate = if turn.research || turn.plan_first {
                                let sessions = self.sessions.lock().await;
                                let live = sessions.get(&session_key).ok_or_else(|| {
                                    acp::Error::invalid_params().data("unknown session id")
                                })?;
                                Some(ResearchGate::enter(live)?)
                            } else {
                                None
                            };
                            Ok((prompt, gate))
                        }
                        .await;
                        match prepared {
                            Ok((prepared_prompt, gate)) => {
                                let (retry_observer, retry_forwarder) =
                                    self.provider_retry_forwarder(&args.session_id);
                                let (response, returned_permit) =
                                    aster_core::llm::with_retry_observer(
                                        retry_observer,
                                        self.stream_turn(
                                            &args.session_id,
                                            &session,
                                            &prepared_prompt,
                                            &attachments,
                                            generation,
                                            turn_permit,
                                            observation.as_ref(),
                                            gate,
                                            requested_posture,
                                            output_schema.as_ref(),
                                            false,
                                            automatic_title
                                                .as_deref()
                                                .map(|user_text| (&session, user_text)),
                                        ),
                                    )
                                    .await;
                                retry_forwarder.finish().await;
                                (response, returned_permit)
                            }
                            Err(error) => (Err(error), Some(turn_permit)),
                        }
                    }
                }
            }
        };
        if let (Some(start), Some(_), Ok(result)) = (boundary_start, &held_permit, &mut response) {
            if result.stop_reason == acp::StopReason::EndTurn {
                let source = Arc::clone(&session);
                if let Ok(Some(id)) = tokio::task::spawn_blocking(move || {
                    use aster_core::store::TranscriptEntryKind;
                    let entries = source.transcript_entries().ok()?;
                    let (last, previous) = entries.split_last()?;
                    (last.kind == TranscriptEntryKind::TurnComplete
                        && last.fact_seq > start
                        && !previous.iter().any(|entry| {
                            entry.fact_seq > start
                                && entry.kind == TranscriptEntryKind::TurnComplete
                        }))
                    .then(|| last.entry_id.clone())
                })
                .await
                {
                    result
                        .meta
                        .get_or_insert_with(acp::Meta::new)
                        .insert("aster/turnBoundary".into(), id.into());
                }
            }
        }
        let mut deferred_title: Option<tokio::task::JoinHandle<Option<String>>> = None;
        if generate_title && output_schema.is_none() {
            match &mut response {
                Ok(result) if result.stop_reason == acp::StopReason::EndTurn => {
                    let mut handle = inflight_title.take().unwrap_or_else(|| {
                        let title_session = Arc::clone(&session);
                        let title_prompt = prompt.clone();
                        tokio::spawn(async move {
                            title_session.generate_session_title(&title_prompt).await
                        })
                    });
                    // Bound title wait while holding `turn_permit` so slow title
                    // LLM calls cannot block queued prompts; if slower than 500ms,
                    // detach and emit the title asynchronously after permit release.
                    match tokio::time::timeout(std::time::Duration::from_millis(500), &mut handle)
                        .await
                    {
                        Ok(Ok(Some(title))) => {
                            result
                                .meta
                                .get_or_insert_with(acp::Meta::new)
                                .insert("sessionTitle".into(), title.into());
                        }
                        Ok(_) => {}
                        Err(_) => {
                            _cancel_title_on_drop.disarm();
                            deferred_title = Some(handle);
                        }
                    }
                }
                _ => {
                    title_cancel.cancel();
                }
            }
        } else {
            title_cancel.cancel();
        }
        self.emit_xai_session_update(
            &args.session_id,
            serde_json::json!({
                "sessionUpdate":"model_info",
                "sessionTotalTokens":session.recorded_usage_tokens().2
            }),
        )
        .await;
        tracing::info!(target: "perf_probe", "prompt_return");
        let finished = self
            .finish_prompt(
                &session_key,
                generation,
                client_prompt_id.as_deref(),
                response,
            )
            .await;
        drop(held_permit);
        if let Some(handle) = deferred_title {
            if let Some(client) = self.client.borrow().as_ref().map(Rc::downgrade) {
                let session_id = args.session_id.clone();
                let title_session = Arc::clone(&session);
                tokio::task::spawn_local(async move {
                    if let Ok(Some(title)) = handle.await {
                        if !title_session.is_closed() {
                            if let Some(client) = client.upgrade() {
                                emit::send_session_update(
                                    &client,
                                    &session_id,
                                    acp::Meta::new(),
                                    serde_json::json!({
                                        "sessionUpdate": "session_summary_generated",
                                        "session_summary": title,
                                    }),
                                )
                                .await;
                            }
                        }
                    }
                });
            }
        }
        finished
    }

    async fn ext_method(&self, args: acp::ExtRequest) -> acp::Result<acp::ExtResponse> {
        match HostMethod::parse(args.method.as_ref()) {
            Some(method) => self.answer_host_method(method, &args).await,
            None => Err(acp::Error::method_not_found().data(args.method.to_string())),
        }
    }

    async fn cancel(&self, args: acp::CancelNotification) -> acp::Result<()> {
        let session_key = args.session_id.0.to_string();
        let prompt_id = match args.meta.as_ref().and_then(|meta| meta.get("promptId")) {
            None => None,
            Some(serde_json::Value::String(id)) if !id.is_empty() && id.len() <= 4096 => {
                Some(id.as_str())
            }
            Some(_) => {
                return Err(acp::Error::invalid_params()
                    .data("cancel promptId must be a nonempty string <= 4096 bytes"));
            }
        };
        if prompt_id.is_none() {
            let compaction = self.manual_compactions.borrow().get(&session_key).cloned();
            if let Some(compaction) = compaction {
                compaction.cancel();
                // Only return early if no active turn holds `turn_queue`; a
                // queued manual compaction waiting behind an active turn must
                // not hijack `cancel(None)` or `sendNow`.
                let turn_active = self
                    .sessions
                    .lock()
                    .await
                    .get(&session_key)
                    .is_some_and(|live| live.turn_queue.is_locked());
                if !turn_active {
                    return Ok(());
                }
            }
        }
        let generation = {
            let mut generations = self.turn_generation.lock().await;
            let current = generations.get(&session_key);
            if let Some(id) = prompt_id {
                if current.and_then(|turn| turn.prompt_id.as_deref()) != Some(id) {
                    // Remember cancellations arriving before the targeted prompt
                    // acquires `turn_permit` and increments `turn_generation`.
                    let slot = generations.entry(session_key.clone()).or_default();
                    if !slot.completed_prompts.iter().any(|(done, _)| done == id)
                        && !slot.cancelled_prompt_ids.iter().any(|seen| seen == id)
                    {
                        slot.cancelled_prompt_ids.push_back(id.to_owned());
                        if slot.cancelled_prompt_ids.len() > MAX_QUEUED_PROMPTS {
                            slot.cancelled_prompt_ids.pop_front();
                        }
                    }
                    return Ok(());
                }
            }
            current.map(|turn| turn.number).unwrap_or(0)
        };
        self.cancelled_generation
            .lock()
            .await
            .insert(session_key.clone(), generation);
        self.turn_cancel.notify_waiters();
        let session = {
            let sessions = self.sessions.lock().await;
            if prompt_id.is_none() {
                if let Some(live) = sessions.get(&session_key) {
                    live.turn_queue.bump_cancel_all();
                }
            }
            sessions.get(&session_key).map(|live| live.session.clone())
        };
        if let Some(session) = session {
            let run = session.current_run().await;
            if self
                .turn_generation
                .lock()
                .await
                .get(&session_key)
                .map(|turn| turn.number)
                .unwrap_or(0)
                != generation
            {
                return Ok(());
            }
            if let Some(run) = run {
                run.cancel().await;
            }
            if self
                .turn_generation
                .lock()
                .await
                .get(&session_key)
                .map(|turn| turn.number)
                .unwrap_or(0)
                != generation
            {
                return Ok(());
            }
            let cancel_subagents = args
                .meta
                .as_ref()
                .and_then(|meta| meta.get("cancelSubagents"))
                .and_then(serde_json::Value::as_bool)
                .unwrap_or(true);
            if cancel_subagents {
                for task in session.pending_subagent_tasks().await {
                    session.cancel_subagent_task(&task.task_id).await;
                }
            }
        }
        Ok(())
    }
}

impl AsterCodeAgent {
    /// Rejects ordinary prompts when a bound Goal cannot run directly so the
    /// user receives immediate `/goal resume` / `/goal clear` recovery guidance.
    async fn bound_goal_prompt_guard(
        &self,
        session_id: &acp::SessionId,
        prompt: &str,
        bound: &aster_core::goal_control::DurableGoalDefinitionV1,
    ) -> Option<acp::Error> {
        let needs_plan = !bound.plan_accepted
            && !matches!(
                bound.state,
                aster_core::goal_control::GoalState::Completed
                    | aster_core::goal_control::GoalState::Cancelled
            );
        let is_paused = bound.state == aster_core::goal_control::GoalState::Paused;
        if !needs_plan && !is_paused {
            return None;
        }
        let language = self.goal_language(session_id).await.for_user_text(prompt);
        if needs_plan {
            Some(super::goal_ext::goal_plan_required_error(language))
        } else {
            Some(super::goal_ext::goal_paused_error(language))
        }
    }
}

/// Initialize meta map: each governed switch id → enabled (Removed is false).
fn feature_switch_admission_meta() -> serde_json::Value {
    let mut map = serde_json::Map::new();
    for spec in aster_core::capability::FEATURE_SWITCHES {
        let enabled = aster_core::capability::feature_switch_enabled(spec.id).unwrap_or(false);
        map.insert(spec.id.to_string(), serde_json::Value::Bool(enabled));
    }
    serde_json::Value::Object(map)
}

/// Initialize meta map: each governed switch id → stage string.
fn feature_switch_stage_meta() -> serde_json::Value {
    let mut map = serde_json::Map::new();
    for spec in aster_core::capability::FEATURE_SWITCHES {
        map.insert(
            spec.id.to_string(),
            serde_json::Value::String(spec.stage.as_str().to_string()),
        );
    }
    serde_json::Value::Object(map)
}
