//! Tool results as facts, tool admission, and the model decision for one response.

use super::*;
use crate::completion_attestor::ModelVerificationPreview;
use serde::Deserialize;

pub(super) const FACT_TOOL_RESULT_KIND: &str = "aster.fact_tool_result";

#[derive(serde::Serialize, serde::Deserialize)]
pub(super) struct FactToolResultEnvelope {
    pub(super) kind: String,
    pub(super) text: String,
    pub(super) is_error: bool,
    #[serde(default)]
    pub(super) images: Vec<FactToolImage>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) exit_code: Option<i32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) outcome: Option<aster_effect::ToolExecutionOutcome>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) workspace_child: Option<String>,
    #[serde(default)]
    pub(super) observation_incomplete: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) metadata: Option<serde_json::Value>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    /// Captured by the host before it appends presentation guidance.
    pub(super) observation_digest: Option<String>,
}

#[derive(serde::Serialize, serde::Deserialize)]
pub(super) struct FactToolImage {
    pub(super) media_type: String,
    /// Legacy inline base64. Absent on new writes.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) data: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) path: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) sha256: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) byte_len: Option<usize>,
}

pub(crate) fn exposed_tool_specs(
    catalog: &[ToolDefinition],
    expose: impl Fn(&str) -> bool,
) -> Vec<ToolSpec> {
    catalog
        .iter()
        .filter(|tool| expose(&tool.name))
        .map(|tool| ToolSpec {
            name: tool.name.clone(),
            description: tool.description.clone(),
        })
        .collect()
}

/// Persist tool images under `effect_dir/images/` when provided; otherwise keep
/// legacy inline base64 (tests without a session folder).
pub(super) fn encode_fact_tool_images(
    images: &[crate::llm::Attachment],
    effect_dir: Option<&Path>,
) -> Vec<FactToolImage> {
    images
        .iter()
        .filter_map(|image| {
            if let Some(root) = effect_dir {
                let stored = crate::session_folder::persist_session_image(
                    root,
                    image.data.as_ref(),
                    &image.media_type,
                )
                .ok()?;
                return Some(FactToolImage {
                    media_type: stored.media_type,
                    data: None,
                    path: Some(stored.path),
                    sha256: Some(stored.sha256),
                    byte_len: Some(stored.byte_len),
                });
            }
            Some(FactToolImage {
                media_type: image.media_type.clone(),
                data: Some(base64::Engine::encode(
                    &base64::engine::general_purpose::STANDARD,
                    image.data.as_ref(),
                )),
                path: None,
                sha256: None,
                byte_len: Some(image.data.len()),
            })
        })
        .collect()
}

pub(super) fn attachments_from_fact_tool_images(
    images: &[FactToolImage],
    effect_dir: Option<&Path>,
    load_pixels: bool,
) -> (Vec<crate::llm::Attachment>, Vec<String>) {
    let mut attachments = Vec::new();
    let mut stubs = Vec::new();
    for image in images {
        let digest = image
            .sha256
            .as_deref()
            .or(image.path.as_deref())
            .unwrap_or("unknown");
        let len = image
            .byte_len
            .map(|n| n.to_string())
            .unwrap_or_else(|| "?".into());
        if !load_pixels {
            stubs.push(format!(
                "[tool image retained: sha256={digest} media={} bytes={len}; pixels omitted after later model activity]",
                image.media_type
            ));
            continue;
        }
        if let Some(path) = image.path.as_deref() {
            if let Some(root) = effect_dir {
                if let Ok(bytes) = crate::session_folder::load_session_image(root, path) {
                    attachments.push(crate::llm::Attachment::new(bytes, image.media_type.clone()));
                    continue;
                }
            }
            stubs.push(format!(
                "[tool image unavailable: path={path} media={}]",
                image.media_type
            ));
            continue;
        }
        let Some(data) = image.data.as_deref() else {
            continue;
        };
        let Ok(bytes) =
            base64::Engine::decode(&base64::engine::general_purpose::STANDARD, data.as_bytes())
        else {
            continue;
        };
        if bytes.is_empty() {
            continue;
        }
        attachments.push(crate::llm::Attachment::new(bytes, image.media_type.clone()));
    }
    (attachments, stubs)
}

pub(super) fn fact_tool_runner_value(
    output: &str,
    is_error: bool,
    images: &[crate::llm::Attachment],
    effect_dir: Option<&Path>,
) -> serde_json::Value {
    if !is_error && images.is_empty() {
        return serde_json::Value::String(output.to_string());
    }
    let envelope = FactToolResultEnvelope {
        kind: FACT_TOOL_RESULT_KIND.to_string(),
        text: output.to_string(),
        is_error,
        images: encode_fact_tool_images(images, effect_dir),
        exit_code: None,
        outcome: None,
        workspace_child: None,
        observation_incomplete: false,
        metadata: None,
        observation_digest: None,
    };
    match serde_json::to_string(&envelope) {
        Ok(encoded) => serde_json::Value::String(encoded),
        Err(_) => serde_json::Value::String(output.to_string()),
    }
}

pub(super) fn decode_fact_tool_result(body: &str) -> Option<FactToolResultEnvelope> {
    let value: serde_json::Value = serde_json::from_str(body).ok()?;
    if value.get("kind").and_then(|kind| kind.as_str()) != Some(FACT_TOOL_RESULT_KIND) {
        return None;
    }
    FactToolResultEnvelope::deserialize(&value).ok()
}

pub(super) fn message_from_folded_tool(
    id: &str,
    body: &str,
    folded_error: bool,
    effect_dir: Option<&Path>,
    load_pixels: bool,
) -> Message {
    let Some(envelope) = decode_fact_tool_result(body) else {
        return Message::tool_result(id, body, folded_error);
    };
    message_from_fact_tool_result(id, envelope, folded_error, effect_dir, load_pixels)
}

pub(super) fn message_from_fact_tool_result(
    id: &str,
    envelope: FactToolResultEnvelope,
    folded_error: bool,
    effect_dir: Option<&Path>,
    load_pixels: bool,
) -> Message {
    let is_error = folded_error || envelope.is_error;
    let (images, stubs) =
        attachments_from_fact_tool_images(&envelope.images, effect_dir, load_pixels);
    let stream_text = envelope
        .metadata
        .as_ref()
        .and_then(|metadata| metadata.get("shell_output_streams"))
        .and_then(|streams| crate::tools::builtin::bash::output_streams::split(&envelope.text, streams))
        .map(|(stdout, stderr)| {
            format!(
                "Captured stdout ({} UTF-8 bytes):\n{stdout}\nCaptured stderr ({} UTF-8 bytes):\n{stderr}",
                stdout.len(), stderr.len()
            )
        });
    let mut text = stream_text.unwrap_or_else(|| envelope.text.clone());
    if !stubs.is_empty() {
        text.push('\n');
        text.push_str(&stubs.join("\n"));
    }
    message_from_tool_observation(id, &text, is_error, &images, envelope.exit_code)
}

/// Project current host guidance beside the latest observation, without
/// changing original tool bytes, trust, or the cached system prefix.
pub(super) fn apply_verification_context(
    messages: &mut [Message],
    system: &mut Option<String>,
    preview: ModelVerificationPreview,
    bash_refused: bool,
) {
    let result = messages
        .last_mut()
        .and_then(|message| match message.content.last_mut() {
            Some(crate::llm::ContentBlock::ToolResult { content, .. }) => Some(content),
            _ => None,
        });
    let context = match preview {
        ModelVerificationPreview::DiskContentVerified if result.is_some() =>
            "[host verification state]\nThe current workspace changes are verified. The host already read back the changed files and matched the on-disk state to the recorded effects. Reuse this evidence for persistence. Perform separately requested checks as specified. Run exact commands unchanged without adding other operations. Read again for requested or missing content or after later changes. Deliver the requested answer when ready.".to_string(),
        ModelVerificationPreview::DiskContentVerified => return,
        ModelVerificationPreview::Verified if result.is_some() =>
            "[host verification state]\nThe current workspace changes are verified. If the existing evidence satisfies the request, report the requested result now. Use tools for remaining requested work. Further edits invalidate this verification.".to_string(),
        ModelVerificationPreview::Verified => return,
        ModelVerificationPreview::Unverified(error) => error.model_context(bash_refused),
    };
    if let Some(content) = result {
        match content {
            crate::llm::ToolResultContentField::Text(text) => {
                text.push_str("\n\n");
                text.push_str(&context);
            }
            crate::llm::ToolResultContentField::Blocks(blocks) => {
                blocks.push(crate::llm::ToolResultContent::Text { text: context });
            }
        }
        return;
    }
    let system = system.get_or_insert_with(String::new);
    system.push_str("\n\n");
    system.push_str(&context);
}

pub(super) fn message_from_tool_observation(
    id: &str,
    body: &str,
    is_error: bool,
    images: &[crate::llm::Attachment],
    exit_code: Option<i32>,
) -> Message {
    let text = match exit_code {
        Some(code) => format!("Tool exit code: {code}\n{body}"),
        None => body.to_owned(),
    };
    if images.is_empty() {
        Message::tool_result(id, &text, is_error)
    } else {
        Message::tool_result_with_images(id, &text, images, is_error)
    }
}

pub(super) fn definitions_for(
    catalog: &[ToolDefinition],
    specs: &[ToolSpec],
) -> Vec<ToolDefinition> {
    specs
        .iter()
        .map(|spec| {
            catalog
                .iter()
                .find(|tool| tool.name == spec.name)
                .cloned()
                .unwrap_or(ToolDefinition {
                    name: spec.name.clone(),
                    description: spec.description.clone(),
                    parameters: serde_json::json!({
                        "type": "object",
                        "additionalProperties": true
                    }),
                })
        })
        .collect()
}

/// Once the latest folded message is a verified tool result, that completion
/// does not need another provider call. A later `user.message` still does.
/// A narrative allow still calls the model so the answer can use the tool output.
pub(super) fn verified_turn_text(surface: &SessionSurface, messages: &[String]) -> Option<String> {
    if surface.agent.requires_assistant_final_response() {
        // Verification authorizes completion of effects, not delivery of
        // the user's requested answer. The final model response still goes
        // through the same identity/effect/completion gates below.
        return None;
    }
    let last_is_tool = messages
        .last()
        .is_some_and(|line| split_folded_message(line).0 == "tool");
    if !last_is_tool {
        return None;
    }
    let ledger = surface
        .ledger
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .clone();
    let reports = surface
        .reports
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .clone();
    match surface.agent.fact_completion_gate(&ledger, &reports) {
        crate::harness_loop::CompletionGate::Allow(
            crate::harness_loop::CompletionTerminal::Verified { .. }
            | crate::harness_loop::CompletionTerminal::Waived { .. },
        ) => Some("completed".into()),
        _ => None,
    }
}

pub(super) fn latest_user_text(messages: &[String]) -> String {
    // Only `user\n` lines are the human turn. Assistant and tool lines share
    // the log, and treating them as user text would switch the reply language
    // to whatever language the model just wrote.
    messages
        .iter()
        .rev()
        .find_map(|text| text.strip_prefix("user\n").map(str::to_owned))
        .unwrap_or_default()
}

pub(super) fn split_folded_message(text: &str) -> (&str, String) {
    if let Some(body) = text.strip_prefix("user\n") {
        ("user", body.to_string())
    } else if let Some(body) = text.strip_prefix("tool-error\n") {
        ("tool-error", body.to_string())
    } else if let Some(body) = text.strip_prefix("tool\n") {
        ("tool", body.to_string())
    } else if let Some(body) = text.strip_prefix("assistant\n") {
        ("assistant", body.to_string())
    } else {
        ("user", text.to_string())
    }
}

pub(super) fn question_from_call(call: &crate::llm::ToolCall) -> ModelDecision {
    let question = call
        .args
        .get("question")
        .and_then(serde_json::Value::as_str)
        .unwrap_or("")
        .to_string();
    let options = call
        .args
        .get("options")
        .and_then(serde_json::Value::as_array)
        .map(|items| {
            items
                .iter()
                .filter_map(|item| item.as_str().map(str::to_string))
                .collect()
        })
        .unwrap_or_default();
    let allow_free_text = call
        .args
        .get("allow_free_text")
        .and_then(serde_json::Value::as_bool)
        .unwrap_or(false);
    ModelDecision::Question {
        question_id: if call.id.is_empty() {
            "ask".into()
        } else {
            call.id.clone()
        },
        question,
        allow_free_text,
        options,
    }
}

/// Project one tool through the admitted policy. Deny does not run `execute`.
///
/// Ask does not run it either: the fact log parks until a confirmation fact.
/// Allow is the only decision that calls `execute`.
pub fn admit_tool_call<T>(
    policy: &PermissionPolicy,
    tool_name: &str,
    args: &serde_json::Value,
    execute: impl FnOnce() -> T,
) -> std::result::Result<T, PermissionDecision> {
    let decision = execution_permission(policy, None, tool_name, args);
    if decision != PermissionDecision::Allow {
        return Err(decision);
    }
    Ok(execute())
}

/// Allow, deny, or ask for one tool call.
///
/// A policy deny is final. A policy allow, including a YOLO lane, runs the
/// tool. When the policy asks, the checker may still deny (a plan-mode
/// guardrail over a default policy) or quiet a read. It must not quiet a
/// command or file change: 逐次确认 and 智能授权 stay on Ask for those.
pub(crate) fn execution_permission(
    policy: &PermissionPolicy,
    checker: Option<&dyn crate::permissions::PermissionChecker>,
    name: &str,
    args: &serde_json::Value,
) -> PermissionDecision {
    evaluate_execution_permission(policy, checker, name, args).decision()
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum PermissionEvaluation {
    Allow,
    Ask,
    PolicyDenied,
    HostCheckerDenied(&'static str),
    ChildCheckerDenied,
    ChildConfirmationUnavailable,
}

impl PermissionEvaluation {
    pub(super) fn decision(self) -> PermissionDecision {
        match self {
            Self::Allow => PermissionDecision::Allow,
            Self::Ask => PermissionDecision::Ask,
            Self::PolicyDenied
            | Self::HostCheckerDenied(_)
            | Self::ChildCheckerDenied
            | Self::ChildConfirmationUnavailable => PermissionDecision::Deny,
        }
    }

    pub(super) fn denial_reason(self) -> Option<&'static str> {
        match self {
            Self::Allow | Self::Ask => None,
            Self::PolicyDenied => Some("policy_denied"),
            Self::HostCheckerDenied(code) => Some(code),
            Self::ChildCheckerDenied => Some("child_checker_denied"),
            Self::ChildConfirmationUnavailable => Some("child_confirmation_unavailable"),
        }
    }
}

fn evaluate_execution_permission(
    policy: &PermissionPolicy,
    checker: Option<&dyn crate::permissions::PermissionChecker>,
    name: &str,
    args: &serde_json::Value,
) -> PermissionEvaluation {
    let policy_decision = policy.check(name, args);
    if policy_decision == PermissionDecision::Deny {
        return PermissionEvaluation::PolicyDenied;
    }
    let ceiling = checker.map_or(policy_decision, |checker| checker.check(name, args));
    if ceiling == PermissionDecision::Deny {
        let code = checker
            .and_then(|checker| checker.denial_code(name, args))
            .unwrap_or("host_checker_denied");
        return PermissionEvaluation::HostCheckerDenied(code);
    }
    if policy_decision == PermissionDecision::Allow
        || (ceiling == PermissionDecision::Allow && !side_effect_tool(name))
    {
        PermissionEvaluation::Allow
    } else {
        PermissionEvaluation::Ask
    }
}

/// The decision for one call in the run driven by `agent`.
///
/// A `task` or `skill` child decides through its composed checker alone: it
/// already holds the parent boundary and the child's own narrowing, so the
/// child's policy cannot widen it. An Ask there with no confirmation
/// provider is a denial (`deny_on_ask`), never a silent run.
pub(super) fn run_permission(
    policy: &PermissionPolicy,
    checker: Option<&dyn crate::permissions::PermissionChecker>,
    agent: Option<&crate::agent::AgentLoop>,
    name: &str,
    args: &serde_json::Value,
) -> PermissionDecision {
    evaluate_run_permission(policy, checker, agent, name, args).decision()
}

pub(super) fn evaluate_run_permission(
    policy: &PermissionPolicy,
    checker: Option<&dyn crate::permissions::PermissionChecker>,
    agent: Option<&crate::agent::AgentLoop>,
    name: &str,
    args: &serde_json::Value,
) -> PermissionEvaluation {
    let Some(agent) = agent.filter(|agent| agent.is_child_run()) else {
        return evaluate_execution_permission(policy, checker, name, args);
    };
    match checker.map_or(PermissionDecision::Ask, |checker| checker.check(name, args)) {
        PermissionDecision::Allow => PermissionEvaluation::Allow,
        PermissionDecision::Ask if agent.confirmation_provider().is_none() => {
            PermissionEvaluation::ChildConfirmationUnavailable
        }
        PermissionDecision::Ask => PermissionEvaluation::Ask,
        PermissionDecision::Deny => PermissionEvaluation::ChildCheckerDenied,
    }
}

/// Commands and file changes. A guardrail that allows "routine" calls must
/// not skip the confirmation the posture already asked for.
pub(super) fn side_effect_tool(name: &str) -> bool {
    matches!(
        name,
        "bash"
            | "shell"
            | "execute"
            | "write"
            | "edit"
            | "multiedit"
            | "delete"
            | "move"
            | "download"
            | "office_file"
            | "apply_patch"
            | "task"
            | "parallel_task"
    )
}

pub(super) fn skill_denial(
    agent: &crate::agent::AgentLoop,
    name: &str,
) -> Option<(String, String)> {
    agent.skill_restriction_denial(name)
}

pub(super) fn unresolved_effect_blocks_tool(
    ledger: &std::sync::Mutex<crate::harness_loop::MutationLedger>,
    registry: &crate::tools::ToolRegistry,
    name: &str,
    args: &serde_json::Value,
) -> bool {
    let has_uncertainty = ledger
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .has_uncertain_tool_invocations();
    has_uncertainty
        && !registry
            .capabilities(name, args)
            .is_some_and(|capabilities| capabilities.read_only)
}

pub(super) async fn confirmation_parked(
    policy: &PermissionPolicy,
    surface: Option<&SessionSurface>,
    name: &str,
    args: &serde_json::Value,
) -> bool {
    if let Some(surface) = surface {
        if skill_denial(&surface.agent, name).is_some()
            || unresolved_effect_blocks_tool(
                &surface.ledger,
                surface.agent.tool_executor_handle().registry(),
                name,
                args,
            )
        {
            return false;
        }
    }
    let checker = surface.and_then(|surface| surface.agent.permission_checker());
    let checker = checker.as_deref();
    let agent = surface.map(|surface| &surface.agent);
    if run_permission(policy, checker, agent, name, args) != PermissionDecision::Ask {
        return false;
    }
    // Invalid model input must reach the schema receipt without consuming human approval.
    if surface.is_some_and(|surface| {
        surface
            .agent
            .tool_executor_handle()
            .registry()
            .validate_arguments(name, args)
            .is_err()
    }) {
        return false;
    }
    // A command the sandbox will not start cannot be authorized by waiting.
    if surface
        .and_then(|surface| surface.agent.execution_unavailable(name, args))
        .is_some()
    {
        return false;
    }
    match surface.and_then(|surface| surface.confirmation.as_ref()) {
        Some(manager) => match surface {
            Some(surface) => tokio::select! {
                biased;
                _ = surface.cancel.cancelled() => false,
                required = manager.requires_confirmation_for(name, args) => required,
            },
            None => true,
        },
        // A bare fact run still parks on Ask. A session with no confirmation
        // manager has HITL disabled and runs the tool.
        None => surface.is_none(),
    }
}

/// Structured calls win. A text-only turn can still be a tool call when the
/// provider wrote the invocation as DSML or another leaked protocol, including
/// a reasoning channel with no normal content.
pub(super) fn leaked_model_calls(
    response: &LlmResponse,
) -> Vec<(String, String, serde_json::Value)> {
    let mut calls = crate::llm::recover_leaked_tool_calls(&response.text());
    if calls.is_empty() {
        if let Some(reasoning) = response
            .message
            .reasoning_content
            .as_deref()
            .filter(|text| !text.is_empty())
        {
            calls = crate::llm::recover_leaked_tool_calls(reasoning);
        }
    }
    calls
}

pub(super) fn tool_attempt_in_text_only_response(response: &LlmResponse) -> bool {
    let text = response.text();
    !response.tool_calls().is_empty()
        || crate::llm::has_unquoted_tool_call(&text)
        || (text.trim().is_empty()
            && response
                .message
                .reasoning_content
                .as_deref()
                .is_some_and(crate::llm::has_unquoted_tool_call))
}

pub(super) fn budget_denied_tool_call(response: &LlmResponse) -> Option<ToolCall> {
    let (mut id, name) = response
        .message
        .content
        .iter()
        .find_map(|block| match block {
            crate::llm::ContentBlock::ToolUse { id, name, .. } => Some((id.clone(), name.clone())),
            _ => None,
        })
        .or_else(|| {
            leaked_model_calls(response)
                .into_iter()
                .next()
                .map(|(id, name, _)| (id, name))
        })?;
    if id.is_empty() {
        id = "tool".into();
    }
    let name = if crate::llm::malformed_tool_name_reason(&name).is_some() {
        crate::llm::INVALID_TOOL_NAME_SENTINEL.to_string()
    } else {
        name
    };
    Some(ToolCall {
        id,
        name,
        args: serde_json::json!({}),
        needs_confirmation: false,
        text: None,
        reasoning: None,
    })
}

fn ask_user_call_is_valid(args: &serde_json::Value) -> bool {
    let valid_question = args
        .get("question")
        .and_then(serde_json::Value::as_str)
        .is_some_and(|question| !question.trim().is_empty());
    let valid_options = args
        .get("options")
        .and_then(serde_json::Value::as_array)
        .is_none_or(|items| items.len() <= ask_user::MAX_OPTIONS);
    valid_question && valid_options
}

#[cfg_attr(not(test), allow(dead_code))]
pub(super) async fn decision_from_response(
    response: &LlmResponse,
    policy: &PermissionPolicy,
    surface: Option<&SessionSurface>,
) -> ModelDecision {
    let run_id = surface.and_then(|surface| surface.run_id.as_deref());
    decision_from_response_for_run(response, policy, surface, run_id).await
}

pub(super) async fn decision_from_response_for_run(
    response: &LlmResponse,
    policy: &PermissionPolicy,
    surface: Option<&SessionSurface>,
    ask_user_run_id: Option<&str>,
) -> ModelDecision {
    let structured: Vec<(String, String, serde_json::Value)> = response
        .tool_calls()
        .into_iter()
        .map(|call| (call.id, call.name, call.args))
        .collect();
    let calls = if structured.is_empty() {
        leaked_model_calls(response)
    } else {
        structured
    };
    let host_owned_tools =
        surface.is_some_and(|surface| surface.agent.tool_executor_handle().host_owned_tools());
    // Once the per-run question budget is exhausted (or if the call arguments
    // are malformed), let `ask_user` run through `AskUserTool` so it returns a
    // recoverable `ToolOutput::error` instead of aborting the turn in
    // `CappedCompletion` with a fatal defect.
    let ask_user_exhausted = ask_user_run_id.is_some_and(ask_user::budget_exhausted);
    if !host_owned_tools && !ask_user_exhausted {
        if let Some((id, name, args)) = calls
            .iter()
            .find(|call| call.1 == "ask_user" && ask_user_call_is_valid(&call.2))
        {
            // Further tools must be selected with the answer in context.
            return question_from_call(&crate::llm::ToolCall {
                id: id.clone(),
                name: name.clone(),
                args: args.clone(),
            });
        }
    }
    let text = crate::llm::strip_leaked_tool_protocol(&response.text());
    let text = if text.trim().is_empty() {
        None
    } else {
        Some(text)
    };
    let reasoning = response
        .message
        .reasoning_content
        .as_ref()
        .map(|text| crate::llm::strip_leaked_tool_protocol(text))
        .filter(|text| !text.trim().is_empty());
    let mut tools = Vec::new();
    let mut approval_ids = std::collections::HashMap::new();
    for (id, name, args) in calls {
        let (name, args) = crate::llm::quarantine_tool_call(name, args);
        let needs_confirmation = if name == crate::llm::INVALID_TOOL_NAME_SENTINEL
            || (!host_owned_tools
                && name == "ask_user"
                && (ask_user_exhausted || !ask_user_call_is_valid(&args)))
        {
            false
        } else {
            confirmation_parked(policy, surface, &name, &args).await
        };
        // A provider can reuse IDs; host consent must name one original invocation.
        // Hosts that own the entire tool surface preserve canonical provider call IDs.
        let id = if !host_owned_tools
            && surface.is_some_and(|surface| {
                surface.confirmation.is_some()
                    && (surface.run_id.is_some() || surface.agent.is_child_run())
            }) {
            approval_ids
                .entry(id)
                .or_insert_with(|| format!("call_{}", uuid::Uuid::new_v4().simple()))
                .clone()
        } else if id.is_empty() {
            "tool".into()
        } else {
            id
        };
        tools.push(ToolCall {
            id,
            needs_confirmation,
            name,
            args,
            text: text.clone(),
            reasoning: reasoning.clone(),
        });
    }
    if let Some(call) = tools.first().cloned() {
        let also = tools.into_iter().skip(1).collect();
        return ModelDecision::Tool { call, also };
    }
    model_text_decision(response, surface)
}

pub(super) fn model_text_decision(
    response: &LlmResponse,
    surface: Option<&SessionSurface>,
) -> ModelDecision {
    // A length-limited final response is a truncated answer, not a finished
    // one: flag it so the settled End names the cut. Exact members of the
    // closed wire set only ("length", "max_tokens") — no substring tuning.
    if let Some(surface) = surface.filter(|_| response.output_truncated()) {
        *surface
            .forced_stop
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner) =
            Some(crate::harness_loop::ForcedStop::ResponseTruncated);
    }
    ModelDecision::Text {
        text: response.text(),
    }
}
