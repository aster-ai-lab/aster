//! `_aster/form/request` — the agent asks the client to render a JSON Render
//! form and waits for the submitted values under the configured confirmation
//! timeout. The default deadline is 30 minutes.

use agent_client_protocol::{AgentSideConnection, Client, ExtRequest};
use serde_json::{json, Value};

pub const FORM_REQUEST_METHOD: &str = "aster/form/request";

/// Safety ceiling for interactive form requests (aligned with permission and
/// question waits) so an unresponsive client cannot lock `turn_permit` forever.
pub const DEFAULT_FORM_REQUEST_TIMEOUT: std::time::Duration =
    std::time::Duration::from_secs(30 * 60);

/// Send one form request. Returns the submitted values JSON, or `None` when
/// the client cannot serve forms or the session ended first.
pub async fn request_form(
    client: &std::rc::Rc<AgentSideConnection>,
    question_id: &str,
    question: &str,
    form: &str,
) -> Option<Value> {
    request_form_inner(
        client,
        None,
        question_id,
        question,
        form,
        Some(DEFAULT_FORM_REQUEST_TIMEOUT),
        false,
    )
    .await
    .ok()
}

pub async fn request_form_in_session(
    client: &std::rc::Rc<AgentSideConnection>,
    session_id: &str,
    question_id: &str,
    question: &str,
    form: &str,
) -> Result<Value, String> {
    request_form_inner(
        client,
        Some(session_id),
        question_id,
        question,
        form,
        Some(DEFAULT_FORM_REQUEST_TIMEOUT),
        false,
    )
    .await
}

/// Send one session-scoped form request using the session's resolved
/// confirmation timeout (`None` disables the wait timeout entirely) and attach
/// authoritative `_meta["aster/confirmationTimeout"]` metadata for countdown UX.
pub async fn request_form_in_session_with_timeout(
    client: &std::rc::Rc<AgentSideConnection>,
    session_id: &str,
    question_id: &str,
    question: &str,
    form: &str,
    timeout: Option<std::time::Duration>,
) -> Result<Value, String> {
    request_form_inner(
        client,
        Some(session_id),
        question_id,
        question,
        form,
        timeout,
        true,
    )
    .await
}

async fn request_form_inner(
    client: &std::rc::Rc<AgentSideConnection>,
    session_id: Option<&str>,
    question_id: &str,
    question: &str,
    form: &str,
    timeout: Option<std::time::Duration>,
    include_timeout_meta: bool,
) -> Result<Value, String> {
    let mut params = json!({
        "formId": question_id,
        "prompt": question,
        "spec": form,
        "format": "json-render",
    });
    if let Some(session_id) = session_id {
        params["sessionId"] = session_id.into();
    }
    if include_timeout_meta {
        params["_meta"] = json!({
            "aster/confirmationTimeout": {
                "timeoutSecs": timeout.map(|d| d.as_secs()),
                "neverExpires": timeout.is_none(),
            }
        });
        // Question-based clients need the same ordered, typed fields as native
        // JSON Render hosts. Keep the original spec intact for Studio and TUI.
        if let Ok(document) = aster_form_core::parse_json_render(form) {
            params["_meta"]["aster/formFields"] = Value::Array(document.fields.into_iter()
                .map(|field| json!({"id":field.name,"schema":field.schema,"required":field.required}))
                .collect());
        }
    }
    let params = serde_json::value::to_raw_value(&params).map_err(|_| "invalid form request")?;
    let call = client.ext_method(ExtRequest::new(FORM_REQUEST_METHOD, params.into()));
    let response = match timeout {
        Some(deadline) => tokio::time::timeout(deadline, call)
            .await
            .map_err(|_| format!("form request timed out after {}s", deadline.as_secs()))?
            .map_err(|error| format!("form request failed: {}", error.message))?,
        None => call
            .await
            .map_err(|error| format!("form request failed: {}", error.message))?,
    };
    let values = response.0.get();
    submitted_values(values)
}

fn submitted_values(response: &str) -> Result<Value, String> {
    let parsed: Value = serde_json::from_str(response).map_err(|_| "invalid form response")?;
    if let Some(outcome) = parsed.get("outcome") {
        return Err(match outcome.as_str() {
            Some("cancel" | "decline") => "form was cancelled by the user",
            _ => "invalid form outcome",
        }
        .into());
    }
    parsed
        .get("values")
        .filter(|values| values.is_object())
        .cloned()
        .ok_or_else(|| "the client returned no form values".into())
}

#[cfg(test)]
#[path = "form_request_tests.rs"]
mod tests;
