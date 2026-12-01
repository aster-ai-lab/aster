//! Headless single-turn mode (`aster -p "prompt"`).
//!
//! Starts the `aster-acp` sidecar and drives the ACP lifecycle
//! (init, auth, session, prompt). Streams to stdout and exits via `CancellationToken`.
use crate::acp::model_state::{EffortTokenError, ModelState};
use crate::acp::spawn::{AgentShutdownGuard, SpawnedAgent};
use crate::app::effects::acp_send_bounded;
use crate::app::prompt_ack::{PromptAckDeadlines, PromptAckWatch};
use crate::app::subagent::{
    SubagentLifecycleEffect, SubagentLifecycleReduction, SubagentLifecycleState,
    SubagentLifecycleTransition,
};
use crate::app::worktree_session::{
    WorktreeSpec, create_worktree, new_worktree_id, note_orphaned_worktree,
    resume_session_into_worktree,
};
use crate::best_effort_stderr::eprint_line;
use crate::client_identity::{HEADLESS_CLIENT_TYPE, PAGER_CLIENT_VERSION};
use crate::headless::reducer::{
    Lifecycle, Reducer, SessionContext, StreamEvent, TurnEnd, map_session_update, reducer_for,
};
use agent_client_protocol as acp;
use anyhow::Result;
use aster_acp_lib::{AcpAgentTx, AcpClientMessageBox, AcpClientRx, acp_send};
use aster_shell::agent::auth_method::AuthMethodKind;
use aster_shell::agent::config::Config as AgentConfig;
use aster_shell::extensions::memory::MemoryFlushResponse;
use aster_shell::extensions::task::KillTaskRequest;
use aster_shell::sampling::error::{
    RATE_LIMITED_ERROR_CODE, error_detail_from_data, format_rate_limited_user_message,
};
use aster_shell::sampling::types::{
    REASONING_EFFORT_META_KEY, parse_canonical_effort_token, reasoning_effort_meta_value,
};
use aster_shell::util::config as cli_config;
use aster_telemetry::startup::PendingStartup;
use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};
use tokio_util::sync::CancellationToken;
mod ext_protocol;
mod mcp_init;
mod persistence;
use persistence::HeadlessPersistence;
mod prompt_ack;
mod reducer;
mod signals;
use ext_protocol::{ExtEvent, handle_ext_notification, reply_headless_ext_method};
use prompt_ack::{abort_unacknowledged_prompt, headless_ack_signal};
use signals::HeadlessSignals;
mod cli;
pub use cli::{HeadlessPrompt, OutputFormat, parse_json_schema, parse_permission_rules_lenient};
pub(crate) use cli::{ResolvedAgent, resolve_agent_arg};
use cli::{apply_agent_flag, parse_cli_agents, parse_comma_list, parse_permission_rules_strict};
#[derive(Debug, Clone)]
pub struct HeadlessOptions {
    pub session_id: Option<String>,
    pub resume: Option<String>,
    /// Resume was pinned pre-sandbox; materialization must not re-run title selection.
    pub resume_title_pinned: bool,
    pub cwd: Option<PathBuf>,
    pub yolo: bool,
    pub trust: bool,
    pub output_format: OutputFormat,
    /// Emit `stream_event` deltas for `streaming-messages-json`.
    pub include_partial_messages: bool,
    pub json_schema: Option<serde_json::Value>,
    pub model: Option<String>,
    pub rules: Option<String>,
    pub system_prompt_override: Option<String>,
    pub continue_last_session: bool,
    /// Fork on resume/continue (`--fork-session`).
    pub fork_session: bool,
    /// `-w`; `Some("")` is a bare, unlabeled `-w`.
    pub worktree: Option<String>,
    /// `--worktree-ref`; set means a clean checkout of that ref, unset overlays the dirty tree.
    pub worktree_ref: Option<String>,
    pub restore_code: bool,
    pub agent: Option<String>,
    pub agents_json: Option<String>,
    pub cli_tools: Option<String>,
    pub cli_disallowed_tools: Option<String>,
    pub disable_web_search: bool,
    pub allow_rules: Vec<String>,
    pub deny_rules: Vec<String>,
    pub max_turns: Option<u32>,
    pub permission_mode_flag: Option<String>,
    /// Effort token (`--reasoning-effort` / `--effort`); a menu id or canonical level after models load.
    pub reasoning_effort: Option<String>,
    /// Wait for background tasks to report `task_completed` before exiting (default true).
    pub wait_for_background: bool,
    /// Max time to wait for background work to finish after the first turn ends.
    pub background_wait_timeout: Duration,
    /// After the prompt (or instead of one when resuming), run `aster/memory/flush`.
    pub memory_flush: bool,
    /// CLI `--experimental-memory` / `--no-memory` override for the headless agent.
    pub memory_enabled_override: Option<bool>,
}
struct HeadlessEmitter {
    format: OutputFormat,
    parse_structured_output: bool,
    text_buffer: String,
    thought_buffer: String,
    /// Schema-validated output read from the prompt-response `_meta`.
    structured_output: Option<Result<serde_json::Value, String>>,
    usage: Option<serde_json::Value>,
    persistence: Option<HeadlessPersistence>,
    /// Reducer for the streaming formats; `None` for `plain`/`json`.
    reducer: Option<Box<dyn Reducer>>,
    /// Set when the prompt is sent; `result.duration_ms` on the terminal line is measured from it.
    prompt_started: Option<Instant>,
    output: Option<tokio::sync::mpsc::Sender<Vec<u8>>>,
    pending_output: Vec<u8>,
    /// Latched once stdout is unwritable so later writes are dropped instead of panicking.
    output_closed: bool,
    /// First hard stdout IO error (not a broken pipe), surfaced so the process exits non-zero.
    write_error: Option<std::io::Error>,
}
impl HeadlessEmitter {
    fn new(format: OutputFormat, parse_structured_output: bool) -> Self {
        Self {
            format,
            parse_structured_output,
            text_buffer: String::new(),
            thought_buffer: String::new(),
            structured_output: None,
            usage: None,
            persistence: None,
            reducer: reducer_for(format),
            prompt_started: None,
            output: None,
            pending_output: Vec::new(),
            output_closed: false,
            write_error: None,
        }
    }
    fn write_out(&mut self, bytes: &[u8]) {
        if !self.output_closed {
            self.pending_output.extend_from_slice(bytes);
        }
    }

    async fn flush_output(&mut self) {
        if !self.pending_output.is_empty()
            && let Some(output) = &self.output
        {
            let _ = output.send(std::mem::take(&mut self.pending_output)).await;
        }
    }

    /// Fold a write result into the latches: broken pipe is a clean stop, any other error is surfaced.
    fn record_write_result(&mut self, result: std::io::Result<()>) -> std::io::Result<()> {
        let Err(e) = result else {
            return Ok(());
        };
        self.output_closed = true;
        if e.kind() == std::io::ErrorKind::BrokenPipe {
            tracing::debug!("headless: stdout closed (broken pipe); halting output");
            return Ok(());
        }
        tracing::error!(error = %e, "headless: stdout write failed; halting output");
        if self.write_error.is_none() {
            self.write_error = Some(std::io::Error::new(e.kind(), e.to_string()));
        }
        Err(e)
    }
    /// Take the latched hard stdout error, if any.
    fn take_output_error(&mut self) -> Option<std::io::Error> {
        self.write_error.take()
    }
    /// Emit one compact NDJSON wire line plus newline.
    fn emit_line(&mut self, line: &serde_json::Value) {
        let mut buf = line.to_string();
        buf.push('\n');
        self.write_out(buf.as_bytes());
    }
    /// Mark the wall-clock start of the run for `result.duration_ms`.
    fn mark_prompt_started(&mut self) {
        self.prompt_started = Some(Instant::now());
    }
    fn duration_ms(&self) -> u64 {
        self.prompt_started
            .map_or(0, |t| t.elapsed().as_millis() as u64)
    }
    /// Emit the reducer preamble once the session context is known.
    fn begin_session(&mut self, ctx: SessionContext) {
        let Some(reducer) = self.reducer.as_mut() else {
            return;
        };
        let lines = reducer.begin(ctx);
        self.emit_lines(lines);
    }
    /// Emit a batch of NDJSON wire lines produced by the reducer.
    fn emit_lines(&mut self, lines: Vec<serde_json::Value>) {
        for line in lines {
            self.emit_line(&line);
        }
    }
    /// Render an `aster/*` lifecycle notification for the active format.
    fn on_lifecycle(&mut self, event: Lifecycle) {
        match self.format {
            OutputFormat::Plain => eprint_line(&event.plain_message()),
            OutputFormat::Json => {}
            OutputFormat::StreamingJson | OutputFormat::StreamingMessagesJson => {
                self.reduce_and_emit(StreamEvent::Lifecycle(event));
            }
        }
    }
    /// Fold one event through the reducer and emit its lines; a no-op for `plain`/`json`.
    fn reduce_and_emit(&mut self, event: StreamEvent) {
        let Some(reducer) = self.reducer.as_mut() else {
            return;
        };
        let lines = reducer.reduce(event);
        self.emit_lines(lines);
    }
    /// Schema output for a terminal line: `Ok`, `Err`, or `None` when not requested.
    fn resolved_structured_output(&self) -> Option<Result<serde_json::Value, String>> {
        if !self.parse_structured_output {
            return None;
        }
        Some(
            self.structured_output
                .clone()
                .unwrap_or_else(|| Err("model did not produce structured output".to_string())),
        )
    }
    /// Read structured output (or its error) from the prompt-response `_meta`.
    fn set_structured_output_from_meta(&mut self, meta: Option<&acp::Meta>) {
        if !self.parse_structured_output {
            return;
        }
        let Some(meta) = meta else { return };
        if let Some(err) = meta.get("structuredOutputError").and_then(|v| v.as_str()) {
            self.structured_output = Some(Err(err.to_string()));
        } else if let Some(value) = meta.get("structuredOutput") {
            self.structured_output = Some(Ok(value.clone()));
        }
    }
    fn set_usage_from_meta(&mut self, meta: Option<&acp::Meta>) {
        let Some(meta) = meta else { return };
        self.usage = meta.get("usage").cloned();
    }
    fn on_text_chunk(&mut self, text: &str) {
        match self.format {
            OutputFormat::Plain => {
                self.write_out(text.as_bytes());
            }
            OutputFormat::Json => {
                self.text_buffer.push_str(text);
            }
            OutputFormat::StreamingMessagesJson => {
                self.text_buffer.push_str(text);
                self.reduce_and_emit(StreamEvent::AgentMessage(text.to_string()));
            }
            OutputFormat::StreamingJson => {
                self.reduce_and_emit(StreamEvent::AgentMessage(text.to_string()));
            }
        }
    }
    fn on_thought_chunk(&mut self, text: &str) {
        match self.format {
            OutputFormat::Plain => {}
            OutputFormat::Json => {
                self.thought_buffer.push_str(text);
            }
            OutputFormat::StreamingJson | OutputFormat::StreamingMessagesJson => {
                self.reduce_and_emit(StreamEvent::AgentThought(text.to_string()));
            }
        }
    }
    fn attach_structured_output(&self, target: &mut serde_json::Value) {
        if !self.parse_structured_output {
            return;
        }
        let result = self
            .structured_output
            .clone()
            .unwrap_or_else(|| Err("model did not produce structured output".to_string()));
        crate::headless::reducer::attach_structured_output(target, Some(result));
    }
    /// Final object for `--output-format json`, including spend fields when present.
    fn build_json_result(
        &self,
        stop_reason: &str,
        session_id: &str,
        request_id: &str,
    ) -> serde_json::Value {
        let mut result = serde_json::json!({
            "text": self.text_buffer,
            "stopReason": stop_reason,
            "sessionId": session_id,
            "requestId": request_id
        });
        if !self.thought_buffer.is_empty()
            && let Some(obj) = result.as_object_mut()
        {
            obj.insert(
                "thought".into(),
                serde_json::Value::String(self.thought_buffer.clone()),
            );
        }
        if let Some(usage) = &self.usage {
            attach_result_usage(&mut result, usage);
        }
        self.attach_structured_output(&mut result);
        let (outcome, reason) =
            terminal_classification(stop_reason, &self.resolved_structured_output());
        attach_terminal_fields(&mut result, outcome, reason, None);
        result
    }
    fn on_end(&mut self, stop_reason: &str, session_id: &str, request_id: &str) {
        match self.format {
            OutputFormat::Plain => {
                self.write_out(b"\n");
            }
            OutputFormat::Json => {
                let result = self.build_json_result(stop_reason, session_id, request_id);
                let mut rendered =
                    serde_json::to_string_pretty(&result).unwrap_or_else(|_| result.to_string());
                rendered.push('\n');
                self.write_out(rendered.as_bytes());
            }
            OutputFormat::StreamingJson | OutputFormat::StreamingMessagesJson => {
                let usage = self.usage.clone();
                let structured_output = self.resolved_structured_output();
                let result_text = self.text_buffer.clone();
                let duration_ms = self.duration_ms();
                let lines = self.reducer.as_mut().map(|reducer| {
                    let end = TurnEnd {
                        stop_reason,
                        session_id,
                        request_id,
                        usage: usage.as_ref(),
                        structured_output: structured_output.clone(),
                        result_text: result_text.as_str(),
                        duration_ms,
                    };
                    reducer.finish(&end)
                });
                if let Some(mut lines) = lines {
                    let (outcome, reason) =
                        terminal_classification(stop_reason, &structured_output);
                    for line in &mut lines {
                        attach_terminal_fields(line, outcome, reason, None);
                    }
                    self.emit_lines(lines);
                }
            }
        }
    }
    /// Emit the max turns marker for the active format.
    fn on_max_turns(&mut self) {
        match self.format {
            OutputFormat::Plain => eprint_line("Max turns reached"),
            OutputFormat::Json => {}
            OutputFormat::StreamingJson | OutputFormat::StreamingMessagesJson => {
                let lines = self.reducer.as_mut().map(|reducer| reducer.max_turns());
                if let Some(lines) = lines {
                    self.emit_lines(lines);
                }
            }
        }
    }
    /// Emit the terminal error; `stop_reason_override` stamps a Messages stop reason (e.g. `max_tokens`).
    fn on_error(&mut self, message: &str, stop_reason_override: Option<&str>) {
        self.on_classified_error(message, stop_reason_override, None);
    }

    fn on_classified_error(
        &mut self,
        message: &str,
        stop_reason_override: Option<&str>,
        classification: Option<serde_json::Value>,
    ) {
        let reason = classification
            .as_ref()
            .and_then(|error| error.get("httpStatus"))
            .and_then(serde_json::Value::as_u64)
            .map_or("execution_failed", |_| "provider_rejected");
        match self.format {
            OutputFormat::Plain => eprint_line(message),
            OutputFormat::Json => {
                let mut err = serde_json::json!({"type":"error","message": message});
                if let Some(usage) = &self.usage {
                    attach_result_usage(&mut err, usage);
                }
                attach_terminal_fields(&mut err, "failed", reason, classification.as_ref());
                self.emit_line(&err);
            }
            OutputFormat::StreamingJson | OutputFormat::StreamingMessagesJson => {
                let usage = self.usage.clone();
                let duration_ms = self.duration_ms();
                let lines = self.reducer.as_mut().map(|reducer| {
                    reducer.error(message, usage.as_ref(), duration_ms, stop_reason_override)
                });
                if let Some(mut lines) = lines {
                    for line in &mut lines {
                        attach_terminal_fields(line, "failed", reason, classification.as_ref());
                    }
                    self.emit_lines(lines);
                }
            }
        }
    }
}
pub(crate) fn attach_result_usage(result: &mut serde_json::Value, usage: &serde_json::Value) {
    aster_shell::extensions::notification::attach_result_usage_fail_closed(result, usage);
}

fn terminal_classification(
    stop_reason: &str,
    structured_output: &Option<Result<serde_json::Value, String>>,
) -> (&'static str, &'static str) {
    match stop_reason {
        "cancelled" => ("cancelled", "cancelled"),
        "max_turns_reached" => ("failed", "max_turns_reached"),
        "max_tokens" | "max_turn_requests" => ("failed", "max_tokens"),
        "refusal" => ("failed", "model_refusal"),
        _ if matches!(structured_output, Some(Err(_))) => ("failed", "structured_output_failed"),
        _ => ("completed", "completed"),
    }
}

fn attach_terminal_fields(
    line: &mut serde_json::Value,
    outcome: &str,
    reason: &str,
    classification: Option<&serde_json::Value>,
) {
    let Some(object) = line.as_object_mut() else {
        return;
    };
    if object
        .get("type")
        .and_then(serde_json::Value::as_str)
        .is_some_and(|kind| !matches!(kind, "end" | "result" | "error"))
    {
        return;
    }
    object.insert("outcome".into(), outcome.into());
    object.insert("terminalReason".into(), reason.into());
    if let Some(classification) = classification {
        object.insert("error".into(), classification.clone());
    }
}

fn prompt_failure(
    stop_reason: &str,
    max_turns: bool,
    structured_output: &Option<Result<serde_json::Value, String>>,
) -> Option<&'static str> {
    if max_turns {
        Some("max turns reached")
    } else if matches!(structured_output, Some(Err(_))) {
        Some("structured output validation failed")
    } else {
        match stop_reason {
            "end_turn" => None,
            "cancelled" => Some("cancelled"),
            "refusal" => Some("model refused to continue"),
            "max_tokens" | "max_turn_requests" => Some("maximum token limit reached"),
            _ => Some("model turn did not complete successfully"),
        }
    }
}

/// Snake_case wire token for an ACP stop reason.
fn stop_reason_wire(reason: acp::StopReason) -> String {
    match reason {
        acp::StopReason::EndTurn => "end_turn",
        acp::StopReason::MaxTokens => "max_tokens",
        acp::StopReason::MaxTurnRequests => "max_turn_requests",
        acp::StopReason::Refusal => "refusal",
        acp::StopReason::Cancelled => "cancelled",
        other => {
            tracing::warn!(
                stop_reason = ?other,
                "headless: unknown ACP StopReason; defaulting wire token to end_turn"
            );
            "end_turn"
        }
    }
    .to_string()
}
fn auto_respond_to_permissions(
    args: &acp::RequestPermissionRequest,
    option_kinds: &[acp::PermissionOptionKind],
) -> Option<acp::RequestPermissionResponse> {
    for &option_kind in option_kinds {
        for option in &args.options {
            if option.kind == option_kind {
                return Some(acp::RequestPermissionResponse::new(
                    acp::RequestPermissionOutcome::Selected(acp::SelectedPermissionOutcome::new(
                        option.option_id.clone(),
                    )),
                ));
            }
        }
    }
    None
}
/// "Not signed in" error message, tailored to the session type.
fn auth_required_message(interactive: bool) -> String {
    if interactive {
        "Not signed in. Run `aster login` to authenticate \
         (or `aster login --device-code` if no browser is available)."
            .to_string()
    } else {
        "Not signed in. To authenticate without a browser, run:\n  \
         aster login --device-code\n\n\
         Alternatively, set the ASTER_API_KEY environment variable \
         or run `aster login` on a machine with a browser."
            .to_string()
    }
}
/// The same sidecar presence check the interactive pager uses.
async fn spawn_agent(
    agent_config: AgentConfig,
    cancel: &CancellationToken,
    memory_config: Option<aster_shell::config::MemoryConfig>,
    options: &HeadlessOptions,
) -> Result<SpawnedAgent> {
    let _ = memory_config;
    let model = options
        .model
        .clone()
        .or_else(|| agent_config.default_model_override.clone())
        .or_else(|| agent_config.models.default.clone());
    crate::acp::aster_spawn::spawn_required_sidecar(
        &agent_config,
        cancel,
        options.cwd.as_deref(),
        model.as_deref(),
    )
    .await
}
/// Match the TUI's local-config policy for empty methods; otherwise authenticate
/// via the advertised method without starting interactive login.
/// Returns whether the selected method is API-key auth.
async fn authenticate(
    acp_tx: &AcpAgentTx,
    auths: &[acp::AuthMethod],
    default_auth_method_id: Option<&acp::AuthMethodId>,
    is_grok_shell: bool,
) -> anyhow::Result<bool> {
    if auths.is_empty() && !crate::acp::empty_auth_methods_needs_login(is_grok_shell) {
        return Ok(false);
    }
    let method_id = crate::acp::select_eager_auth_method(auths, default_auth_method_id)
        .ok_or_else(|| {
            use std::io::IsTerminal;
            let interactive = std::io::stdin().is_terminal()
                && !aster_shell::util::clipboard::is_remote_session();
            anyhow::anyhow!("{}", auth_required_message(interactive))
        })?;
    let kind = AuthMethodKind::from_id(&method_id);
    if kind.needs_interactive_login() {
        use std::io::IsTerminal;
        let interactive =
            std::io::stdin().is_terminal() && !aster_shell::util::clipboard::is_remote_session();
        anyhow::bail!("{}", auth_required_message(interactive));
    }
    let is_api_key_auth = kind.is_api_key();
    let _resp: acp::AuthenticateResponse = acp_send_bounded(
        acp::AuthenticateRequest::new(method_id)
            .meta(serde_json::json!({"headless": true}).as_object().cloned()),
        acp_tx,
        "ACP authenticate",
    )
    .await?;
    Ok(is_api_key_auth)
}
fn build_headless_init_request(
    rules: Option<&str>,
    system_prompt_override: Option<&str>,
    allow: &[String],
    deny: &[String],
) -> acp::InitializeRequest {
    let mut meta = serde_json::json!({
        "clientType": HEADLESS_CLIENT_TYPE,
        "clientVersion": PAGER_CLIENT_VERSION,
    });
    if let Some(obj) = meta.as_object_mut() {
        if let Some(rules) = rules {
            obj.insert("rules".into(), serde_json::json!(rules));
        }
        if let Some(system_prompt_override) = system_prompt_override {
            obj.insert(
                "systemPromptOverride".into(),
                serde_json::json!(system_prompt_override),
            );
        }
        if let Some(rules) = crate::acp::cli_permission_rules_meta(allow, deny) {
            obj.insert("permissionRules".into(), rules);
        }
        obj.insert(
            "startupHints".into(),
            serde_json::json!({
                "nonInteractive": true,
            }),
        );
    }
    acp::InitializeRequest::new(acp::ProtocolVersion::V1)
        .client_capabilities(
            acp::ClientCapabilities::new()
                .fs(acp::FileSystemCapabilities::new())
                .terminal(false),
        )
        .meta(meta.as_object().cloned())
}
#[derive(Debug)]
struct OpenedSession {
    session_id: acp::SessionId,
    models: ModelState,
    /// Directory the session is anchored to (launch cwd, resume `original_cwd`, or fork `write_cwd`).
    cwd: PathBuf,
}
async fn open_session(
    acp_tx: &AcpAgentTx,
    cwd: &Path,
    session_id_flag: Option<&str>,
    restore_code: Option<bool>,
) -> anyhow::Result<OpenedSession> {
    let mcp_servers =
        cli_config::load_mcp_servers(cwd, &aster_tools::types::compat::CompatConfig::default());
    if let Some(sid) = session_id_flag {
        let resp: acp::LoadSessionResponse = acp_send_bounded(
            acp::LoadSessionRequest::new(acp::SessionId::new(sid.to_string()), cwd.to_path_buf())
                .mcp_servers(mcp_servers.clone())
                .meta({
                    let mut m = acp::Meta::new();
                    m.insert("noReplay".into(), serde_json::Value::Bool(true));
                    if let Some(rc) = restore_code {
                        m.insert("aster/restore_code".into(), serde_json::Value::Bool(rc));
                    }
                    Some(m)
                }),
            acp_tx,
            "session/load",
        )
        .await?;
        return Ok(OpenedSession {
            session_id: acp::SessionId::new(sid.to_string()),
            models: ModelState::from(resp.models),
            cwd: cwd.to_path_buf(),
        });
    }
    let mut meta = serde_json::json!({ "sessionKind": "headless" })
        .as_object()
        .cloned();
    crate::app::session_startup::stamp_phase_traceparent(&mut meta);
    let new_resp: acp::NewSessionResponse = acp_send_bounded(
        acp::NewSessionRequest::new(cwd.to_path_buf())
            .mcp_servers(mcp_servers)
            .meta(meta),
        acp_tx,
        "session/new",
    )
    .await?;
    Ok(OpenedSession {
        session_id: new_resp.session_id,
        models: ModelState::from(new_resp.models),
        cwd: cwd.to_path_buf(),
    })
}
async fn open_session_with_id(
    acp_tx: &AcpAgentTx,
    cwd: &Path,
    session_id: &str,
) -> anyhow::Result<OpenedSession> {
    let cwd_str = cwd.to_string_lossy();
    crate::app::session_startup::ensure_session_id_available(session_id, &cwd_str)?;
    let mcp_servers =
        cli_config::load_mcp_servers(cwd, &aster_tools::types::compat::CompatConfig::default());
    let mut meta = serde_json::json!({ "sessionId": session_id, "sessionKind": "headless" })
        .as_object()
        .cloned();
    crate::app::session_startup::stamp_phase_traceparent(&mut meta);
    let new_resp: acp::NewSessionResponse = acp_send_bounded(
        acp::NewSessionRequest::new(cwd.to_path_buf())
            .mcp_servers(mcp_servers)
            .meta(meta),
        acp_tx,
        "session/new",
    )
    .await?;
    anyhow::ensure!(
        new_resp.session_id.0.as_ref() == session_id,
        "agent ignored requested --session-id '{session_id}' and returned '{}'",
        new_resp.session_id.0
    );
    Ok(OpenedSession {
        session_id: new_resp.session_id,
        models: ModelState::from(new_resp.models),
        cwd: cwd.to_path_buf(),
    })
}
async fn fork_then_open(
    acp_tx: &AcpAgentTx,
    launch_cwd: &Path,
    parent_id: &str,
    parent_cwd: Option<&Path>,
    new_id: Option<&str>,
    restore_code: Option<bool>,
    is_aster: bool,
) -> anyhow::Result<OpenedSession> {
    use crate::app::session_startup::{
        effective_fork_new_cwd, ensure_session_id_available, fork_response_error,
        fork_response_new_session_id, fork_session_params, parent_session_is_worktree,
    };
    let launch_cwd_str = launch_cwd.to_string_lossy().into_owned();
    let new_cwd_str = effective_fork_new_cwd(&launch_cwd_str, parent_cwd);
    let write_cwd = PathBuf::from(&new_cwd_str);
    if is_aster {
        open_session(acp_tx, &write_cwd, Some(parent_id), restore_code).await?;
        let child =
            crate::acp::prefix_fork::fork(acp_tx, parent_id, &write_cwd, new_id, None).await?;
        return open_session(acp_tx, &write_cwd, Some(&child), restore_code)
            .await
            .map_err(|error| {
                anyhow::anyhow!("fork succeeded as {child} but load failed: {error}")
            });
    }
    if let Some(nid) = new_id {
        ensure_session_id_available(nid, &new_cwd_str)?;
    }
    let parent_is_worktree = parent_session_is_worktree(parent_id, &write_cwd);
    let mut payload = fork_session_params(parent_id, &write_cwd, new_id, parent_is_worktree);
    if let Some(obj) = payload.as_object_mut() {
        obj.insert(
            "sessionKind".into(),
            serde_json::Value::String("headless".into()),
        );
    }
    let fork_params = serde_json::value::to_raw_value(&payload)
        .map_err(|e| anyhow::anyhow!("serialize fork params: {e}"))?;
    let req = acp::ExtRequest::new("aster/session/fork", fork_params.into());
    let resp = acp_send_bounded(req, acp_tx, "session/fork").await?;
    if let Some(err) = fork_response_error(resp.0.get()) {
        anyhow::bail!("fork failed: {err}");
    }
    let child = fork_response_new_session_id(resp.0.get())
        .ok_or_else(|| anyhow::anyhow!("fork response missing newSessionId"))?;
    match open_session(acp_tx, &write_cwd, Some(&child), restore_code).await {
        Ok(opened) => Ok(opened),
        Err(e) => Err(anyhow::anyhow!(
            "fork succeeded as {child} but load failed: {e}"
        )),
    }
}
/// Mirrors `Effect::CreateWorktreeSession`. A `-s` UUID also names the worktree, and
/// `open_session_with_id` checks its availability under the worktree cwd, which is why
/// `materialize_startup_for_cwd` skipped that check when `has_worktree` is set.
async fn open_session_in_new_worktree(
    acp_tx: &AcpAgentTx,
    cwd: &Path,
    spec: &WorktreeSpec,
    session_id: Option<&str>,
) -> anyhow::Result<OpenedSession> {
    let created = create_worktree(acp_tx, cwd, spec, &new_worktree_id(session_id))
        .await
        .map_err(|e| anyhow::anyhow!("{e}"))?;
    tracing::info!(
        worktree = %created.worktree_root.display(),
        session_cwd = %created.session_cwd.display(),
        copy_mode = ?spec.copy_mode(),
        "headless: worktree created"
    );
    let opened = match session_id {
        Some(sid) => open_session_with_id(acp_tx, &created.session_cwd, sid).await,
        None => open_session(acp_tx, &created.session_cwd, None, None).await,
    };
    opened.map_err(|e| {
        anyhow::anyhow!(
            "{}",
            note_orphaned_worktree(&e.to_string(), &created.worktree_root)
        )
    })
}
/// Mirrors the `load_session_id` branch of `Effect::CreateWorktreeSession`: the agent creates the
/// worktree and restores into it, then the session is loaded at the cwd it reports.
async fn resume_session_in_new_worktree(
    acp_tx: &AcpAgentTx,
    cwd: &Path,
    spec: &WorktreeSpec,
    session_id: &str,
    restore_code: Option<bool>,
    local_miss: bool,
) -> anyhow::Result<OpenedSession> {
    let resumed = resume_session_into_worktree(
        acp_tx,
        cwd,
        spec,
        session_id,
        restore_code,
        local_miss.then_some(session_id),
    )
    .await
    .map_err(|e| anyhow::anyhow!("{e}"))?;
    tracing::info!(
        session_id = %resumed.session_id,
        worktree = %resumed.worktree_root.display(),
        session_cwd = %resumed.session_cwd.display(),
        code_restored = resumed.code_restored,
        "headless: session resumed into worktree"
    );
    open_session(
        acp_tx,
        &resumed.session_cwd,
        Some(&resumed.session_id),
        None,
    )
    .await
    .map_err(|e| {
        anyhow::anyhow!(
            "{}",
            note_orphaned_worktree(&e.to_string(), &resumed.worktree_root)
        )
    })
}
/// Apply `-m` / effort after session open.
/// Effort is soft-ignored on a non-supporting model (still applying `-m`) but hard-fails on a genuinely unknown token.
async fn apply_headless_model_and_effort(
    acp_tx: &AcpAgentTx,
    session_id: &acp::SessionId,
    models: &ModelState,
    model_name: Option<&str>,
    effort_token: Option<&str>,
) -> anyhow::Result<()> {
    if model_name.is_none() && effort_token.is_none() {
        return Ok(());
    }
    let model_id = if let Some(name) = model_name {
        models
            .resolve_by_name_or_id(name)
            .unwrap_or_else(|| acp::ModelId::new(name))
    } else {
        match models.current.clone() {
            Some(id) => id,
            None if effort_token
                .is_some_and(|token| parse_canonical_effort_token(token).is_some()) =>
            {
                return Ok(());
            }
            None => {
                anyhow::bail!("--effort/--reasoning-effort: no active model to apply effort to");
            }
        }
    };
    let effort = match effort_token {
        None | Some("default") => None,
        Some(token) => Some(
            models
                .resolve_cli_effort_for_model(&model_id, token)
                .map_err(|error| {
                    anyhow::anyhow!("--effort/--reasoning-effort: {}", error.message())
                })?,
        ),
    };
    let reset = effort_token == Some("default");
    if model_name.is_none() && effort.is_none() && !reset {
        return Ok(());
    }
    let meta = effort
        .map(|effort| {
            [(
                REASONING_EFFORT_META_KEY.to_string(),
                reasoning_effort_meta_value(effort),
            )]
            .into_iter()
            .collect()
        })
        .or_else(|| {
            reset.then(|| {
                [(
                    REASONING_EFFORT_META_KEY.to_string(),
                    serde_json::json!("default"),
                )]
                .into_iter()
                .collect()
            })
        });
    acp_send_bounded(
        acp::SetSessionModelRequest::new(session_id.clone(), model_id.clone()).meta(meta),
        acp_tx,
        "session/set_model",
    )
    .await
    .map_err(|e| {
        if let Some(name) = model_name {
            anyhow::anyhow!(
                "Couldn't set model '{}': {}. Run 'aster models' to see available models.",
                name,
                e
            )
        } else {
            anyhow::anyhow!("Couldn't apply reasoning effort: {e}")
        }
    })?;
    tracing::debug!(
        model_id = %model_id.0,
        effort = ?effort,
        "headless: model/effort set"
    );
    Ok(())
}
/// Startup-materialization context for headless (`-p`) runs; never chat mode.
fn headless_materialize_ctx(
    resume_title_pinned: bool,
    restore_code: bool,
    has_worktree: bool,
) -> crate::app::session_startup::MaterializeCtx {
    crate::app::session_startup::MaterializeCtx {
        has_worktree,
        allow_remote_restore:
            crate::app::session_startup::MaterializeCtx::default_allow_remote_restore(),
        chat_mode: false,
        title_resolution: if resume_title_pinned {
            crate::app::session_startup::TitleResolution::PinnedPreSandbox
        } else {
            crate::app::session_startup::TitleResolution::Allowed
        },
        restore_code,
        recent_session_selection: crate::app::session_startup::RecentSessionSelection::Any,
        restore_progress_on_stdout: false,
    }
}
/// Run a headless single-turn prompt: spawn the agent, drive the ACP lifecycle, stream to stdout.
pub async fn run_single_turn(
    prompt: Option<HeadlessPrompt>,
    verbatim: bool,
    options: HeadlessOptions,
) -> Result<()> {
    let signals = HeadlessSignals::install().await?;
    let mut emitter = HeadlessEmitter::new(options.output_format, options.json_schema.is_some());
    // The turn can abandon a blocked pipe without joining a thread that
    // is still in an OS write. No runtime worker owns the blocking write.
    let mut stdout = headless_stdout()?;
    let (output, mut frames) = tokio::sync::mpsc::channel::<Vec<u8>>(8);
    let (result_tx, result_rx) = tokio::sync::oneshot::channel();
    std::thread::Builder::new()
        .name("aster-headless-stdout".into())
        .spawn(move || {
            let result = (|| -> std::io::Result<()> {
                while let Some(frame) = frames.blocking_recv() {
                    stdout.write_all(&frame)?;
                    stdout.flush()?;
                }
                Ok(())
            })();
            let _ = result_tx.send(result);
        })?;
    emitter.output = Some(output);
    let run = run_single_turn_inner(prompt, verbatim, options, &signals, &mut emitter).await;
    emitter.flush_output().await;
    emitter.output.take();
    let written = result_rx.await.map_err(std::io::Error::other)?;
    let _ = emitter.record_write_result(written);
    if let Some(error) = emitter.take_output_error() {
        return Err(anyhow::Error::new(error).context("headless: stdout write failed"));
    }
    run
}

fn headless_stdout() -> std::io::Result<Box<dyn std::io::Write + Send>> {
    use std::io::IsTerminal as _;
    #[cfg(unix)]
    use std::os::fd::AsFd as _;
    #[cfg(windows)]
    use std::os::windows::io::AsHandle as _;

    let stdout = std::io::stdout();
    if stdout.is_terminal() {
        return Ok(Box::new(stdout));
    }
    // A blocked pipe must never hold Rust's stdout lock during process exit.
    #[cfg(unix)]
    let handle = stdout.as_fd().try_clone_to_owned()?;
    #[cfg(windows)]
    let handle = stdout.as_handle().try_clone_to_owned()?;
    Ok(Box::new(std::fs::File::from(handle)))
}

async fn run_single_turn_inner(
    prompt: Option<HeadlessPrompt>,
    verbatim: bool,
    options: HeadlessOptions,
    signals: &HeadlessSignals,
    emitter: &mut HeadlessEmitter,
) -> Result<()> {
    aster_shell::http::set_process_client_mode_headless();
    let cwd = match options.cwd {
        None => std::env::current_dir()?,
        Some(ref p) => dunce::canonicalize(p)?,
    };
    if options.include_partial_messages
        && options.output_format != OutputFormat::StreamingMessagesJson
    {
        eprint_line(
            "warning: --include-partial-messages only affects --output-format streaming-messages-json; ignoring it",
        );
    }
    let t_spawn = Instant::now();
    let raw_config = aster_shell::config::load_effective_config()
        .map_err(|e| anyhow::anyhow!("Failed to load config: {e}"))?;
    let mut agent_config = AgentConfig::new_from_toml_cfg(&raw_config)
        .map_err(|e| anyhow::anyhow!("Failed to create agent config: {e}"))?;
    if let Some(ref token) = options.reasoning_effort
        && let Some(effort) = parse_canonical_effort_token(token)
    {
        agent_config.reasoning_effort_override = Some(effort);
    }
    if let Some(ref model) = options.model {
        agent_config.default_model_override = Some(model.clone());
    }
    agent_config.resolve_runtime_fields(&aster_shell::agent::config::RuntimeResolutionContext {
        raw_config: &raw_config,
        remote_settings: None,
        is_headless: true,
        cli_subagents: None,
        cli_web_search_model: None,
        cli_session_summary_model: None,
        memory_enabled_override: options.memory_enabled_override,
        disable_web_search: options.disable_web_search,
        todo_gate: false,
        laziness_debug_log: None,
        storage_mode: None,
    });
    agent_config.mode = aster_shell::agent::config::AgentMode::Headless;
    agent_config.default_yolo_mode = options.yolo;
    agent_config.default_auto_mode = aster_shell::util::config::effective_auto_for_launch(
        options.yolo,
        options.permission_mode_flag.as_deref(),
        None,
        aster_shell::util::config::PermissionMode::Ask,
    );
    let permission_posture = crate::app::effects::SessionFlags {
        plan_mode: options.permission_mode_flag.as_deref() == Some("plan"),
        yolo_mode: options.yolo,
        auto_mode: agent_config.default_auto_mode,
        ..Default::default()
    }
    .effective_permission_posture();
    apply_agent_flag(&options.agent, &mut agent_config);
    if let Some(ref json) = options.agents_json {
        agent_config.cli_agents = parse_cli_agents(json)?;
    }
    agent_config.cli_agent_overrides = aster_shell::agent::config::CliAgentOverrides {
        tools: parse_comma_list(options.cli_tools.as_deref()),
        disallowed_tools: parse_comma_list(options.cli_disallowed_tools.as_deref()),
        permission_rules: parse_permission_rules_strict(&options.allow_rules, &options.deny_rules)?,
        max_turns: options.max_turns,
        permission_mode: options
            .permission_mode_flag
            .as_deref()
            .map(|s| {
                serde_json::from_value(serde_json::Value::String(s.to_string()))
                    .map_err(|e| anyhow::anyhow!("--permission-mode: invalid value: {e}"))
            })
            .transpose()?,
    };
    if options.trust {
        use aster_workspace::folder_trust::{grant_folder_trust, report_cli_trust_grant};
        report_cli_trust_grant(&grant_folder_trust(&cwd));
    }
    let cancel = CancellationToken::new();
    let memory_config = agent_config.memory_config.clone();
    let mut pending_startup = Some(PendingStartup::new());
    let timer = aster_telemetry::startup::begin(crate::acp::Owner::Client);
    let mut report_startup_failure = |timer: &crate::acp::StartupTimer| {
        timer.emit_telemetry(
            crate::acp::AgentKind::Embedded,
            crate::acp::StartupOutcome::Error,
            None,
            false,
        );
        PendingStartup::finish_held(&mut pending_startup, crate::acp::StartupOutcome::Error);
    };
    let spawned = match spawn_agent(agent_config, &cancel, memory_config, &options).await {
        Ok(s) => s,
        Err(e) => {
            report_startup_failure(&timer);
            let msg = format!("Couldn't start session: {e}");
            emitter.on_error(&msg, None);
            anyhow::bail!("{msg}");
        }
    };
    let agent_guard = AgentShutdownGuard::new(cancel.clone(), Some(spawned.thread_handle));
    let (acp_tx, mut acp_rx) = (spawned.channel.tx, spawned.channel.rx);
    crate::unified_log::init(acp_tx.clone());
    crate::unified_log::info(
        "pager started",
        None,
        Some(serde_json::json!({"mode": "headless"})),
    );
    crate::unified_log::flush();
    let init_req = build_headless_init_request(
        options.rules.as_deref(),
        options.system_prompt_override.as_deref(),
        &options.allow_rules,
        &options.deny_rules,
    );
    aster_telemetry::startup::enter(crate::acp::StartupPhase::AcpInitialize);
    let init_resp: acp::InitializeResponse =
        match acp_send_bounded(init_req, &acp_tx, "ACP initialize").await {
            Ok(r) => r,
            Err(e) => {
                report_startup_failure(&timer);
                let msg = format!("Couldn't initialize: {e}");
                emitter.on_error(&msg, None);
                anyhow::bail!("{msg}");
            }
        };
    tracing::debug!(
        elapsed_ms = t_spawn.elapsed().as_millis() as u64,
        "headless: spawn + initialize complete"
    );
    let t_auth = Instant::now();
    aster_telemetry::startup::enter(crate::acp::StartupPhase::EagerAuth);
    let default_auth_method_id = crate::acp::parse_default_auth_method_id(init_resp.meta.as_ref());
    let is_grok_shell = init_resp
        .meta
        .as_ref()
        .and_then(|meta| meta.get("grokShell"))
        .and_then(serde_json::Value::as_bool)
        .unwrap_or(false);
    let is_aster = init_resp
        .meta
        .as_ref()
        .and_then(|meta| meta.get("asterCode"))
        .and_then(serde_json::Value::as_bool)
        .unwrap_or(false);
    let is_api_key_auth = match authenticate(
        &acp_tx,
        &init_resp.auth_methods,
        default_auth_method_id.as_ref(),
        is_grok_shell,
    )
    .await
    {
        Ok(is_api_key) => is_api_key,
        Err(e) => {
            report_startup_failure(&timer);
            emitter.on_error(&e.to_string(), None);
            return Err(e);
        }
    };
    tracing::debug!(
        elapsed_ms = t_auth.elapsed().as_millis() as u64,
        "headless: authenticate complete"
    );
    timer.emit_telemetry(
        crate::acp::AgentKind::Embedded,
        crate::acp::StartupOutcome::Ok,
        None,
        false,
    );
    use crate::app::session_startup::{self, MaterializedStartup, SessionStartupFlags};
    let has_resume_id = options.resume.as_deref().filter(|s| !s.is_empty());
    let resume_most_recent = options.resume.as_deref() == Some("");
    let worktree =
        WorktreeSpec::from_cli(options.worktree.as_deref(), options.worktree_ref.as_deref());
    let intent = session_startup::session_startup_intent_from_flags(SessionStartupFlags {
        session_id: options.session_id.as_deref(),
        resume_session_id: has_resume_id,
        resume_most_recent,
        continue_last_session: options.continue_last_session,
        fork_session: options.fork_session,
        has_worktree: worktree.is_some(),
    })
    .map_err(|e| anyhow::anyhow!("{e}"))
    .inspect_err(|_| {
        PendingStartup::finish_held(&mut pending_startup, crate::acp::StartupOutcome::Error);
    })?;
    let cwd_str = cwd.to_string_lossy().to_string();
    let materialized = session_startup::materialize_startup_for_cwd(
        headless_materialize_ctx(
            options.resume_title_pinned,
            options.restore_code,
            worktree.is_some(),
        ),
        intent,
        &cwd_str,
    )
    .await
    .inspect_err(|_| {
        PendingStartup::finish_held(&mut pending_startup, crate::acp::StartupOutcome::Error);
    })?;
    let restore_code = match &materialized {
        MaterializedStartup::Resume {
            suppress_code_restore: true,
            ..
        }
        | MaterializedStartup::Fork {
            suppress_code_restore: true,
            ..
        } => Some(false),
        _ => options.restore_code.then_some(true),
    };
    let t_session = Instant::now();
    aster_telemetry::startup::enter(crate::acp::StartupPhase::SessionCreate);
    let opened = match (materialized, worktree.as_ref()) {
        (MaterializedStartup::NewAuto, Some(spec)) => {
            open_session_in_new_worktree(&acp_tx, &cwd, spec, None).await
        }
        (MaterializedStartup::NewWithId { session_id }, Some(spec)) => {
            open_session_in_new_worktree(&acp_tx, &cwd, spec, Some(&session_id)).await
        }
        (
            MaterializedStartup::Resume {
                session_id,
                deferred_local_miss,
                ..
            },
            Some(spec),
        ) => {
            resume_session_in_new_worktree(
                &acp_tx,
                &cwd,
                spec,
                &session_id,
                restore_code,
                deferred_local_miss,
            )
            .await
        }
        (MaterializedStartup::NewAuto, None) => open_session(&acp_tx, &cwd, None, None).await,
        (MaterializedStartup::NewWithId { session_id }, None) => {
            open_session_with_id(&acp_tx, &cwd, &session_id).await
        }
        (
            MaterializedStartup::Resume {
                session_id,
                original_cwd,
                ..
            },
            None,
        ) => {
            let load_cwd = original_cwd.as_deref().unwrap_or(cwd.as_path());
            open_session(&acp_tx, load_cwd, Some(session_id.as_str()), restore_code).await
        }
        (
            MaterializedStartup::Fork {
                parent_session_id,
                parent_cwd,
                new_session_id,
                ..
            },
            _,
        ) => {
            fork_then_open(
                &acp_tx,
                &cwd,
                &parent_session_id,
                parent_cwd.as_deref(),
                new_session_id.as_deref(),
                restore_code,
                is_aster,
            )
            .await
        }
    };
    let OpenedSession {
        session_id,
        models: session_models,
        cwd: session_cwd,
    } = match opened {
        Ok(v) => v,
        Err(e) => {
            PendingStartup::finish_held(&mut pending_startup, crate::acp::StartupOutcome::Error);
            let msg = format!("Couldn't create session: {e}");
            emitter.on_error(&msg, None);
            anyhow::bail!("{msg}");
        }
    };
    PendingStartup::finish_held(&mut pending_startup, crate::acp::StartupOutcome::Ok);
    tracing::debug!(
        elapsed_ms = t_session.elapsed().as_millis() as u64,
        session_id = %session_id.0,
        "headless: open_session complete"
    );
    let track_active = std::env::var("GROK_TRACK_HEADLESS").is_ok();
    if track_active {
        let _ = aster_active_sessions::register(aster_active_sessions::ActiveSession {
            session_id: session_id.clone(),
            pid: std::process::id(),
            cwd: cwd.display().to_string(),
            opened_at: chrono::Utc::now(),
        });
    }
    {
        let mcp_servers = if options.output_format == OutputFormat::StreamingMessagesJson {
            mcp_init::resolve_mcp_servers_for_init(&acp_tx, &session_id, &session_cwd).await
        } else {
            Vec::new()
        };
        let model = options
            .model
            .clone()
            .or_else(|| session_models.current_model_id_str().map(str::to_string));
        let permission_mode = options
            .permission_mode_flag
            .clone()
            .or_else(|| options.yolo.then(|| "bypassPermissions".to_string()));
        emitter.begin_session(SessionContext {
            session_id: session_id.0.to_string(),
            model,
            cwd: session_cwd.to_string_lossy().to_string(),
            permission_mode,
            mcp_servers,
            include_partial_messages: options.include_partial_messages,
            api_key_auth: is_api_key_auth,
            context_window: session_models.get_context_window(),
        });
    }
    let effort_unresolved = |token: &str| {
        if token == "default" || parse_canonical_effort_token(token).is_some() {
            return false;
        }
        let target = options
            .model
            .as_deref()
            .and_then(|m| session_models.resolve_by_name_or_id(m))
            .or_else(|| session_models.current.clone());
        match target {
            Some(model_id) => {
                matches!(
                    session_models.resolve_cli_effort_for_model(&model_id, token),
                    Err(EffortTokenError::UnknownToken { .. } | EffortTokenError::NoActiveModel)
                )
            }
            None => true,
        }
    };
    let needs_fresh_catalog = options
        .model
        .as_deref()
        .is_some_and(|m| session_models.resolve_by_name_or_id(m).is_none())
        || options
            .reasoning_effort
            .as_deref()
            .is_some_and(effort_unresolved);
    let session_models = if needs_fresh_catalog {
        match aster_shell::cli_models::fetch_model_state(&acp_tx).await {
            Ok(state) => ModelState::from(Some(state)),
            Err(e) => {
                tracing::warn!(error = %e, "headless: model catalog refresh failed; using session state");
                session_models
            }
        }
    } else {
        session_models
    };
    if let Err(e) = apply_headless_model_and_effort(
        &acp_tx,
        &session_id,
        &session_models,
        options.model.as_deref(),
        options.reasoning_effort.as_deref(),
    )
    .await
    {
        let msg = e.to_string();
        emitter.on_error(&msg, None);
        anyhow::bail!("{msg}");
    }
    if is_aster {
        let model = options
            .model
            .as_deref()
            .and_then(|name| session_models.resolve_by_name_or_id(name))
            .or_else(|| session_models.current.clone())
            .ok_or_else(|| anyhow::anyhow!("session has no current model"))?;
        emitter.persistence = Some(
            HeadlessPersistence::open(
                aster_shell::util::grok_home::grok_home(),
                aster_shell::session::info::Info {
                    id: session_id.clone(),
                    cwd: session_cwd.to_string_lossy().into_owned(),
                },
                model,
            )
            .await?,
        );
    }
    let mut pending_bg: HashSet<BackgroundWork> = HashSet::new();
    let mut background_lifecycle = BackgroundLifecycleState::default();
    let mut ttf_logged = false;
    drain_pending_acp_messages(
        &mut acp_rx,
        emitter,
        Instant::now(),
        &mut ttf_logged,
        options.yolo,
        &mut pending_bg,
        &mut background_lifecycle,
    )
    .await?;
    let t_prompt = Instant::now();
    emitter.mark_prompt_started();
    let ack_deadlines = PromptAckDeadlines::from_process_env();
    let (prompt_fut, mut prompt_ack) = match prompt {
        Some(prompt) => {
            let prompt_blocks = prompt.into_content_blocks();
            let mut meta = serde_json::Map::new();
            if is_aster {
                meta.insert("permissionPosture".into(), permission_posture.into());
            }
            if verbatim {
                meta.insert("verbatim".to_string(), serde_json::Value::Bool(true));
            }
            if let Some(ref schema) = options.json_schema {
                meta.insert("outputSchema".to_string(), schema.clone());
            }
            meta.insert(
                "screenMode".to_string(),
                serde_json::Value::String("headless".to_string()),
            );
            // Schema automation keeps generation limited to the requested output and its repairs.
            if is_aster && options.json_schema.is_none() {
                meta.insert("generateTitle".into(), true.into());
            }
            let prompt_id = uuid::Uuid::new_v4().to_string();
            meta.insert(
                "promptId".to_string(),
                serde_json::Value::String(prompt_id.clone()),
            );
            if let Some(storage) = emitter.persistence.as_mut() {
                storage.begin_prompt(&prompt_id, &prompt_blocks).await?;
            }
            let request =
                acp::PromptRequest::new(session_id.clone(), prompt_blocks).meta(Some(meta));
            (
                Some(Box::pin(acp_send(request, &acp_tx))),
                Some(PromptAckWatch::new(prompt_id, Instant::now())),
            )
        }
        None => (None, None),
    };
    let mut prompt_result = None;

    let mut prompt_done_at: Option<Instant> = None;
    let mut connection_closed = false;
    let mut prompt_unacknowledged = false;
    let mut terminated_by_signal = None;
    let mut output_disconnected = false;
    if let Some(mut prompt_fut) = prompt_fut {
        let deferred_exit = signals.defer_exit();
        let output = emitter.output.as_ref().cloned();
        let turn = async {
            loop {
                emitter.flush_output().await;
                if options.wait_for_background && prompt_result.is_some() && pending_bg.is_empty() {
                    drain_pending_acp_messages(
                        &mut acp_rx,
                        emitter,
                        t_prompt,
                        &mut ttf_logged,
                        options.yolo,
                        &mut pending_bg,
                        &mut background_lifecycle,
                    )
                    .await?;
                    if pending_bg.is_empty() {
                        tracing::debug!("headless: no pending background tasks, exiting");
                        break;
                    }
                }
                if options.wait_for_background
                    && let Some(done_at) = prompt_done_at
                    && done_at.elapsed() >= options.background_wait_timeout
                {
                    tracing::warn!(
                        pending_bg = pending_bg.len(),
                        timeout_secs = options.background_wait_timeout.as_secs(),
                        "headless: background wait timed out, exiting"
                    );
                    break;
                }
                let timeout_deadline = if options.wait_for_background
                    && prompt_result.is_some()
                    && !pending_bg.is_empty()
                    && let Some(done_at) = prompt_done_at
                {
                    let remaining = options
                        .background_wait_timeout
                        .saturating_sub(done_at.elapsed());
                    if remaining.is_zero() {
                        Duration::from_millis(50)
                    } else {
                        remaining
                    }
                } else {
                    Duration::from_secs(3600)
                };
                let ack_deadline = match prompt_ack.as_ref() {
                    Some(watch) => {
                        tokio::time::Instant::from_std(watch.hard_deadline(&ack_deadlines))
                    }
                    None => tokio::time::Instant::now() + Duration::from_secs(3600),
                };
                tokio::select! {
                    biased;
                    msg = acp_rx.recv() => {
                        let Some(msg) = msg else {
                            emitter.on_error("Connection closed unexpectedly", None);
                            connection_closed = true;
                            break;
                        };
                        let msg = msg.boxed();
                        if let Some(watch) = prompt_ack.as_ref()
                            && headless_ack_signal(&msg, &session_id, watch.prompt_id()).is_some()
                        {
                            prompt_ack = None;
                        }
                        handle_headless_acp_message(
                            msg,
                            emitter,
                            t_prompt,
                            &mut ttf_logged,
                            options.yolo,
                            &mut pending_bg,
                            &mut background_lifecycle,
                        ).await?;
                    }
                    res = &mut prompt_fut, if prompt_result.is_none() => {
                        prompt_ack = None;
                        prompt_result = Some(res);
                        prompt_done_at = Some(Instant::now());
                        if !options.wait_for_background {
                            drain_acp_with_grace(
                                &mut acp_rx,
                                Duration::from_millis(750),
                                emitter,
                                t_prompt,
                                &mut ttf_logged,
                                options.yolo,
                                &mut pending_bg,
                                &mut background_lifecycle,
                            )
                            .await?;
                            break;
                        }
                        // Drain now so a task_backgrounded around completion is recorded before the empty-check.
                        drain_pending_acp_messages(
                            &mut acp_rx,
                            emitter,
                            t_prompt,
                            &mut ttf_logged,
                            options.yolo,
                            &mut pending_bg,
                            &mut background_lifecycle,
                        ).await?;
                    }
                    _ = tokio::time::sleep(timeout_deadline), if options.wait_for_background
                        && prompt_result.is_some()
                        && !pending_bg.is_empty() =>
                    {
                        // Wake to re-check the timeout at the top of the loop.
                    }
                    _ = tokio::time::sleep_until(ack_deadline), if prompt_ack.is_some() => {
                        let Some(watch) = prompt_ack.take() else {
                            unreachable!("branch precondition is `prompt_ack.is_some()`")
                        };
                        let err = abort_unacknowledged_prompt(
                            &acp_tx,
                            &session_id,
                            watch.prompt_id(),
                            watch.waited(Instant::now()),
                            &ack_deadlines,
                        )
                        .await;
                        prompt_result = Some(Err(err));
                        prompt_unacknowledged = true;
                        break;
                    }
                }
            }
            Ok::<(), anyhow::Error>(())
        };
        tokio::select! {
            biased;
            () = deferred_exit.signalled() => {}
            () = async {
                match output {
                    Some(output) => output.closed().await,
                    None => std::future::pending().await,
                }
            } => {
                output_disconnected = true;
                cancel.cancel();
            }
            result = turn => result?,
        }
        terminated_by_signal = deferred_exit.release();
        if terminated_by_signal.is_none() && !output_disconnected {
            drain_pending_acp_messages(
                &mut acp_rx,
                emitter,
                t_prompt,
                &mut ttf_logged,
                options.yolo,
                &mut pending_bg,
                &mut background_lifecycle,
            )
            .await?;
            if !pending_bg.is_empty() {
                tracing::warn!(
                    pending_bg = pending_bg.len(),
                    "headless: killing background work still pending at exit"
                );
                reap_pending_background_tasks(&pending_bg, &session_id, &acp_tx).await;
            }
        }
    }
    flush_unified_log_at_exit(
        crate::unified_log::flush_blocking(),
        prompt_unacknowledged,
        terminated_by_signal,
    )
    .await;
    if track_active {
        let _ = aster_active_sessions::try_unregister(&session_id);
    }
    if let Some(code) = terminated_by_signal {
        tracing::info!(
            exit_code = code,
            "headless: a signal during the turn ends the run"
        );
        drop(agent_guard);
        crate::app::signal_handler::force_exit(code);
    }
    let outcome: Result<()> = match prompt_result {
        _ if connection_closed => Err(anyhow::anyhow!("Connection closed unexpectedly")),
        Some(Ok(resp)) => {
            let stop_reason = stop_reason_wire(resp.stop_reason);
            emitter.set_structured_output_from_meta(resp.meta.as_ref());
            emitter.set_usage_from_meta(resp.meta.as_ref());
            if let Some(storage) = &emitter.persistence {
                storage.finish(resp.meta.as_ref()).await?;
            }
            let sid = resp
                .meta
                .as_ref()
                .and_then(|m| m.get("sessionId"))
                .and_then(|v| v.as_str())
                .filter(|s| !s.is_empty())
                .unwrap_or_else(|| session_id.0.as_ref());
            let rid = match resp
                .meta
                .as_ref()
                .and_then(|m| m.get("requestId"))
                .and_then(|v| v.as_str())
                .filter(|s| !s.is_empty())
            {
                Some(r) => r,
                None => {
                    tracing::warn!(
                        "headless: prompt response carried no requestId; emitting an empty requestId"
                    );
                    ""
                }
            };
            let is_max_turns = resp
                .meta
                .as_ref()
                .and_then(|m| m.get(crate::app::CANCELLATION_CATEGORY_KEY))
                .and_then(|v| v.as_str())
                == Some(aster_shell::session::commands::MAX_TURNS_REACHED_CATEGORY);
            if is_max_turns {
                emitter.on_max_turns();
            }
            let terminal_stop = if is_max_turns {
                "max_turns_reached"
            } else {
                stop_reason.as_str()
            };
            emitter.on_end(terminal_stop, sid, rid);
            if let Some(error) = prompt_failure(
                terminal_stop,
                is_max_turns,
                &emitter.resolved_structured_output(),
            ) {
                Err(anyhow::anyhow!(error))
            } else {
                Ok(())
            }
        }
        Some(Err(err)) => {
            let msg = if i32::from(err.code) == RATE_LIMITED_ERROR_CODE {
                let detail = err.data.as_ref().and_then(error_detail_from_data);
                crate::app::sanitize_user_error(&format_rate_limited_user_message(
                    detail.as_deref(),
                    is_api_key_auth,
                ))
            } else {
                err.to_string()
            };
            if let Some(usage) = aster_shell::sampling::error::prompt_usage_from_error(&err) {
                match serde_json::to_value(&usage) {
                    Ok(v) => emitter.usage = Some(v),
                    Err(e) => {
                        tracing::warn!(
                            error = %e,
                            "headless: failed to serialize prompt-error usage; spend fields dropped"
                        )
                    }
                }
            }
            let stop_reason_override =
                (aster_shell::sampling::error::stop_reason_for_turn_error(&err) == "MaxTokens")
                    .then_some("max_tokens");
            let status = aster_shell::sampling::error::http_status_from_error(&err);
            let provider_code = err.data.as_ref().and_then(|data| {
                data.get("providerCode")
                    .or_else(|| data.get("code"))
                    .and_then(serde_json::Value::as_str)
            });
            let retryable = i32::from(err.code) == RATE_LIMITED_ERROR_CODE
                || status.is_some_and(|status| status == 429 || status >= 500);
            let mut classification = serde_json::Map::new();
            classification.insert("retryable".into(), retryable.into());
            if let Some(status) = status {
                classification.insert("httpStatus".into(), status.into());
            }
            if let Some(code) = provider_code {
                classification.insert("providerCode".into(), code.into());
            }
            emitter.on_classified_error(
                &msg,
                stop_reason_override,
                Some(serde_json::Value::Object(classification)),
            );
            Err(anyhow::anyhow!("{msg}"))
        }
        None => Ok(()),
    };
    let flush_error = if options.memory_flush && outcome.is_ok() && !output_disconnected {
        run_headless_memory_flush(&acp_tx, &mut acp_rx, &session_id, emitter, options.yolo)
            .await
            .err()
    } else {
        None
    };
    aster_shell::upload::drain_pending_uploads_at_exit().await;
    if let Some(e) = flush_error {
        return Err(e);
    }
    outcome
}
/// Invoke `aster/memory/flush` and wait for the flush LLM to finish.
async fn run_headless_memory_flush(
    acp_tx: &AcpAgentTx,
    acp_rx: &mut AcpClientRx,
    session_id: &acp::SessionId,
    emitter: &mut HeadlessEmitter,
    yolo: bool,
) -> Result<()> {
    let params = serde_json::json!({ "session_id": session_id.0.to_string() });
    let raw = serde_json::value::to_raw_value(&params)
        .map_err(|e| anyhow::anyhow!("serialize memory flush params: {e}"))?;
    let request = acp::ExtRequest::new("aster/memory/flush", raw.into());
    let mut flush_fut = Box::pin(acp_send(request, acp_tx));
    let t0 = Instant::now();
    let mut ttf_logged = true;
    let mut pending_bg = HashSet::new();
    let mut background_lifecycle = BackgroundLifecycleState::default();
    let response = loop {
        tokio::select! {
            biased;
            msg = acp_rx.recv() => {
                let Some(msg) = msg else {
                    anyhow::bail!("connection closed while waiting for memory flush");
                };
                handle_headless_acp_message(
                    msg.boxed(),
                    emitter,
                    t0,
                    &mut ttf_logged,
                    yolo,
                    &mut pending_bg,
                    &mut background_lifecycle,
                ).await?;
            }
            res = &mut flush_fut => break res,
        }
    };
    drain_pending_acp_messages(
        acp_rx,
        emitter,
        t0,
        &mut ttf_logged,
        yolo,
        &mut pending_bg,
        &mut background_lifecycle,
    )
    .await?;
    let response = response.map_err(|e| anyhow::anyhow!("memory flush failed: {e}"))?;
    let response = serde_json::from_str::<MemoryFlushResponse>(response.0.get())
        .map_err(|e| anyhow::anyhow!("memory flush returned an unreadable response: {e}"))?;
    if !response.flushed {
        anyhow::bail!("memory flush skipped: {}", response.summary());
    }
    Ok(())
}
/// Background work tracked for exit: bash/monitor tasks and background subagents, keyed by id.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
enum BackgroundWork {
    Task(String),
    Subagent(String),
}
#[derive(Default)]
struct BackgroundLifecycleState {
    completed_tasks: HashSet<String>,
    subagents: HashMap<String, SubagentLifecycleState>,
}
/// Ext request that kills one unit of background work (subagent cancel or task kill).
fn reap_request_for_work(
    work: &BackgroundWork,
    session_id: &acp::SessionId,
) -> serde_json::Result<acp::ExtRequest> {
    let (method, params) = match work {
        BackgroundWork::Subagent(id) => (
            "aster/subagent/cancel",
            serde_json::value::to_raw_value(&serde_json::json!({
                "sessionId": session_id.0.as_ref(),
                "subagentId": id,
            }))?,
        ),
        BackgroundWork::Task(id) => (
            "aster/task/kill",
            serde_json::value::to_raw_value(&KillTaskRequest {
                session_id: session_id.0.to_string(),
                task_id: id.clone(),
                source: aster_shell::extensions::task::TaskKillSource::Teardown,
            })?,
        ),
    };
    Ok(acp::ExtRequest::new(method, params.into()))
}
/// The flush waits on the shell's reply, which may never come when the shell never took the prompt,
/// or when a signal ends the run and a closed terminal leaves nobody to send the second one.
async fn flush_unified_log_at_exit(
    flush: impl Future<Output = ()>,
    prompt_unacknowledged: bool,
    terminated_by_signal: Option<i32>,
) {
    if !prompt_unacknowledged && terminated_by_signal.is_none() {
        flush.await;
        return;
    }
    if tokio::time::timeout(prompt_ack::HEADLESS_ABORT_SEND_TIMEOUT, flush)
        .await
        .is_err()
    {
        tracing::warn!("headless: unified log flush timed out at exit");
    }
}
/// Best-effort kill of background work still pending at exit so it never outlives the process.
async fn reap_pending_background_tasks(
    pending_bg: &HashSet<BackgroundWork>,
    session_id: &acp::SessionId,
    acp_tx: &AcpAgentTx,
) {
    for work in pending_bg {
        let request = match reap_request_for_work(work, session_id) {
            Ok(request) => request,
            Err(e) => {
                tracing::warn!(?work, error = %e, "headless: failed to build reap request");
                continue;
            }
        };
        let method = request.method.clone();
        match tokio::time::timeout(Duration::from_secs(10), acp_send(request, acp_tx)).await {
            Ok(Ok(_)) => {
                tracing::debug!(?work, %method, "headless: reaped pending background work")
            }
            Ok(Err(e)) => {
                tracing::warn!(?work, %method, error = %e, "headless: failed to reap background work")
            }
            Err(_) => {
                tracing::warn!(?work, %method, "headless: timed out reaping background work")
            }
        }
    }
}
fn track_background_lifecycle(
    event: ExtEvent,
    pending_bg: &mut HashSet<BackgroundWork>,
    state: &mut BackgroundLifecycleState,
) {
    match event {
        ExtEvent::TaskBackgrounded {
            task_id,
            is_monitor,
        } => {
            if state.completed_tasks.contains(&task_id) {
                tracing::debug!(
                    is_monitor,
                    "headless: ignoring task_backgrounded for already-completed task"
                );
            } else {
                pending_bg.insert(BackgroundWork::Task(task_id));
            }
        }
        ExtEvent::TaskCompleted { task_id } => {
            pending_bg.remove(&BackgroundWork::Task(task_id.clone()));
            state.completed_tasks.insert(task_id);
        }
        ExtEvent::SubagentSpawned {
            subagent_id,
            attempt_id,
            event_seq,
        } => {
            let lifecycle = state.subagents.entry(subagent_id.clone()).or_default();
            if let SubagentLifecycleReduction::Accepted(accepted) = lifecycle.reduce(
                SubagentLifecycleTransition::Spawned,
                attempt_id.as_deref(),
                event_seq,
            ) {
                let effect = accepted.effect();
                accepted.commit(lifecycle);
                match effect {
                    SubagentLifecycleEffect::Apply | SubagentLifecycleEffect::ApplyNewAttempt => {
                        pending_bg.insert(BackgroundWork::Subagent(subagent_id));
                    }
                    SubagentLifecycleEffect::ApplyWithPendingFinish => {
                        pending_bg.remove(&BackgroundWork::Subagent(subagent_id));
                    }
                    SubagentLifecycleEffect::AwaitSpawn | SubagentLifecycleEffect::RecordOnly => {}
                }
            }
        }
        ExtEvent::SubagentProgress {
            subagent_id,
            attempt_id,
            event_seq,
        } => {
            if let Some(lifecycle) = state.subagents.get_mut(&subagent_id)
                && let SubagentLifecycleReduction::Accepted(accepted) = lifecycle.reduce(
                    SubagentLifecycleTransition::Progress,
                    attempt_id.as_deref(),
                    event_seq,
                )
            {
                accepted.commit(lifecycle);
            }
        }
        ExtEvent::SubagentFinished {
            subagent_id,
            attempt_id,
            event_seq,
        } => {
            let lifecycle = state.subagents.entry(subagent_id.clone()).or_default();
            if let SubagentLifecycleReduction::Accepted(accepted) = lifecycle.reduce(
                SubagentLifecycleTransition::Finished,
                attempt_id.as_deref(),
                event_seq,
            ) {
                let effect = accepted.effect();
                accepted.commit(lifecycle);
                if effect == SubagentLifecycleEffect::Apply {
                    pending_bg.remove(&BackgroundWork::Subagent(subagent_id));
                }
            }
        }
        ExtEvent::MonitorEvent | ExtEvent::None | ExtEvent::Lifecycle(_) | ExtEvent::Stream(_) => {}
    }
}
/// Non-blocking drain-to-empty of `acp_rx`.
/// Background work buffered around prompt completion is recorded in `pending_bg` before the empty-check decides whether to exit.
#[allow(clippy::too_many_arguments)]
async fn drain_pending_acp_messages(
    acp_rx: &mut AcpClientRx,
    emitter: &mut HeadlessEmitter,
    t_prompt: Instant,
    ttf_logged: &mut bool,
    yolo: bool,
    pending_bg: &mut HashSet<BackgroundWork>,
    background_lifecycle: &mut BackgroundLifecycleState,
) -> Result<()> {
    while let Ok(msg) = acp_rx.try_recv() {
        handle_headless_acp_message(
            msg.boxed(),
            emitter,
            t_prompt,
            ttf_logged,
            yolo,
            pending_bg,
            background_lifecycle,
        )
        .await?;
    }
    Ok(())
}
#[allow(clippy::too_many_arguments)]
async fn drain_acp_with_grace(
    acp_rx: &mut AcpClientRx,
    grace: Duration,
    emitter: &mut HeadlessEmitter,
    t_prompt: Instant,
    ttf_logged: &mut bool,
    yolo: bool,
    pending_bg: &mut HashSet<BackgroundWork>,
    background_lifecycle: &mut BackgroundLifecycleState,
) -> Result<()> {
    let deadline = Instant::now() + grace;
    loop {
        while let Ok(msg) = acp_rx.try_recv() {
            handle_headless_acp_message(
                msg.boxed(),
                emitter,
                t_prompt,
                ttf_logged,
                yolo,
                pending_bg,
                background_lifecycle,
            )
            .await?;
        }
        let remaining = deadline.saturating_duration_since(Instant::now());
        if remaining.is_zero() {
            break;
        }
        tokio::select! {
            biased;
            msg = acp_rx.recv() => {
                let Some(msg) = msg else { break; };
                handle_headless_acp_message(
                    msg.boxed(),
                    emitter,
                    t_prompt,
                    ttf_logged,
                    yolo,
                    pending_bg,
                    background_lifecycle,
                ).await?;
            }
            _ = tokio::time::sleep(remaining) => {
                break;
            }
        }
    }
    Ok(())
}
/// Process one inbound ACP client message; shared by `recv()` and `try_recv()`.
#[allow(clippy::too_many_arguments)]
async fn handle_headless_acp_message(
    msg: AcpClientMessageBox,
    emitter: &mut HeadlessEmitter,
    t_prompt: Instant,
    ttf_logged: &mut bool,
    yolo: bool,
    pending_bg: &mut HashSet<BackgroundWork>,
    background_lifecycle: &mut BackgroundLifecycleState,
) -> Result<()> {
    match msg {
        AcpClientMessageBox::SessionNotification(boxed) => {
            if let Some(storage) = &emitter.persistence {
                storage.record(&boxed.request).await?;
            }
            if boxed
                .request
                .meta
                .as_ref()
                .and_then(|meta| meta.get("isReplay"))
                .and_then(serde_json::Value::as_bool)
                == Some(true)
            {
                let _ = boxed.response_tx.send(Ok(()));
                return Ok(());
            }
            match &boxed.request.update {
                acp::SessionUpdate::AgentMessageChunk(chunk) => {
                    if let acp::ContentBlock::Text(text) = &chunk.content
                        && !text.text.is_empty()
                    {
                        if !*ttf_logged {
                            *ttf_logged = true;
                            tracing::debug!(
                                elapsed_ms = t_prompt.elapsed().as_millis() as u64,
                                "headless: time-to-first-chunk"
                            );
                        }
                        emitter.on_text_chunk(&text.text);
                    }
                }
                acp::SessionUpdate::AgentThoughtChunk(chunk) => {
                    if let acp::ContentBlock::Text(text) = &chunk.content
                        && !text.text.is_empty()
                    {
                        if !*ttf_logged {
                            *ttf_logged = true;
                            tracing::debug!(
                                elapsed_ms = t_prompt.elapsed().as_millis() as u64,
                                "headless: time-to-first-thought"
                            );
                        }
                        emitter.on_thought_chunk(&text.text);
                    }
                }
                acp::SessionUpdate::ToolCall(_)
                | acp::SessionUpdate::ToolCallUpdate(_)
                | acp::SessionUpdate::Plan(_)
                | acp::SessionUpdate::AvailableCommandsUpdate(_) => {
                    if let Some(event) = map_session_update(&boxed.request.update) {
                        emitter.reduce_and_emit(event);
                    }
                }
                _ => {}
            }
            let _ = boxed.response_tx.send(Ok(()));
        }
        AcpClientMessageBox::RequestPermission(req) => {
            if yolo {
                if let Some(resp) = auto_respond_to_permissions(
                    &req.request,
                    &[
                        acp::PermissionOptionKind::AllowOnce,
                        acp::PermissionOptionKind::AllowAlways,
                    ],
                ) {
                    let _ = req.response_tx.send(Ok(resp));
                } else {
                    let _ = req.response_tx.send(Ok(acp::RequestPermissionResponse::new(
                        acp::RequestPermissionOutcome::Cancelled,
                    )));
                }
            } else {
                let _ = req.response_tx.send(Ok(acp::RequestPermissionResponse::new(
                    acp::RequestPermissionOutcome::Cancelled,
                )));
            }
        }
        AcpClientMessageBox::ExtNotification(notif) => {
            let event = handle_ext_notification(&notif);
            let _ = notif.response_tx.send(Ok(()));
            match event {
                ExtEvent::Lifecycle(l) => emitter.on_lifecycle(l),
                ExtEvent::Stream(event) => emitter.reduce_and_emit(*event),
                other => track_background_lifecycle(other, pending_bg, background_lifecycle),
            }
        }
        AcpClientMessageBox::WaitForTerminalExit(args) => {
            args.response_tx
                .send(Err(crate::acp::wait_for_exit_not_supported(
                    "headless mode",
                )))
                .ok();
        }
        AcpClientMessageBox::ExtMethod(args) => reply_headless_ext_method(args),
        _ => {}
    }
    emitter.flush_output().await;
    Ok(())
}
#[cfg(test)]
#[path = "headless/background_lifecycle_tests.rs"]
mod background_lifecycle_tests;
#[cfg(test)]
#[path = "headless/missing_sidecar_tests.rs"]
mod missing_sidecar_tests;
#[cfg(test)]
#[path = "headless/permission_rules_tests.rs"]
mod permission_rules_tests;
#[cfg(test)]
#[path = "headless_tests.rs"]
mod tests;
