//! The ACP permission ask for one tool call, with the reason it needs approval.

use super::*;
use agent_client_protocol as acp;
use aster_core::permissions::{
    InteractiveApprovalMode, InteractiveToolGuardrail, ToolRiskAssessment, ToolRiskLevel,
    ToolRiskReason,
};
use std::path::Path;

/// Wire `_meta` key emitted on `session/request_permission` (and `_aster/form/request`)
/// carrying the authoritative agent-side confirmation timeout (`{"timeoutSecs": <u64|null>, "neverExpires": <bool>}`).
pub(super) const CONFIRMATION_TIMEOUT_META_KEY: &str = "aster/confirmationTimeout";
/// Wire `_meta` key accepted on `session/new`, `session/load`, and `session/prompt`
/// to configure confirmation wait timeout in seconds (`0` or `null` disables expiry).
pub(super) const CONFIRMATION_TIMEOUT_SECS_META_KEY: &str = "aster/confirmationTimeoutSecs";
/// Wire `_meta` key emitted on a terminal `ToolCallUpdate(Failed)` when a confirmation
/// or question prompt expires unanswered so clients dismiss stale buttons and explain why.
pub(super) const CONFIRMATION_TIMED_OUT_META_KEY: &str = "aster/confirmationTimedOut";

/// Authoritative interactive confirmation wait budget for a session.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum ConfirmationTimeout {
    /// Positive bound in seconds.
    Seconds(u64),
    /// Explicitly disabled ("never expire"; wire `0` or `null`).
    Never,
}

impl ConfirmationTimeout {
    pub(super) const DEFAULT_SECS: u64 = 1800;

    pub(super) fn from_env() -> Self {
        let configured = std::env::var("ASTER_PERMISSION_ASK_TIMEOUT_SECS")
            .ok()
            .and_then(|value| value.trim().parse::<u64>().ok());
        match configured {
            Some(0) => Self::Never,
            Some(secs) => Self::Seconds(secs),
            None => Self::Seconds(Self::DEFAULT_SECS),
        }
    }

    /// Parse a wire JSON value: `null` or `0` => `Never`, positive integer => `Seconds(n)`.
    /// Rejects negative numbers, floats, strings, booleans, arrays, and objects (fail closed).
    pub(super) fn from_wire_value(value: &serde_json::Value) -> acp::Result<Self> {
        match value {
            serde_json::Value::Null => Ok(Self::Never),
            serde_json::Value::Number(number) => match number.as_u64() {
                Some(0) => Ok(Self::Never),
                Some(secs) => Ok(Self::Seconds(secs)),
                None => Err(acp::Error::invalid_params().data(
                    "confirmation timeout must be null, 0 (never), or a positive integer number of seconds",
                )),
            },
            _ => Err(acp::Error::invalid_params().data(
                "confirmation timeout must be null, 0 (never), or a positive integer number of seconds",
            )),
        }
    }

    pub(super) fn from_meta(meta: Option<&acp::Meta>) -> acp::Result<Option<Self>> {
        let Some(value) = meta.and_then(|map| map.get(CONFIRMATION_TIMEOUT_SECS_META_KEY)) else {
            return Ok(None);
        };
        Self::from_wire_value(value).map(Some)
    }

    pub(super) fn as_duration(self) -> Option<std::time::Duration> {
        match self {
            Self::Seconds(secs) => Some(std::time::Duration::from_secs(secs)),
            Self::Never => None,
        }
    }

    pub(super) fn timeout_secs(self) -> Option<u64> {
        match self {
            Self::Seconds(secs) => Some(secs),
            Self::Never => None,
        }
    }

    pub(super) fn policy_timeout_ms(self) -> u64 {
        match self {
            Self::Never => aster_core::ask_user::NO_INTERACTIVE_WAIT_TIMEOUT_MS,
            Self::Seconds(secs) => secs.saturating_mul(1_000),
        }
    }

    pub(super) fn meta_value(self) -> serde_json::Value {
        serde_json::json!({
            "timeoutSecs": self.timeout_secs(),
            "neverExpires": matches!(self, Self::Never),
        })
    }
}

pub(super) fn format_timeout_duration(secs: u64) -> String {
    if secs >= 3600 && secs.is_multiple_of(3600) {
        let hours = secs / 3600;
        if hours == 1 {
            "1 hour".to_string()
        } else {
            format!("{hours} hours")
        }
    } else if secs >= 60 && secs.is_multiple_of(60) {
        let mins = secs / 60;
        if mins == 1 {
            "1 minute".to_string()
        } else {
            format!("{mins} minutes")
        }
    } else if secs >= 3600 {
        let hours = secs / 3600;
        let mins = (secs % 3600) / 60;
        let rem = secs % 60;
        if rem == 0 {
            format!("{hours}h {mins}m")
        } else {
            format!("{hours}h {mins}m {rem}s")
        }
    } else if secs >= 60 {
        let mins = secs / 60;
        let rem = secs % 60;
        format!("{mins}m {rem}s")
    } else if secs == 1 {
        "1 second".to_string()
    } else {
        format!("{secs} seconds")
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum ToolPermissionAnswer {
    Approved,
    Declined,
    Cancelled,
    TimedOut,
    ClientUnavailable,
    Pending,
    InvalidResponse,
}

impl ToolPermissionAnswer {
    pub(super) fn as_str(self) -> &'static str {
        match self {
            Self::Approved => "approved via ACP request_permission",
            Self::Declined => "rejected via ACP request_permission",
            Self::Cancelled => "permission request was cancelled",
            Self::TimedOut => "permission request timed out without an answer",
            Self::ClientUnavailable => "permission request could not reach the interactive client",
            Self::Pending => "permission request is already pending",
            Self::InvalidResponse => "permission request returned an unrecognized option",
        }
    }

    fn parse(response: &acp::RequestPermissionResponse) -> Self {
        match &response.outcome {
            acp::RequestPermissionOutcome::Selected(selected) => {
                match selected.option_id.0.as_ref() {
                    "allow-once" | "allow-always" => Self::Approved,
                    "reject-once" => Self::Declined,
                    _ => Self::InvalidResponse,
                }
            }
            acp::RequestPermissionOutcome::Cancelled => Self::Cancelled,
            _ => Self::InvalidResponse,
        }
    }
}

/// Where a bash call would run after this approval. Industry practice (Codex /
/// Claude Code) requires the first HITL prompt to name the boundary: sandboxed
/// default, host escalation, or a single mediated network origin.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum ExecutionBoundary {
    SandboxedDefault,
    HostEscalation,
    NetworkGrant,
    Other,
}

impl ExecutionBoundary {
    pub(super) fn from_tool(tool_name: &str, args: &serde_json::Value) -> Self {
        if tool_name != "bash" {
            return Self::Other;
        }
        match args
            .get("sandbox_permissions")
            .and_then(serde_json::Value::as_str)
            .unwrap_or("use_default")
        {
            "require_escalated" => Self::HostEscalation,
            "request_network_grant" => Self::NetworkGrant,
            _ => Self::SandboxedDefault,
        }
    }

    fn prompt_clause(self) -> Option<&'static str> {
        match self {
            Self::SandboxedDefault => {
                Some("it stays inside the workspace sandbox (no host or open network)")
            }
            Self::HostEscalation => Some("it runs on the local host without sandbox isolation"),
            Self::NetworkGrant => {
                Some("it stays sandboxed and opens exactly one approved network origin")
            }
            Self::Other => None,
        }
    }

    fn allow_label(self) -> &'static str {
        match self {
            Self::HostEscalation => "Yes, run on host",
            Self::NetworkGrant => "Yes, allow this network origin",
            Self::SandboxedDefault | Self::Other => "Yes, proceed",
        }
    }
}

pub(super) fn interactive_mode_for_posture(posture: PermissionPosture) -> InteractiveApprovalMode {
    match posture {
        PermissionPosture::Default => InteractiveApprovalMode::Default,
        PermissionPosture::Plan => InteractiveApprovalMode::Plan,
        PermissionPosture::Auto => InteractiveApprovalMode::Auto,
        PermissionPosture::Yolo => InteractiveApprovalMode::Force,
    }
}

#[cfg(test)]
pub(super) fn tool_permission_ask(
    session_id: &acp::SessionId,
    tool_id: &str,
    tool_name: &str,
    args: &serde_json::Value,
    workspace: Option<&Path>,
    posture: PermissionPosture,
) -> acp::RequestPermissionRequest {
    tool_permission_ask_with_timeout(
        session_id,
        tool_id,
        tool_name,
        args,
        workspace,
        posture,
        ConfirmationTimeout::from_env(),
    )
}

pub(super) fn tool_permission_ask_with_timeout(
    session_id: &acp::SessionId,
    tool_id: &str,
    tool_name: &str,
    args: &serde_json::Value,
    workspace: Option<&Path>,
    posture: PermissionPosture,
    timeout: ConfirmationTimeout,
) -> acp::RequestPermissionRequest {
    let boundary = ExecutionBoundary::from_tool(tool_name, args);
    let raw_input = prepared_raw_input(tool_name, args);
    let why = approval_reason(&assess(tool_name, args, workspace, posture), boundary, args);
    let mut fields = acp::ToolCallUpdateFields::new()
        .title(permission_title(tool_name, boundary))
        .kind(tool_kind_for(tool_name))
        .status(acp::ToolCallStatus::Pending)
        .content(vec![acp::ToolCallContent::from(acp::ContentBlock::Text(
            acp::TextContent::new(why),
        ))]);
    if let Some(raw_input) = raw_input {
        fields = fields.raw_input(raw_input);
    }
    let mut options = vec![acp::PermissionOption::new(
        acp::PermissionOptionId::new("allow-once"),
        boundary.allow_label(),
        acp::PermissionOptionKind::AllowOnce,
    )];
    // Host escalation and one-origin grants are scoped approvals. Do not offer
    // "don't ask again" for them — that would widen beyond the disclosed boundary.
    let learnable =
        if matches!(boundary, ExecutionBoundary::SandboxedDefault) && tool_name == "bash" {
            args.get("command")
                .and_then(serde_json::Value::as_str)
                .and_then(crate::approval_learning::learnable_rule)
        } else {
            None
        };
    if let Some(rule) = learnable {
        options.push(acp::PermissionOption::new(
            acp::PermissionOptionId::new("allow-always"),
            format!("Yes, and don't ask again for `{rule}` in this workspace"),
            acp::PermissionOptionKind::AllowAlways,
        ));
    } else if is_session_repeatable_tool(tool_name, boundary) {
        options.push(acp::PermissionOption::new(
            acp::PermissionOptionId::new("allow-always"),
            format!("Yes, and always allow `{tool_name}` in this session"),
            acp::PermissionOptionKind::AllowAlways,
        ));
    }
    options.push(acp::PermissionOption::new(
        acp::PermissionOptionId::new("reject-once"),
        "No",
        acp::PermissionOptionKind::RejectOnce,
    ));
    let mut meta = acp::Meta::new();
    meta.insert(CONFIRMATION_TIMEOUT_META_KEY.into(), timeout.meta_value());
    acp::RequestPermissionRequest::new(
        session_id.clone(),
        acp::ToolCallUpdate::new(acp::ToolCallId::new(tool_id), fields),
        options,
    )
    .meta(Some(meta))
}

#[cfg(test)]
pub(super) fn tool_permission_request(
    session_id: &acp::SessionId,
    tool_id: &str,
    tool_name: &str,
    args: &serde_json::Value,
) -> acp::RequestPermissionRequest {
    tool_permission_ask(
        session_id,
        tool_id,
        tool_name,
        args,
        None,
        PermissionPosture::Default,
    )
}

fn is_session_repeatable_tool(tool_name: &str, boundary: ExecutionBoundary) -> bool {
    matches!(boundary, ExecutionBoundary::Other)
        && matches!(
            tool_name,
            "batch" | "write" | "edit" | "patch" | "office_file"
        )
}

fn permission_title(tool_name: &str, boundary: ExecutionBoundary) -> String {
    match boundary {
        ExecutionBoundary::HostEscalation => format!("{tool_name} (host)"),
        ExecutionBoundary::NetworkGrant => format!("{tool_name} (network grant)"),
        ExecutionBoundary::SandboxedDefault | ExecutionBoundary::Other => tool_title(tool_name),
    }
}

fn assess(
    tool_name: &str,
    args: &serde_json::Value,
    workspace: Option<&Path>,
    posture: PermissionPosture,
) -> ToolRiskAssessment {
    let mode = interactive_mode_for_posture(posture);
    match workspace {
        Some(root) => InteractiveToolGuardrail::new(mode)
            .with_workspace(root)
            .assess(tool_name, args),
        None => InteractiveToolGuardrail::new(mode).assess(tool_name, args),
    }
}

/// One sentence naming the risk level, execution boundary, and reason codes.
pub(super) fn approval_reason(
    assessment: &ToolRiskAssessment,
    boundary: ExecutionBoundary,
    args: &serde_json::Value,
) -> String {
    let reasons = assessment
        .reasons
        .iter()
        .map(|reason| reason_text(*reason))
        .collect::<Vec<_>>();
    let mut because = if reasons.is_empty() {
        "the session's permission policy asks before this call".to_string()
    } else {
        reasons.join("; ")
    };
    if let Some(clause) = boundary.prompt_clause() {
        because.push_str("; ");
        because.push_str(clause);
    }
    if let Some(origin) = network_grant_origin(args) {
        because.push_str("; origin ");
        because.push_str(&origin);
    }
    format!(
        "Needs approval ({} risk): {because}.",
        level_text(assessment.level)
    )
}

fn network_grant_origin(args: &serde_json::Value) -> Option<String> {
    let grant = args.get("network_grant")?;
    let host = grant.get("host")?.as_str()?.trim();
    if host.is_empty() {
        return None;
    }
    match grant.get("port").and_then(serde_json::Value::as_u64) {
        Some(port) => Some(format!("{host}:{port}")),
        None => Some(host.to_string()),
    }
}

fn level_text(level: ToolRiskLevel) -> &'static str {
    match level {
        ToolRiskLevel::Routine => "routine",
        ToolRiskLevel::Bounded => "bounded",
        ToolRiskLevel::High => "high",
        ToolRiskLevel::Critical => "critical",
    }
}

fn reason_text(reason: ToolRiskReason) -> &'static str {
    match reason {
        ToolRiskReason::KnownReadOnly => "it only reads",
        ToolRiskReason::BoundedWorkspaceMutation => "it changes files inside the workspace",
        ToolRiskReason::BoundedVersionControlMutation => "it changes version-control state",
        ToolRiskReason::UnboundedCommandExecution => {
            "it runs a command whose effects are not bounded to the workspace"
        }
        ToolRiskReason::DynamicOrDelegatedExecution => "it runs dynamic or delegated code",
        ToolRiskReason::ExternalOrUnknownIntegration => {
            "it calls an external or unknown integration"
        }
        ToolRiskReason::EnvironmentSensitiveOperation => {
            "it touches network, credential, or host state"
        }
        ToolRiskReason::ForceOrDestructiveOperation => "it forces or destroys data",
        ToolRiskReason::MalformedOrUnknownOperation => "the operation could not be classified",
        ToolRiskReason::WorkspaceBoundaryEscape => "it reaches outside the workspace",
        ToolRiskReason::SymlinkBoundaryEscape => "it follows a symlink outside the workspace",
        ToolRiskReason::CatastrophicOperation => "it matches the catastrophic-operation floor",
        ToolRiskReason::CompositeInvocation => "it combines several operations",
    }
}

impl AsterCodeAgent {
    /// Session posture for HITL risk copy. Missing sessions use Default.
    pub(super) async fn session_permission_posture(
        &self,
        session_id: &acp::SessionId,
    ) -> PermissionPosture {
        let sessions = self.sessions.lock().await;
        sessions
            .get(session_id.0.as_ref())
            .map(|live| {
                live.permissions
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .posture
            })
            .unwrap_or_default()
    }

    /// Session confirmation wait budget. Falls back to `ASTER_PERMISSION_ASK_TIMEOUT_SECS`
    /// (default 30 minutes) when the session has no explicit override.
    pub(super) async fn session_confirmation_timeout(
        &self,
        session_id: &acp::SessionId,
    ) -> ConfirmationTimeout {
        let sessions = self.sessions.lock().await;
        sessions
            .get(session_id.0.as_ref())
            .and_then(|live| {
                live.permissions
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .confirmation_timeout
            })
            .unwrap_or_else(ConfirmationTimeout::from_env)
    }

    async fn is_session_allowed_tool(&self, session_id: &acp::SessionId, tool_name: &str) -> bool {
        let sessions = self.sessions.lock().await;
        sessions.get(session_id.0.as_ref()).is_some_and(|live| {
            let state = live
                .permissions
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            state.posture != PermissionPosture::Plan
                && state.session_allowed_tools.contains(tool_name)
        })
    }

    async fn record_session_allowed_tool(&self, session_id: &acp::SessionId, tool_name: &str) {
        let sessions = self.sessions.lock().await;
        if let Some(live) = sessions.get(session_id.0.as_ref()) {
            let mut state = live
                .permissions
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            if state.posture != PermissionPosture::Plan {
                state.session_allowed_tools.insert(tool_name.to_string());
            }
        }
    }

    /// Ask the ACP client (pager) whether a tool may run. Fail closed when no client is wired.
    /// A pager allow is a confirmation fact. Core still projects the admitted policy, and a deny is not executed.
    pub(super) async fn request_tool_permission(
        &self,
        session_id: &acp::SessionId,
        tool_id: &str,
        tool_name: &str,
        args: &serde_json::Value,
        workspace: &std::path::Path,
    ) -> ToolPermissionAnswer {
        // The unattended launch is the operator's standing approval. It must
        // not learn a prefix into the graded workspace either.
        if self.unattended.is_some() {
            return ToolPermissionAnswer::Approved;
        }
        // A rule the user chose "don't ask again" for in this workspace
        // skips the round-trip; see approval_learning for what can match.
        let boundary = ExecutionBoundary::from_tool(tool_name, args);
        if is_session_repeatable_tool(tool_name, boundary)
            && self.is_session_allowed_tool(session_id, tool_name).await
        {
            tracing::debug!(
                tool = tool_name,
                "tool call approved by session allow-always grant"
            );
            return ToolPermissionAnswer::Approved;
        }
        let previously_approved = {
            let ws = workspace.to_path_buf();
            let tool = tool_name.to_string();
            let args_owned = args.clone();
            tokio::task::spawn_blocking(move || {
                crate::approval_learning::is_previously_approved(&ws, &tool, &args_owned)
            })
            .await
            .unwrap_or(false)
        };
        if previously_approved {
            tracing::debug!(tool = tool_name, "tool call approved by a learned rule");
            return ToolPermissionAnswer::Approved;
        }
        let posture = self.session_permission_posture(session_id).await;
        let timeout = self.session_confirmation_timeout(session_id).await;
        let request = permission_ask::tool_permission_ask_with_timeout(
            session_id,
            tool_id,
            tool_name,
            args,
            Some(workspace),
            posture,
            timeout,
        );
        let client = self.client.borrow().clone();
        let Some(client) = client else {
            return ToolPermissionAnswer::ClientUnavailable;
        };
        // P2-10 Permission channel: ledger spans the host HITL, not the hook gate.
        // Duplicate pending ids fail closed here — never open a second host ask
        // that the ledger cannot uniquely own (defect P1).
        let elicitation_id = aster_core::elicitation::permission_id(session_id.0.as_ref(), tool_id);
        if let Err(error) = aster_core::elicitation::begin(
            &elicitation_id,
            aster_core::elicitation::ElicitationChannel::Permission,
        ) {
            tracing::warn!(
                session = %session_id.0,
                tool = tool_name,
                elicitation_id = %elicitation_id,
                ?error,
                "permission elicitation begin refused; denying without a second host ask"
            );
            return ToolPermissionAnswer::Pending;
        }
        let mut elicitation_guard = ElicitationCancelGuard::new(elicitation_id.clone());
        let ask = client.request_permission(request);
        let response = match timeout.as_duration() {
            Some(deadline) => match tokio::time::timeout(deadline, ask).await {
                Ok(result) => result,
                Err(_elapsed) => {
                    // Fail closed: an unanswered ask denies the call instead of
                    // parking the turn forever. Notify the client explicitly so
                    // stale approval buttons are disabled/dismissed with the cause.
                    tracing::warn!(
                        session = %session_id.0,
                        tool = tool_name,
                        timeout_secs = ?timeout.timeout_secs(),
                        "permission ask timed out unanswered; denying"
                    );
                    let _ = aster_core::elicitation::cancel(&elicitation_id);
                    elicitation_guard.disarm();
                    self.emit_confirmation_timed_out(
                        session_id,
                        tool_id,
                        tool_name,
                        timeout.timeout_secs(),
                        "permission_timeout",
                    )
                    .await;
                    return ToolPermissionAnswer::TimedOut;
                }
            },
            None => ask.await,
        };
        match response {
            Ok(response) => {
                let answer = ToolPermissionAnswer::parse(&response);
                let approved = answer == ToolPermissionAnswer::Approved;
                if approved {
                    let answer = match &response.outcome {
                        acp::RequestPermissionOutcome::Selected(selected) => {
                            selected.option_id.0.as_ref()
                        }
                        _ => "approved",
                    };
                    let _ = aster_core::elicitation::resolve(&elicitation_id, answer);
                } else {
                    let _ = aster_core::elicitation::cancel(&elicitation_id);
                }
                elicitation_guard.disarm();
                if approved
                    && permission_response_always(&response)
                    && is_session_repeatable_tool(tool_name, boundary)
                {
                    self.record_session_allowed_tool(session_id, tool_name)
                        .await;
                }
                if approved
                    && permission_response_always(&response)
                    && tool_name == "bash"
                    && matches!(
                        ExecutionBoundary::from_tool(tool_name, args),
                        ExecutionBoundary::SandboxedDefault
                    )
                {
                    let command = args
                        .get("command")
                        .and_then(serde_json::Value::as_str)
                        .unwrap_or_default();
                    let ws = workspace.to_path_buf();
                    let cmd = command.to_string();
                    match tokio::task::spawn_blocking(move || {
                        crate::approval_learning::record_always_allowed_bash(&ws, &cmd)
                    })
                    .await
                    {
                        Ok(Ok(Some(rule))) => tracing::info!(
                            rule = %rule,
                            "learned a bash rule for this workspace"
                        ),
                        Ok(Ok(None)) => {}
                        Ok(Err(error)) => tracing::warn!(
                            %error,
                            "could not persist the allow-always rule; it applies to this call only"
                        ),
                        Err(error) => tracing::warn!(
                            %error,
                            "allow-always rule persistence task failed; it applies to this call only"
                        ),
                    }
                }
                answer
            }
            Err(_) => {
                let _ = aster_core::elicitation::cancel(&elicitation_id);
                elicitation_guard.disarm();
                ToolPermissionAnswer::ClientUnavailable
            }
        }
    }

    /// Ask the same ACP permission channel for a structured answer.
    ///
    /// Options use `RejectOnce` so a YOLO `AllowOnce` drain cannot answer.
    /// Free text with no options stays unanswered; the run remains parked.
    pub(super) async fn request_question_answer(
        &self,
        session_id: &acp::SessionId,
        question_id: &str,
        question: &str,
        options: &[String],
        allow_free_text: bool,
    ) -> Option<String> {
        let timeout = self.session_confirmation_timeout(session_id).await;
        let request = question_permission_request_with_timeout(
            session_id,
            question_id,
            question,
            options,
            allow_free_text,
            timeout,
        )?;
        let client = self.client.borrow().clone();
        let client = client?;
        let ask = client.request_permission(request);
        let response = match timeout.as_duration() {
            Some(deadline) => match tokio::time::timeout(deadline, ask).await {
                Ok(result) => result.ok()?,
                Err(_elapsed) => {
                    // Unanswered: notify the client explicitly before returning
                    // so stale prompts are dismissed with a clear timeout reason.
                    tracing::warn!(
                        session = %session_id.0,
                        question_id = %question_id,
                        timeout_secs = ?timeout.timeout_secs(),
                        "question ask timed out unanswered"
                    );
                    self.emit_confirmation_timed_out(
                        session_id,
                        question_id,
                        "ask_user",
                        timeout.timeout_secs(),
                        "question_timeout",
                    )
                    .await;
                    return None;
                }
            },
            None => ask.await.ok()?,
        };
        // A typed free-text answer rides the followup meta and outranks the
        // choice-row mapping: the selected row only names how the dialog was
        // dismissed, not what the user answered.
        if let Some(text) = followup_message(&response) {
            return Some(text.to_string());
        }
        answer_from_permission_outcome(&response.outcome, options)
    }
}

/// Cancels an open permission elicitation if the awaiting future is dropped
/// before resolving or explicitly cancelling (e.g., turn cancellation).
struct ElicitationCancelGuard {
    id: String,
    armed: bool,
}

impl ElicitationCancelGuard {
    fn new(id: String) -> Self {
        Self { id, armed: true }
    }

    fn disarm(&mut self) {
        self.armed = false;
    }
}

impl Drop for ElicitationCancelGuard {
    fn drop(&mut self) {
        if self.armed {
            let _ = aster_core::elicitation::cancel(&self.id);
        }
    }
}

/// Whether a `request_permission` response grants the tool.
#[cfg(test)]
pub(super) fn permission_response_approved(response: &acp::RequestPermissionResponse) -> bool {
    ToolPermissionAnswer::parse(response) == ToolPermissionAnswer::Approved
}

/// Whether the user answered "don't ask again". Only this answer learns.
pub(super) fn permission_response_always(response: &acp::RequestPermissionResponse) -> bool {
    matches!(
        &response.outcome,
        acp::RequestPermissionOutcome::Selected(selected)
            if selected.option_id.0.as_ref() == "allow-always"
    )
}

/// The free text a user typed into a permission dialog's followup input; the
/// pager attaches it as `followup_message` response meta (its
/// `dispatch_permission_followup` path). Trimmed; empty/absent yields `None`.
pub(super) fn followup_message(response: &acp::RequestPermissionResponse) -> Option<&str> {
    response
        .meta
        .as_ref()
        .and_then(|meta| meta.get("followup_message"))
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|text| !text.is_empty())
}

/// Question choices are not permission grants. `RejectOnce` keeps YOLO from
/// selecting them via its `AllowOnce` drain.
pub(super) fn question_permission_options(options: &[String]) -> Vec<acp::PermissionOption> {
    options
        .iter()
        .enumerate()
        .filter_map(|(index, option)| {
            let text = option.trim();
            if text.is_empty() {
                return None;
            }
            Some(acp::PermissionOption::new(
                acp::PermissionOptionId::new(format!("question-{index}")),
                text.to_string(),
                acp::PermissionOptionKind::RejectOnce,
            ))
        })
        .collect()
}

pub(super) fn claim_question_prompt(
    seen: &mut std::collections::HashSet<String>,
    question_id: &str,
) -> bool {
    seen.insert(question_id.to_string())
}

pub(super) fn question_permission_request(
    session_id: &acp::SessionId,
    question_id: &str,
    question: &str,
    options: &[String],
    allow_free_text: bool,
) -> Option<acp::RequestPermissionRequest> {
    question_permission_request_with_timeout(
        session_id,
        question_id,
        question,
        options,
        allow_free_text,
        ConfirmationTimeout::from_env(),
    )
}

pub(super) fn question_permission_request_with_timeout(
    session_id: &acp::SessionId,
    question_id: &str,
    question: &str,
    options: &[String],
    allow_free_text: bool,
    timeout: ConfirmationTimeout,
) -> Option<acp::RequestPermissionRequest> {
    let mut choices = question_permission_options(options);
    if choices.is_empty() {
        // A free-text-only ask still needs a dialog to type into: one row
        // that carries no answer of its own (its index maps past the empty
        // options list in `answer_from_permission_outcome`, so a bare Enter
        // resolves the dialog without fabricating an answer).
        if !allow_free_text {
            return None;
        }
        choices = vec![acp::PermissionOption::new(
            acp::PermissionOptionId::new("question-0"),
            "Answer in text".to_owned(),
            acp::PermissionOptionKind::RejectOnce,
        )];
    }
    Some(
        acp::RequestPermissionRequest::new(
            session_id.clone(),
            acp::ToolCallUpdate::new(
                acp::ToolCallId::new(question_id),
                acp::ToolCallUpdateFields::new()
                    .title(question.to_string())
                    .kind(acp::ToolKind::Other)
                    .status(acp::ToolCallStatus::Pending),
            ),
            choices,
        )
        // The marker lets a client render choices by name (they all ride the
        // RejectOnce kind) and offer the free-text row only when allowed.
        .meta(
            serde_json::json!({
                QUESTION_META_KEY: {
                    "allowFreeText": allow_free_text,
                    "hasChoices": question_has_choices(options),
                },
                CONFIRMATION_TIMEOUT_META_KEY: timeout.meta_value(),
            })
            .as_object()
            .cloned(),
        ),
    )
}

/// A choice opens the permission dialog. Blank options do not.
pub(super) fn question_has_choices(options: &[String]) -> bool {
    options.iter().any(|option| !option.trim().is_empty())
}

/// How long an `request_permission` ask may park before the agent fails
/// closed. Default 30 minutes (the same budget `ask_user` gives an
/// unanswered questionnaire); `ASTER_PERMISSION_ASK_TIMEOUT_SECS`
/// overrides, `0` disables the bound entirely.
pub(super) fn ask_deadline() -> std::time::Duration {
    match ConfirmationTimeout::from_env() {
        ConfirmationTimeout::Never => std::time::Duration::from_secs(u64::MAX),
        ConfirmationTimeout::Seconds(secs) => std::time::Duration::from_secs(secs),
    }
}

pub(super) fn answer_from_permission_outcome(
    outcome: &acp::RequestPermissionOutcome,
    options: &[String],
) -> Option<String> {
    let acp::RequestPermissionOutcome::Selected(selected) = outcome else {
        return None;
    };
    let index = selected
        .option_id
        .0
        .as_ref()
        .strip_prefix("question-")?
        .parse::<usize>()
        .ok()?;
    let text = options.get(index)?.trim();
    if text.is_empty() {
        None
    } else {
        Some(text.to_string())
    }
}

#[cfg(test)]
mod execution_boundary_tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn bash_sandbox_permissions_select_the_closed_execution_boundary() {
        assert_eq!(
            ExecutionBoundary::from_tool("bash", &json!({"command": "ls"})),
            ExecutionBoundary::SandboxedDefault
        );
        assert_eq!(
            ExecutionBoundary::from_tool(
                "bash",
                &json!({"command": "ls", "sandbox_permissions": "use_default"})
            ),
            ExecutionBoundary::SandboxedDefault
        );
        assert_eq!(
            ExecutionBoundary::from_tool(
                "bash",
                &json!({
                    "command": "docker ps",
                    "sandbox_permissions": "require_escalated",
                    "justification": "needs docker socket"
                })
            ),
            ExecutionBoundary::HostEscalation
        );
        assert_eq!(
            ExecutionBoundary::from_tool(
                "bash",
                &json!({
                    "command": "curl https://example.com",
                    "sandbox_permissions": "request_network_grant",
                    "network_grant": {"host": "example.com", "port": 443}
                })
            ),
            ExecutionBoundary::NetworkGrant
        );
        assert_eq!(
            ExecutionBoundary::from_tool("write", &json!({"path": "a.rs"})),
            ExecutionBoundary::Other
        );
    }

    #[test]
    fn dropping_elicitation_cancel_guard_releases_pending_id() {
        let id = aster_core::elicitation::permission_id("drop-guard-session", "drop-guard-tool");
        aster_core::elicitation::begin(
            &id,
            aster_core::elicitation::ElicitationChannel::Permission,
        )
        .expect("begin elicitation");
        {
            let _guard = ElicitationCancelGuard::new(id.clone());
        }
        let record = aster_core::elicitation::get(&id).expect("record present");
        assert_eq!(
            record.phase,
            aster_core::elicitation::ElicitationPhase::Cancelled
        );
        // Re-opening the same id must succeed once the dropped ask is cancelled.
        let reopened = aster_core::elicitation::begin(
            &id,
            aster_core::elicitation::ElicitationChannel::Permission,
        )
        .expect("reopen after guard drop");
        assert_eq!(
            reopened.phase,
            aster_core::elicitation::ElicitationPhase::Pending
        );
        let _ = aster_core::elicitation::cancel(&id);
    }

    #[test]
    fn permission_ask_discloses_host_and_network_boundaries_without_allow_always() {
        let session_id = acp::SessionId::new("s");
        let host = tool_permission_ask(
            &session_id,
            "t1",
            "bash",
            &json!({
                "command": "docker ps",
                "sandbox_permissions": "require_escalated",
                "justification": "needs docker"
            }),
            None,
            PermissionPosture::Default,
        );
        assert_eq!(host.tool_call.fields.title.as_deref(), Some("bash (host)"));
        let host_why = permission_content_text(&host);
        assert!(
            host_why.contains("local host without sandbox isolation"),
            "{host_why}"
        );
        assert_eq!(host.options[0].name, "Yes, run on host");
        assert!(host
            .options
            .iter()
            .all(|option| option.kind != acp::PermissionOptionKind::AllowAlways));

        let network = tool_permission_ask(
            &session_id,
            "t2",
            "bash",
            &json!({
                "command": "curl https://crates.io",
                "sandbox_permissions": "request_network_grant",
                "network_grant": {"host": "crates.io", "port": 443}
            }),
            None,
            PermissionPosture::Auto,
        );
        assert_eq!(
            network.tool_call.fields.title.as_deref(),
            Some("bash (network grant)")
        );
        let network_why = permission_content_text(&network);
        assert!(
            network_why.contains("exactly one approved network origin"),
            "{network_why}"
        );
        assert!(
            network_why.contains("origin crates.io:443"),
            "{network_why}"
        );
        assert_eq!(network.options[0].name, "Yes, allow this network origin");
        assert!(network
            .options
            .iter()
            .all(|option| option.kind != acp::PermissionOptionKind::AllowAlways));
    }

    #[test]
    fn sandboxed_learnable_bash_still_offers_allow_always() {
        let session_id = acp::SessionId::new("s");
        let request = tool_permission_ask(
            &session_id,
            "t3",
            "bash",
            &json!({"command": "git status --short"}),
            None,
            PermissionPosture::Default,
        );
        let why = permission_content_text(&request);
        assert!(
            why.contains("workspace sandbox (no host or open network)"),
            "{why}"
        );
        assert_eq!(request.options[0].name, "Yes, proceed");
        assert!(request
            .options
            .iter()
            .any(|option| option.kind == acp::PermissionOptionKind::AllowAlways));
    }

    #[test]
    fn posture_maps_onto_the_interactive_approval_closed_set() {
        assert_eq!(
            interactive_mode_for_posture(PermissionPosture::Default),
            InteractiveApprovalMode::Default
        );
        assert_eq!(
            interactive_mode_for_posture(PermissionPosture::Plan),
            InteractiveApprovalMode::Plan
        );
        assert_eq!(
            interactive_mode_for_posture(PermissionPosture::Auto),
            InteractiveApprovalMode::Auto
        );
        assert_eq!(
            interactive_mode_for_posture(PermissionPosture::Yolo),
            InteractiveApprovalMode::Force
        );
    }

    #[test]
    fn confirmation_timeout_wire_parsing_and_metadata_fail_closed() {
        assert_eq!(
            ConfirmationTimeout::from_wire_value(&json!(0)).unwrap(),
            ConfirmationTimeout::Never
        );
        assert_eq!(
            ConfirmationTimeout::from_wire_value(&json!(null)).unwrap(),
            ConfirmationTimeout::Never
        );
        assert_eq!(
            ConfirmationTimeout::from_wire_value(&json!(1800)).unwrap(),
            ConfirmationTimeout::Seconds(1800)
        );
        assert_eq!(
            ConfirmationTimeout::from_wire_value(&json!(14_400)).unwrap(),
            ConfirmationTimeout::Seconds(14_400)
        );
        assert_eq!(
            ConfirmationTimeout::Never.policy_timeout_ms(),
            aster_core::ask_user::NO_INTERACTIVE_WAIT_TIMEOUT_MS
        );
        assert_eq!(ConfirmationTimeout::Never.as_duration(), None);
        assert_eq!(
            ConfirmationTimeout::Never.meta_value(),
            json!({"timeoutSecs": null, "neverExpires": true})
        );
        assert_eq!(
            ConfirmationTimeout::Seconds(3600).meta_value(),
            json!({"timeoutSecs": 3600, "neverExpires": false})
        );
        for invalid in [json!(-1), json!(1.5), json!("30m"), json!(true), json!([])] {
            assert!(
                ConfirmationTimeout::from_wire_value(&invalid).is_err(),
                "must reject invalid wire timeout {invalid}"
            );
        }
        assert_eq!(format_timeout_duration(1800), "30 minutes");
        assert_eq!(format_timeout_duration(3600), "1 hour");
        assert_eq!(format_timeout_duration(14_400), "4 hours");
        assert_eq!(format_timeout_duration(90), "1m 30s");
        assert_eq!(format_timeout_duration(1), "1 second");
    }

    #[test]
    fn permission_and_question_asks_carry_authoritative_timeout_meta() {
        let session_id = acp::SessionId::new("s-meta");
        let ask = tool_permission_ask_with_timeout(
            &session_id,
            "t-meta",
            "bash",
            &json!({"command": "echo hi"}),
            None,
            PermissionPosture::Default,
            ConfirmationTimeout::Seconds(14_400),
        );
        assert_eq!(
            ask.meta
                .as_ref()
                .and_then(|meta| meta.get(CONFIRMATION_TIMEOUT_META_KEY)),
            Some(&json!({"timeoutSecs": 14_400, "neverExpires": false}))
        );

        let never_q = question_permission_request_with_timeout(
            &session_id,
            "q-never",
            "Proceed?",
            &["yes".to_string()],
            false,
            ConfirmationTimeout::Never,
        )
        .expect("question request");
        assert_eq!(
            never_q
                .meta
                .as_ref()
                .and_then(|meta| meta.get(CONFIRMATION_TIMEOUT_META_KEY)),
            Some(&json!({"timeoutSecs": null, "neverExpires": true}))
        );
    }

    #[test]
    fn batch_and_workspace_mutations_offer_session_allow_always_while_escalated_bash_does_not() {
        let session_id = acp::SessionId::new("s-batch-always");
        for tool in ["batch", "write", "edit", "patch", "office_file"] {
            let ask = tool_permission_ask(
                &session_id,
                "t-repeat",
                tool,
                &json!({"invocations": [{"tool": "write", "args": {"file_path": "a.txt", "content": "hi"}}]}),
                None,
                PermissionPosture::Default,
            );
            assert!(
                ask.options.iter().any(|opt| {
                    opt.option_id.0.as_ref() == "allow-always"
                        && opt.kind == acp::PermissionOptionKind::AllowAlways
                }),
                "{tool} must offer allow-always option"
            );
        }
        // Host escalation and network grants must never offer allow-always.
        for args in [
            json!({"command": "git status", "sandbox_permissions": "require_escalated"}),
            json!({"command": "curl https://example.com", "sandbox_permissions": "request_network_grant"}),
        ] {
            let ask = tool_permission_ask(
                &session_id,
                "t-esc",
                "bash",
                &args,
                None,
                PermissionPosture::Auto,
            );
            assert!(
                !ask.options
                    .iter()
                    .any(|opt| opt.kind == acp::PermissionOptionKind::AllowAlways),
                "escalated/network bash must not offer allow-always: {args}"
            );
        }
    }

    fn permission_content_text(request: &acp::RequestPermissionRequest) -> String {
        let content = request
            .tool_call
            .fields
            .content
            .as_ref()
            .expect("permission content");
        content
            .iter()
            .filter_map(|block| match block {
                acp::ToolCallContent::Content(block) => match &block.content {
                    acp::ContentBlock::Text(text) => Some(text.text.as_str()),
                    _ => None,
                },
                _ => None,
            })
            .collect::<Vec<_>>()
            .join("\n")
    }
}
