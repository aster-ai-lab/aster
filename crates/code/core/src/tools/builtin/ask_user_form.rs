//! Structured form question. The client renders JSON Render instead of
//! options; the call stays open until the member submits, and the tool result
//! carries the submitted field values as JSON.

use crate::agent::AgentEvent;
use crate::ask_user::{self, AskUserError};
use crate::tools::types::{Tool, ToolCapabilities, ToolContext, ToolOutput};
use anyhow::Result;
use async_trait::async_trait;

pub const USER_FORM_SCHEMA: &str = "aster.code.user-form.v1";
const MAX_FORM_BYTES: usize = aster_form_core::MAX_JSON_RENDER_BYTES;
const FORM_GUIDANCE: &str = r#"JSON string: {"root":"Title","state":{"form":{"name":"","count":1,"ready":false}}} (1–12 ASCII field IDs). Or root, elements (type, props, child IDs), optional state.form. Bind {"$bindState":"/form/name"}, Button action submit. Localize labels. "#;

pub struct AskUserFormTool;

#[async_trait]
impl Tool for AskUserFormTool {
    fn name(&self) -> &str {
        "ask_user_form"
    }

    fn description(&self) -> &str {
        static DESCRIPTION: std::sync::LazyLock<String> = std::sync::LazyLock::new(|| {
            let mut description = FORM_GUIDANCE.to_owned();
            description.push_str(&aster_form_core::json_render_component_catalog().to_string());
            description
        });
        DESCRIPTION.as_str()
    }

    fn parameters(&self) -> serde_json::Value {
        serde_json::json!({
            "type": "object",
            "additionalProperties": false,
            "properties": {
                "form": {
                    "type": "string",
                    "maxLength": MAX_FORM_BYTES
                },
                "prompt": {
                    "type": "string",
                    "description": "One-line context"
                }
            },
            "required": ["form"]
        })
    }

    fn definition(&self) -> crate::llm::ToolDefinition {
        static DESCRIPTION: std::sync::LazyLock<String> = std::sync::LazyLock::new(|| {
            let catalog = aster_form_core::json_render_component_catalog();
            match model_catalog(&catalog) {
                Some(compact) => format!("{FORM_GUIDANCE}{compact}"),
                None => format!("{FORM_GUIDANCE}{catalog}"),
            }
        });
        crate::llm::ToolDefinition {
            name: self.name().to_owned(),
            description: DESCRIPTION.clone(),
            parameters: self.parameters(),
        }
    }

    fn capabilities(&self, _args: &serde_json::Value) -> ToolCapabilities {
        ToolCapabilities {
            read_only: true,
            idempotent: false,
            resumable: false,
            cancellation_safe: true,
            supports_pagination: false,
            max_parallelism: 1,
            output_kind: crate::tools::ToolOutputKind::Structured,
        }
    }

    fn validate_execution_available(
        &self,
        _args: &serde_json::Value,
        ctx: &ToolContext,
    ) -> Result<()> {
        let session_id = ctx.session_id.as_deref().unwrap_or("run");
        let budget_run_id = ctx.run_id().unwrap_or(session_id);
        if ask_user::budget_exhausted(budget_run_id) {
            anyhow::bail!("{}", ask_user::CAP_EXCEEDED_GUIDANCE);
        }
        Ok(())
    }

    async fn execute(&self, args: &serde_json::Value, ctx: &ToolContext) -> Result<ToolOutput> {
        let Some(form) = args.get("form").and_then(|value| value.as_str()) else {
            return Ok(ToolOutput::error("form parameter is required"));
        };
        let prompt = args
            .get("prompt")
            .and_then(|value| value.as_str())
            .unwrap_or("请填写以下表单");
        let form = match prepare_form(form) {
            Ok(spec) => spec,
            Err(message) => return Ok(ToolOutput::error(message)),
        };
        let session_id = ctx.session_id.as_deref().unwrap_or("run");
        let budget_run_id = ctx.run_id().unwrap_or(session_id);
        let question_id = format!("ask-form-{}-{}", session_id, ctx.run_id().unwrap_or("0"));
        let event = match ask_user::begin_on_channel(
            budget_run_id,
            &question_id,
            prompt,
            &[],
            true,
            crate::elicitation::ElicitationChannel::Form,
        ) {
            Ok(event) => event,
            Err(AskUserError::CapExceeded) => {
                return Ok(ToolOutput::error(ask_user::CAP_EXCEEDED_GUIDANCE));
            }
            Err(AskUserError::Invalid(message)) => return Ok(ToolOutput::error(message)),
            Err(AskUserError::ElicitationBusy) => {
                return Ok(ToolOutput::error(
                    "a pending form elicitation already owns this id",
                ));
            }
        };
        let Some(tx) = &ctx.agent_event_tx else {
            let _ = ask_user::cancel(&event.question_id);
            return Ok(ToolOutput::error(
                "interactive form requires an attached host event consumer",
            ));
        };
        if tx
            .send(AgentEvent::UserQuestion {
                question_id: event.question_id.clone(),
                question: event.question.clone(),
                options: event.options.clone(),
                allow_free_text: event.allow_free_text,
                form: Some(form),
            })
            .is_err()
        {
            let _ = ask_user::cancel(&event.question_id);
            return Ok(ToolOutput::error(
                "interactive form receiver is closed; cannot await form submission",
            ));
        }
        let cancel = ctx.cancellation_token();
        let Some(answer) = ask_user::wait_for_answer_for_policy(
            &event.question_id,
            &cancel,
            ctx.run_confirmation_manager.as_ref(),
        )
        .await
        else {
            return Ok(ToolOutput::error(
                "form was cancelled or timed out before it was submitted",
            ));
        };
        let values = match submitted_values(&answer) {
            Ok(values) => values,
            Err(message) => return Ok(ToolOutput::error(message)),
        };
        let content = serde_json::json!({
            "schema": USER_FORM_SCHEMA,
            "question_id": event.question_id,
            "status": "answered",
            "values": values,
            "permission_grant": false,
        })
        .to_string();
        Ok(
            ToolOutput::success(content).with_metadata(serde_json::json!({
                "schema": USER_FORM_SCHEMA,
                "permission_grant": false,
                "wrote_files": false,
            })),
        )
    }
}

fn model_catalog(catalog: &serde_json::Value) -> Option<String> {
    let mut containers = Vec::new();
    let mut leaves = Vec::new();
    for (name, entry) in catalog.as_object()? {
        if entry.as_object()?.len() != 2 {
            return None;
        }
        let props = entry.get("props")?.as_array()?;
        let props = props
            .iter()
            .map(serde_json::Value::as_str)
            .collect::<Option<Vec<_>>>()?;
        let group = if entry.get("children")?.as_bool()? {
            &mut containers
        } else {
            &mut leaves
        };
        group.push(format!("{name}({})", props.join(",")));
    }
    Some(format!(
        "Component(props). Containers (children allowed): {}. Leaves: {}.",
        containers.join(" "),
        leaves.join(" ")
    ))
}

/// The host answers with the submitted values object; JSON `null` means the
/// client could not render the form or the member left it unsubmitted.
fn submitted_values(answer: &str) -> Result<serde_json::Value, String> {
    let value: serde_json::Value = serde_json::from_str(answer)
        .map_err(|_| "the client returned invalid form values".to_string())?;
    if let Some(parts) = value.as_array() {
        if parts.first().and_then(serde_json::Value::as_str)
            == Some(ask_user::USER_FORM_ERROR_SCHEMA)
        {
            return Err(parts
                .get(1)
                .and_then(serde_json::Value::as_str)
                .unwrap_or("form request failed")
                .chars()
                .take(4096)
                .collect());
        }
    }
    if value.is_object() {
        Ok(value)
    } else {
        Err("the client returned no form values".into())
    }
}

fn prepare_form(form: &str) -> Result<String, String> {
    match aster_form_core::parse_json_render(form) {
        Ok(_) => Ok(form.to_owned()),
        Err(error) => crate::surface_decision::compact_form(form).ok_or_else(|| format!(
            r#"{error}. Use a JSON string for form, e.g. {{"root":"Title","state":{{"form":{{"name":""}}}}}}. Use 1–12 ASCII identifiers and scalar string, number or boolean values. If you need a shareable form, create the requested file instead of asking the user to fill it out."#
        )),
    }
}

#[cfg(test)]
#[path = "ask_user_form_tests.rs"]
mod tests;
