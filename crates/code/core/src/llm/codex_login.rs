use std::path::{Path, PathBuf};
use std::sync::Arc;

use crate::llm::{
    default_http_client, structured, ContentBlock, HttpClient, LlmClient, LlmResponse,
    LlmResponseMeta, Message, ModelGenerationPool, StreamEvent, TokenUsage, ToolDefinition,
};
use anyhow::{anyhow, Context, Result};
use async_trait::async_trait;
use serde_json::{json, Value};
use tokio::sync::mpsc;
use tokio_util::sync::CancellationToken;

/// Fixed account endpoint shared by authorized host transports; never read from disk configuration.
pub const CODEX_BASE: &str = "https://chatgpt.com/backend-api/codex";
const ORIGINATOR: &str = "codex_cli_rs";
const USER_AGENT: &str = "codex_cli_rs (aster-core)";

mod account;

#[derive(Debug, thiserror::Error)]
#[error("codex /responses HTTP {status}: {body}")]
pub struct CodexHttpError {
    status: u16,
    body: String,
}

impl CodexHttpError {
    pub fn status(&self) -> u16 {
        self.status
    }
}

#[derive(Debug, thiserror::Error)]
#[error("codex stream closed before a terminal response")]
pub(crate) struct CodexStreamClosedError;

type StreamErrorSlot = Arc<std::sync::Mutex<Option<crate::llm::NonRetryableLlmError>>>;
const MAX_TRACKED_STREAM_ERROR_SLOTS: usize = 16;
/// Bounded mid-stream retries for `complete_cancellable` when Codex closes an
/// HTTP 200 SSE stream before a terminal response without a non-retryable error.
const MAX_CODEX_STREAM_CLOSED_RETRIES: u32 = 4;

/// Codex account-backed Responses client used by local evaluation adapters.
///
/// The client reads a short-lived auth snapshot supplied by the caller and never
/// writes credentials to the workspace or session store.
pub struct CodexLoginClient {
    access_token: Arc<std::sync::RwLock<String>>,
    account_id: String,
    model: String,
    reasoning_effort: Option<String>,
    reasoning_capabilities: Option<crate::config::ReasoningCapabilities>,
    session_id: String,
    http: Arc<dyn HttpClient>,
    retry_config: crate::retry::RetryConfig,
    reload_local_auth: bool,
    api: Option<ResponsesApi>,
    /// One encrypted reasoning item per assistant tool-call turn. The
    /// Responses API requires the items to be replayed in their original
    /// order when a tool result is followed by another model request.
    encrypted_reasoning: Arc<std::sync::Mutex<Vec<Option<String>>>>,
    /// Per-stream terminal error slots so concurrent streams on the same
    /// client instance never clobber one another's terminal SSE error.
    stream_error_slots: Arc<std::sync::Mutex<std::collections::VecDeque<StreamErrorSlot>>>,
}

#[derive(Clone)]
struct ResponsesApi {
    endpoint: String,
    headers: Vec<(String, String)>,
    max_output_tokens: Option<usize>,
    temperature: Option<f32>,
}

impl CodexLoginClient {
    /// Merge a local Codex login into configuration after the host authorizes account import.
    pub fn import_local_account(config: &mut crate::CodeConfig) -> Result<bool> {
        account::merge_into_config(config)
    }

    /// Build from a validated auth snapshot (the account importer or an
    /// explicit provider block). Construction never reads disk and never
    /// fails; an unusable token surfaces per request like any other
    /// provider's bad key. An empty `account_id` omits the account header.
    pub fn from_parts(
        access_token: String,
        account_id: String,
        model: &str,
        session_id: &str,
        reasoning_effort: Option<String>,
    ) -> Self {
        Self {
            access_token: Arc::new(std::sync::RwLock::new(access_token)),
            account_id,
            model: model.to_string(),
            reasoning_capabilities: crate::config::documented_reasoning(
                crate::config::ProviderProtocol::Codex,
                model,
            ),
            reasoning_effort: reasoning_effort
                .filter(|effort| !effort.trim().is_empty() && effort != "default"),
            session_id: session_id.to_string(),
            http: default_http_client(),
            retry_config: crate::retry::RetryConfig::disabled(),
            reload_local_auth: false,
            api: None,
            encrypted_reasoning: Arc::new(std::sync::Mutex::new(Vec::new())),
            stream_error_slots: Arc::new(std::sync::Mutex::new(std::collections::VecDeque::new())),
        }
    }

    /// Configure provider-level HTTP retries (including bounded transient
    /// connection-reset recovery). Direct probes using [`Self::from_parts`]
    /// default to disabled retries; factory-built agent clients enable them.
    pub fn with_retry_config(mut self, retry_config: crate::retry::RetryConfig) -> Self {
        self.retry_config = retry_config;
        self
    }

    /// Allow a single-shot reload of `~/.codex/auth.json` when an account-backed
    /// Codex request returns HTTP 401 after a short-lived OAuth JWT expires mid-session.
    pub fn with_local_auth_reload(mut self, enabled: bool) -> Self {
        self.reload_local_auth = enabled;
        self
    }

    fn current_access_token(&self) -> String {
        self.access_token
            .read()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .clone()
    }

    fn update_access_token(&self, fresh: String) {
        *self
            .access_token
            .write()
            .unwrap_or_else(std::sync::PoisonError::into_inner) = fresh;
    }

    fn register_stream_error_slot(&self) -> StreamErrorSlot {
        let slot: StreamErrorSlot = Arc::new(std::sync::Mutex::new(None));
        let mut slots = self
            .stream_error_slots
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        // Prune finished streams that completed without an error before enforcing the cap.
        slots.retain(|existing| {
            Arc::strong_count(existing) > 1
                || existing
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .is_some()
        });
        while slots.len() >= MAX_TRACKED_STREAM_ERROR_SLOTS {
            slots.pop_front();
        }
        slots.push_back(Arc::clone(&slot));
        slot
    }

    fn take_codex_stream_error(&self) -> Option<crate::llm::NonRetryableLlmError> {
        let mut slots = self
            .stream_error_slots
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let mut found = None;
        slots.retain(|slot| {
            if found.is_none() {
                if let Some(error) = slot
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .take()
                {
                    found = Some(error);
                    return false;
                }
            }
            Arc::strong_count(slot) > 1
                || slot
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .is_some()
        });
        found
    }

    pub(crate) fn with_reasoning_capabilities(
        mut self,
        capabilities: Option<crate::config::ReasoningCapabilities>,
    ) -> Self {
        self.reasoning_capabilities = capabilities;
        self
    }

    pub(crate) fn catalog_model(config: &super::LlmConfig) -> Result<Option<crate::ModelConfig>> {
        if config
            .reasoning_capabilities
            .as_ref()
            .is_none_or(|caps| caps.source() != "account")
        {
            return Ok(None);
        }
        let Some(import) = account::load_logged_in_account()? else {
            return Ok(None);
        };
        if import.provider.headers.get(account::ACCOUNT_ID_HEADER)
            != config.headers.get(account::ACCOUNT_ID_HEADER)
        {
            return Ok(None);
        }
        Ok(import
            .provider
            .models
            .into_iter()
            .find(|model| model.id == config.model))
    }

    /// Swap the transport (factory timeout wiring, tests).
    pub fn with_http_client(mut self, http: Arc<dyn HttpClient>) -> Self {
        self.http = http;
        self
    }

    /// Protocol identity shared by direct SDK requests and authorized account hosts.
    pub fn account_protocol_headers() -> [(&'static str, &'static str); 3] {
        [
            ("OpenAI-Beta", "responses=experimental"),
            ("originator", ORIGINATOR),
            ("User-Agent", USER_AGENT),
        ]
    }

    pub(super) fn for_api(
        config: super::LlmConfig,
        headers: std::collections::HashMap<String, String>,
        http: Arc<dyn HttpClient>,
    ) -> Self {
        let mut client = Self::from_parts(
            config.api_key.expose().to_owned(),
            String::new(),
            &config.model,
            config.session_id.as_deref().unwrap_or(""),
            config.reasoning_effort,
        );
        client.reasoning_capabilities = config.reasoning_capabilities;
        client.api = Some(ResponsesApi {
            endpoint: super::metering::wire::UsageProtocol::OpenaiResponses.endpoint(
                config
                    .base_url
                    .as_deref()
                    .unwrap_or("https://api.openai.com/v1"),
            ),
            headers: headers.into_iter().collect(),
            max_output_tokens: config.max_tokens,
            temperature: if config.disable_temperature {
                None
            } else {
                config.temperature
            },
        });
        client.http = http;
        client.retry_config = config.retry_config.unwrap_or_default();
        client
    }

    /// Load the local Codex login used by developer-side evaluations.
    pub fn from_local_login(model: &str, session_id: &str) -> Result<Self> {
        let home = std::env::var_os("HOME").ok_or_else(|| anyhow!("HOME unset"))?;
        let auth_path = PathBuf::from(home).join(".codex/auth.json");
        let reasoning_effort = std::env::var("ASTERX_REASONING_EFFORT")
            .ok()
            .filter(|effort| !effort.trim().is_empty());
        Self::from_auth_file(auth_path, model, session_id, reasoning_effort)
    }

    pub fn from_auth_file(
        auth_path: impl Into<PathBuf>,
        model: &str,
        session_id: &str,
        reasoning_effort: Option<String>,
    ) -> Result<Self> {
        let auth_path = auth_path.into();
        let auth = read_auth_file(&auth_path)?;
        let (access_token, account_id) = auth_credentials(&auth)?;

        Ok(Self::from_parts(
            access_token,
            account_id,
            model,
            session_id,
            reasoning_effort,
        ))
    }

    fn build_body(
        &self,
        messages: &[Message],
        system: Option<&str>,
        tools: &[ToolDefinition],
        stream: bool,
    ) -> Value {
        let encrypted_reasoning = self
            .encrypted_reasoning
            .lock()
            .ok()
            .map(|value| value.clone())
            .unwrap_or_default();
        let mut body = json!({
            "model": self.model,
            "instructions": system.unwrap_or(""),
            "input": convert_messages(messages, &encrypted_reasoning),
            "tools": convert_tools(tools),
            "tool_choice": "auto",
            "parallel_tool_calls": false,
            "store": false,
            "stream": stream,
            "prompt_cache_key": self.session_id,
        });
        if let Some(effort) = self.reasoning_effort.as_deref() {
            body["include"] = json!(["reasoning.encrypted_content"]);
            body["reasoning"] = json!({"effort": effort, "summary": "auto"});
        }
        if let Some(api) = &self.api {
            if let Some(limit) = api.max_output_tokens {
                body["max_output_tokens"] = json!(limit);
            }
            if let Some(temperature) = api.temperature {
                body["temperature"] = json!(temperature);
            }
        }
        body
    }
}

#[async_trait]
impl LlmClient for CodexLoginClient {
    fn model_generation_pool(&self) -> Option<ModelGenerationPool> {
        if let Some(api) = &self.api {
            return ModelGenerationPool::for_endpoint(
                "openai-responses",
                &self.model,
                &api.endpoint,
                self.model_generation_concurrency(),
            )
            .ok();
        }
        ModelGenerationPool::for_account_endpoint(
            "codex",
            &self.model,
            CODEX_BASE,
            &self.account_id,
            self.model_generation_concurrency(),
        )
        .ok()
    }

    fn with_minimal_reasoning(&self) -> Option<Arc<dyn LlmClient>> {
        let level = self
            .reasoning_capabilities
            .as_ref()
            .and_then(|caps| caps.lowest_effort())?;
        if self.reasoning_effort.as_deref() == Some(level) {
            return None;
        }
        Some(Arc::new(Self {
            access_token: Arc::clone(&self.access_token),
            account_id: self.account_id.clone(),
            model: self.model.clone(),
            reasoning_effort: Some(level.to_string()),
            reasoning_capabilities: self.reasoning_capabilities.clone(),
            session_id: self.session_id.clone(),
            http: Arc::clone(&self.http),
            retry_config: self.retry_config.clone(),
            reload_local_auth: self.reload_local_auth,
            api: self.api.clone(),
            encrypted_reasoning: Arc::new(std::sync::Mutex::new(Vec::new())),
            stream_error_slots: Arc::new(std::sync::Mutex::new(std::collections::VecDeque::new())),
        }))
    }

    fn fork_for_session(&self, session_id: &str) -> Option<Arc<dyn LlmClient>> {
        Some(Arc::new(Self {
            access_token: Arc::clone(&self.access_token),
            account_id: self.account_id.clone(),
            model: self.model.clone(),
            reasoning_effort: self.reasoning_effort.clone(),
            reasoning_capabilities: self.reasoning_capabilities.clone(),
            session_id: session_id.to_string(),
            http: Arc::clone(&self.http),
            retry_config: self.retry_config.clone(),
            reload_local_auth: self.reload_local_auth,
            api: self.api.clone(),
            encrypted_reasoning: Arc::new(std::sync::Mutex::new(Vec::new())),
            stream_error_slots: Arc::new(std::sync::Mutex::new(std::collections::VecDeque::new())),
        }))
    }

    fn take_last_stream_error(&self) -> Option<anyhow::Error> {
        self.take_codex_stream_error().map(anyhow::Error::new)
    }

    fn has_distinct_non_streaming_fallback(&self) -> bool {
        false
    }

    async fn complete(
        &self,
        messages: &[Message],
        system: Option<&str>,
        tools: &[ToolDefinition],
    ) -> Result<LlmResponse> {
        self.complete_cancellable(messages, system, tools, CancellationToken::new())
            .await
    }

    async fn complete_cancellable(
        &self,
        messages: &[Message],
        system: Option<&str>,
        tools: &[ToolDefinition],
        cancel_token: CancellationToken,
    ) -> Result<LlmResponse> {
        let cancel = cancel_token.child_token();
        let _cancel_on_drop = cancel.clone().drop_guard();
        let max_stream_retries = self
            .retry_config
            .max_retries
            .min(MAX_CODEX_STREAM_CLOSED_RETRIES);
        let mut stream_retry_config = self.retry_config.clone();
        stream_retry_config.max_retries = max_stream_retries;
        crate::retry::with_retry_cancellable(&stream_retry_config, &cancel, |attempt| {
            let cancel = cancel.clone();
            async move {
                let attempt_cancel = cancel.child_token();
                let _attempt_guard = attempt_cancel.clone().drop_guard();
                let error_slot: StreamErrorSlot = Arc::new(std::sync::Mutex::new(None));
                let mut rx = match self
                    .open_streaming(
                        messages,
                        system,
                        tools,
                        attempt_cancel.clone(),
                        Arc::clone(&error_slot),
                    )
                    .await
                {
                    Ok(rx) => rx,
                    // `open_streaming` already executed its own HTTP retry loop.
                    Err(error) => return crate::retry::AttemptOutcome::Fatal(error),
                };
                loop {
                    let next = tokio::select! {
                        biased;
                        _ = cancel.cancelled() => {
                            return crate::retry::AttemptOutcome::Fatal(anyhow::Error::new(
                                crate::llm::HttpClientError::cancelled("codex completion"),
                            ));
                        }
                        ev = rx.recv() => ev,
                    };
                    match next {
                        Some(StreamEvent::Done(response)) => {
                            return crate::retry::AttemptOutcome::Success(response);
                        }
                        Some(_) => {}
                        None => break,
                    }
                }
                if let Some(error) = error_slot
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .take()
                {
                    return crate::retry::AttemptOutcome::Fatal(anyhow::Error::new(error));
                }
                if attempt < max_stream_retries {
                    tracing::warn!(
                        model = %self.model,
                        attempt = attempt + 1,
                        max_attempts = max_stream_retries + 1,
                        "Codex SSE stream closed before a terminal response; retrying completion"
                    );
                    return crate::retry::AttemptOutcome::Retryable {
                        status: reqwest::StatusCode::SERVICE_UNAVAILABLE,
                        body: "codex stream closed before a terminal response".to_string(),
                        retry_after: None,
                    };
                }
                crate::retry::AttemptOutcome::Fatal(anyhow::Error::new(CodexStreamClosedError))
            }
        })
        .await
    }

    async fn complete_streaming(
        &self,
        messages: &[Message],
        system: Option<&str>,
        tools: &[ToolDefinition],
        cancel_token: CancellationToken,
    ) -> Result<mpsc::Receiver<StreamEvent>> {
        let error_slot = self.register_stream_error_slot();
        self.open_streaming(messages, system, tools, cancel_token, error_slot)
            .await
    }

    fn native_structured_support(&self) -> structured::NativeStructuredSupport {
        structured::NativeStructuredSupport::None
    }
}

impl CodexLoginClient {
    async fn open_streaming(
        &self,
        messages: &[Message],
        system: Option<&str>,
        tools: &[ToolDefinition],
        cancel_token: CancellationToken,
        last_stream_error: StreamErrorSlot,
    ) -> Result<mpsc::Receiver<StreamEvent>> {
        super::gemini::refuse_foreign_state(messages)?;
        super::effort::validate_selection(
            crate::config::ProviderProtocol::OpenaiResponses,
            self.reasoning_capabilities.as_ref(),
            self.reasoning_effort.as_deref(),
        )?;
        let body = self.build_body(messages, system, tools, true);
        let url = self.api.as_ref().map_or_else(
            || format!("{CODEX_BASE}/responses"),
            |api| api.endpoint.clone(),
        );
        let provider = if self.api.is_some() {
            "openai-responses"
        } else {
            "codex"
        };
        let mut base_headers: Vec<(String, String)> =
            vec![("Accept".to_string(), "text/event-stream".to_string())];
        if let Some(api) = &self.api {
            for (name, value) in &api.headers {
                base_headers.retain(|(existing, _)| !name.eq_ignore_ascii_case(existing));
                base_headers.push((name.clone(), value.clone()));
            }
        } else {
            for (name, value) in Self::account_protocol_headers() {
                base_headers.push((name.to_string(), value.to_string()));
            }
            base_headers.push(("session_id".to_string(), self.session_id.clone()));
        }
        // `from_parts` permits an empty account id (explicit provider block
        // without one); the API then answers per request instead of this
        // client guessing an identity.
        if !self.account_id.is_empty() {
            base_headers.push(("chatgpt-account-id".to_string(), self.account_id.clone()));
        }
        let has_explicit_auth = base_headers
            .iter()
            .any(|(name, _)| name.eq_ignore_ascii_case("authorization"));

        let reset_budget = crate::llm::http::TransientResetBudget::new();
        let auth_reloaded = std::sync::atomic::AtomicBool::new(false);
        let response =
            crate::retry::with_retry_cancellable(&self.retry_config, &cancel_token, |_attempt| {
                let http = &self.http;
                let url = &url;
                let base_headers = &base_headers;
                let body = &body;
                let cancel_token = cancel_token.clone();
                let reset_budget = &reset_budget;
                let auth_reloaded = &auth_reloaded;
                async move {
                    let current_token = self.current_access_token();
                    let bearer = format!("Bearer {current_token}");
                    let mut headers = Vec::with_capacity(base_headers.len() + 1);
                    if !has_explicit_auth {
                        headers.push(("Authorization", bearer.as_str()));
                    }
                    for (k, v) in base_headers {
                        headers.push((k.as_str(), v.as_str()));
                    }
                    let response = tokio::select! {
                        biased;
                        _ = cancel_token.cancelled() => {
                            return crate::retry::AttemptOutcome::Fatal(anyhow::Error::new(
                                crate::llm::HttpClientError::cancelled(
                                    "codex streaming HTTP request",
                                ),
                            ));
                        }
                        result = http.post_streaming(url, headers, body, cancel_token.clone()) => {
                            match result {
                                Ok(response) => response,
                                Err(error) => {
                                    return reset_budget.classify_transport_error(
                                        error,
                                        &self.retry_config,
                                        None,
                                    );
                                }
                            }
                        }
                    };
                    if (200..300).contains(&response.status) {
                        return crate::retry::AttemptOutcome::Success(response);
                    }
                    if response.status == 401
                        && self.api.is_none()
                        && self.reload_local_auth
                        && self.retry_config.max_retries > 0
                        && !auth_reloaded.swap(true, std::sync::atomic::Ordering::AcqRel)
                    {
                        if let Some(fresh) = account::reload_fresh_token_for_account(
                            &self.account_id,
                            &current_token,
                        ) {
                            self.update_access_token(fresh);
                            tracing::info!(
                                provider,
                                "reloaded refreshed Codex account token from local auth snapshot after 401"
                            );
                            return crate::retry::AttemptOutcome::Retryable {
                                status: reqwest::StatusCode::UNAUTHORIZED,
                                body: "reloaded local Codex auth token".to_string(),
                                retry_after: Some(std::time::Duration::ZERO),
                            };
                        }
                    }
                    // Authentication, authorization, request-shape, and billing
                    // failures cannot be repaired by replaying the same Responses
                    // request. Preserve the status as a typed terminal error so the
                    // outer Agent loop does not turn a 402/401 into repeated calls.
                    if matches!(response.status, 400..=404 | 413 | 422)
                        || crate::llm::NonRetryableLlmError::is_non_retryable_body(
                            response.status,
                            &response.error_body,
                        )
                    {
                        return crate::retry::AttemptOutcome::Fatal(anyhow::Error::new(
                            crate::llm::NonRetryableLlmError::from_status(
                                provider,
                                response.status,
                                response.error_body,
                            ),
                        ));
                    }
                    let status = reqwest::StatusCode::from_u16(response.status)
                        .unwrap_or(reqwest::StatusCode::INTERNAL_SERVER_ERROR);
                    if self.retry_config.max_retries > 0
                        && self.retry_config.is_retryable_status(status)
                    {
                        let retry_after = crate::retry::RetryConfig::parse_retry_after(
                            response.retry_after.as_deref(),
                        );
                        return crate::retry::AttemptOutcome::Retryable {
                            status,
                            body: response.error_body,
                            retry_after,
                        };
                    }
                    crate::retry::AttemptOutcome::Fatal(
                        CodexHttpError {
                            status: response.status,
                            body: response.error_body,
                        }
                        .into(),
                    )
                }
            })
            .await?;

        let (tx, rx) = mpsc::channel(128);
        let model = self.model.clone();
        let encrypted_reasoning = Arc::clone(&self.encrypted_reasoning);
        let mut stream = response.byte_stream;

        tokio::spawn(async move {
            use futures::StreamExt;

            let mut buffer = String::new();
            let mut decoder = crate::sse::Utf8StreamDecoder::default();
            let mut text = String::new();
            let mut reasoning = String::new();
            let mut response_id: Option<String> = None;
            let mut usage = TokenUsage::default();
            let mut tool_calls: Vec<(String, PendingToolCall)> = Vec::new();
            let mut response_encrypted_reasoning: Option<String> = None;

            loop {
                let eof = match tokio::select! {
                    biased;
                    _ = cancel_token.cancelled() => break,
                    _ = tx.closed() => break,
                    chunk = stream.next() => chunk,
                } {
                    Some(Ok(chunk)) => {
                        if let Err(error) = decoder.push_to(&chunk, &mut buffer) {
                            tracing::warn!(
                                provider,
                                model = %model,
                                error = %error,
                                "Codex SSE stream emitted invalid UTF-8"
                            );
                            break;
                        }
                        false
                    }
                    Some(Err(error)) => {
                        tracing::warn!(
                            provider,
                            model = %model,
                            error = %error,
                            "Codex SSE byte stream failed before completion"
                        );
                        break;
                    }
                    None => {
                        if decoder.finish().is_err() {
                            break;
                        }
                        true
                    }
                };

                // Same blank-line splitter as the other model streams. A
                // trailing CR is not a frame: the next chunk may complete CRLF.
                // On clean EOF, also parse any complete trailing `data:` frame
                // that lacked a final blank line (truncated JSON is ignored by
                // `parse_sse_frame`).
                let mut frames = crate::sse::take_sse_events(&mut buffer, eof);
                if eof && !buffer.trim().is_empty() {
                    frames.push(std::mem::take(&mut buffer));
                }
                for frame in frames {
                    for event in parse_sse_frame(&frame) {
                        let event_type = event.get("type").and_then(Value::as_str).unwrap_or("");
                        match event_type {
                            "response.created" => {
                                response_id = event
                                    .pointer("/response/id")
                                    .and_then(Value::as_str)
                                    .map(str::to_string);
                            }
                            "response.output_text.delta" => {
                                if let Some(delta) = event.get("delta").and_then(Value::as_str) {
                                    text.push_str(delta);
                                    if !crate::llm::send_stream_event(
                                        &tx,
                                        StreamEvent::TextDelta(delta.to_string()),
                                        &cancel_token,
                                    )
                                    .await
                                    {
                                        return;
                                    }
                                }
                            }
                            "response.reasoning_text.delta"
                            | "response.reasoning_summary_text.delta" => {
                                if let Some(delta) = event.get("delta").and_then(Value::as_str) {
                                    reasoning.push_str(delta);
                                    if !crate::llm::send_stream_event(
                                        &tx,
                                        StreamEvent::ReasoningDelta(delta.to_string()),
                                        &cancel_token,
                                    )
                                    .await
                                    {
                                        return;
                                    }
                                }
                            }
                            "response.output_item.added" => {
                                let item = event.get("item");
                                if item.and_then(|i| i.get("type")).and_then(Value::as_str)
                                    == Some("function_call")
                                {
                                    let id = item_str(item, "id");
                                    let call = PendingToolCall {
                                        call_id: item_str(item, "call_id"),
                                        name: item_str(item, "name"),
                                        arguments: String::new(),
                                    };
                                    if !crate::llm::send_stream_event(
                                        &tx,
                                        StreamEvent::ToolUseStart {
                                            id: call.call_id.clone(),
                                            name: super::safe_stream_tool_name(&call.name),
                                        },
                                        &cancel_token,
                                    )
                                    .await
                                    {
                                        return;
                                    }
                                    tool_calls.push((id, call));
                                }
                            }
                            "response.function_call_arguments.delta" => {
                                let item_id =
                                    event.get("item_id").and_then(Value::as_str).unwrap_or("");
                                if let Some(delta) = event.get("delta").and_then(Value::as_str) {
                                    let tool_id = if let Some((_, call)) =
                                        tool_calls.iter_mut().find(|(id, _)| id == item_id)
                                    {
                                        call.arguments.push_str(delta);
                                        Some(call.call_id.clone())
                                    } else {
                                        None
                                    };
                                    if !crate::llm::send_stream_event(
                                        &tx,
                                        StreamEvent::ToolUseInputDelta {
                                            id: tool_id,
                                            delta: delta.to_string(),
                                        },
                                        &cancel_token,
                                    )
                                    .await
                                    {
                                        return;
                                    }
                                }
                            }
                            "response.output_item.done" => {
                                let item = event.get("item");
                                if item
                                    .and_then(|item| item.get("type"))
                                    .and_then(Value::as_str)
                                    == Some("reasoning")
                                {
                                    if let Some(value) = item
                                        .and_then(|item| item.get("encrypted_content"))
                                        .and_then(Value::as_str)
                                    {
                                        response_encrypted_reasoning = Some(value.to_string());
                                    }
                                }
                                if item.and_then(|i| i.get("type")).and_then(Value::as_str)
                                    == Some("function_call")
                                {
                                    let id = item_str(item, "id");
                                    let call = PendingToolCall {
                                        call_id: item_str(item, "call_id"),
                                        name: item_str(item, "name"),
                                        arguments: item_str(item, "arguments"),
                                    };
                                    if let Some((_, existing)) =
                                        tool_calls.iter_mut().find(|(stored, _)| *stored == id)
                                    {
                                        *existing = call;
                                    } else {
                                        tool_calls.push((id, call));
                                    }
                                }
                            }
                            "response.completed" | "response.incomplete" => {
                                if let Some(response) = event.get("response") {
                                    if response_id.is_none() {
                                        response_id = response
                                            .get("id")
                                            .and_then(Value::as_str)
                                            .map(str::to_string);
                                    }
                                    if let Some(raw_usage) = response.get("usage") {
                                        usage = parse_usage(raw_usage);
                                    }
                                }

                                let mut content = Vec::new();
                                if !text.is_empty() {
                                    content.push(ContentBlock::Text {
                                        text: std::mem::take(&mut text),
                                    });
                                }
                                let has_tool_calls = !tool_calls.is_empty();
                                if has_tool_calls {
                                    if let Ok(mut stored) = encrypted_reasoning.lock() {
                                        stored.push(response_encrypted_reasoning.take());
                                    }
                                }
                                for (_, call) in tool_calls.drain(..) {
                                    content.push(super::sanitize_tool_use_block(
                                        call.call_id,
                                        call.name,
                                        |_| parse_tool_arguments(&call.arguments),
                                    ));
                                }

                                let response = LlmResponse {
                                    message: Message {
                                        role: "assistant".to_string(),
                                        content,
                                        reasoning_content: (!reasoning.is_empty())
                                            .then(|| std::mem::take(&mut reasoning)),
                                        transcript_text: None,
                                        transcript_visibility: Default::default(),
                                    },
                                    usage,
                                    stop_reason: Some(
                                        if has_tool_calls {
                                            "tool_calls"
                                        } else if event_type == "response.incomplete" {
                                            "length"
                                        } else {
                                            "stop"
                                        }
                                        .to_string(),
                                    ),
                                    token_logprobs: Vec::new(),
                                    meta: Some(LlmResponseMeta {
                                        provider: Some(provider.to_string()),
                                        request_model: Some(model.clone()),
                                        request_url: Some(url.clone()),
                                        response_id: response_id.clone(),
                                        ..Default::default()
                                    }),
                                };
                                let _ = crate::llm::send_stream_event(
                                    &tx,
                                    StreamEvent::Done(response),
                                    &cancel_token,
                                )
                                .await;
                                return;
                            }
                            "response.failed" | "error" => {
                                let code = extract_sse_error_field(&event, "code");
                                tracing::warn!(
                                    provider,
                                    model = %model,
                                    event_type,
                                    code = code.as_deref().unwrap_or(""),
                                    "Codex SSE stream reported failure"
                                );
                                if let Some(terminal) = classify_codex_sse_error(provider, &event) {
                                    *last_stream_error
                                        .lock()
                                        .unwrap_or_else(std::sync::PoisonError::into_inner) =
                                        Some(terminal);
                                }
                                return;
                            }
                            _ => {}
                        }
                    }
                }
                if eof {
                    break;
                }
            }
        });

        Ok(rx)
    }
}

#[derive(Debug)]
struct PendingToolCall {
    call_id: String,
    name: String,
    arguments: String,
}

fn extract_sse_error_field(event: &Value, field: &str) -> Option<String> {
    let nested = format!("/response/error/{field}");
    let top = format!("/error/{field}");
    let direct = format!("/{field}");
    for pointer in [nested.as_str(), top.as_str(), direct.as_str()] {
        if let Some(val) = event
            .pointer(pointer)
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|v| !v.is_empty())
        {
            return Some(val.to_string());
        }
    }
    None
}

/// Classify a Codex / Responses SSE `response.failed` or `error` frame.
///
/// Terminal or recovery-specific codes (`context_length_exceeded`, quota,
/// authentication, invalid request) map to a typed [`NonRetryableLlmError`] so
/// the runtime compacts context or fails fast instead of replaying the same
/// request blindly. Transient server/rate-limit SSE failures return `None` so
/// the caller retries cleanly.
fn classify_codex_sse_error(
    provider: &str,
    event: &Value,
) -> Option<crate::llm::NonRetryableLlmError> {
    let code = extract_sse_error_field(event, "code")
        .or_else(|| extract_sse_error_field(event, "type"))
        .unwrap_or_default();
    let message = extract_sse_error_field(event, "message").unwrap_or_default();
    let code_lower = code.to_ascii_lowercase();
    let detail = match (code.is_empty(), message.is_empty()) {
        (false, false) => format!("{code}: {message}"),
        (false, true) => code,
        (true, false) => message,
        (true, true) => return None,
    };

    let status = match code_lower.as_str() {
        "context_length_exceeded"
        | "invalid_request_error"
        | "invalid_prompt"
        | "model_not_found" => Some(400),
        "invalid_api_key" | "authentication_error" | "unauthorized" => Some(401),
        "insufficient_quota" | "billing_hard_limit_reached" => Some(402),
        _ if crate::llm::NonRetryableLlmError::is_non_retryable_body(400, &detail) => Some(400),
        _ => None,
    }?;

    Some(crate::llm::NonRetryableLlmError::from_status(
        provider, status, detail,
    ))
}

fn parse_sse_frame(frame: &str) -> Vec<Value> {
    let mut data = String::new();
    for line in frame.lines() {
        let Some(part) = line
            .strip_prefix("data: ")
            .or_else(|| line.strip_prefix("data:"))
        else {
            continue;
        };
        if !data.is_empty() {
            data.push('\n');
        }
        data.push_str(part.trim());
    }
    if data.is_empty() || data == "[DONE]" {
        return Vec::new();
    }
    serde_json::from_str::<Value>(&data)
        .ok()
        .into_iter()
        .collect()
}

fn parse_usage(usage: &Value) -> TokenUsage {
    TokenUsage {
        prompt_tokens: usage
            .get("input_tokens")
            .and_then(Value::as_u64)
            .unwrap_or(0) as usize,
        completion_tokens: usage
            .get("output_tokens")
            .and_then(Value::as_u64)
            .unwrap_or(0) as usize,
        total_tokens: usage
            .get("total_tokens")
            .and_then(Value::as_u64)
            .unwrap_or(0) as usize,
        cache_read_tokens: usage
            .pointer("/input_tokens_details/cached_tokens")
            .and_then(Value::as_u64)
            .map(|value| value as usize),
        cache_write_tokens: None,
    }
}

fn item_str(item: Option<&Value>, key: &str) -> String {
    item.and_then(|item| item.get(key))
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_string()
}

fn parse_tool_arguments(arguments: &str) -> Value {
    if arguments.trim().is_empty() {
        return json!({});
    }
    serde_json::from_str(arguments).unwrap_or_else(|error| {
        let preview = super::sanitize::bound_malformed_tool_args_preview(arguments);
        json!({
            "__parse_error": error.to_string(),
            "__raw_arguments": preview,
        })
    })
}

fn read_auth_file(path: &Path) -> Result<Value> {
    let raw =
        crate::bounded_io::read_utf8_file_bounded(path, crate::bounded_io::MAX_AUTH_FILE_BYTES)
            .with_context(|| format!("read Codex auth file {}", path.display()))?;
    serde_json::from_str(&raw).context("parse Codex auth file")
}

fn auth_credentials(auth: &Value) -> Result<(String, String)> {
    let access_token = auth
        .pointer("/tokens/access_token")
        .or_else(|| auth.get("access_token"))
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|token| !token.is_empty())
        .ok_or_else(|| anyhow!("no access_token in Codex auth file; run `codex login`"))?;
    let account_id = auth
        .pointer("/tokens/account_id")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|id| !id.is_empty())
        .map(str::to_owned)
        .or_else(|| {
            auth.pointer("/tokens/id_token")
                .and_then(Value::as_str)
                .and_then(account_id_from_id_token)
        })
        .ok_or_else(|| anyhow!("no ChatGPT account id in Codex auth file; re-run `codex login`"))?;
    Ok((access_token.to_owned(), account_id))
}

fn jwt_payload(jwt: &str) -> Option<Value> {
    use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine};

    let mut parts = jwt.split('.');
    let (header, payload, signature) = (parts.next()?, parts.next()?, parts.next()?);
    if parts.next().is_some() || header.is_empty() || payload.is_empty() || signature.is_empty() {
        return None;
    }
    let bytes = URL_SAFE_NO_PAD.decode(payload).ok()?;
    serde_json::from_slice(&bytes).ok()
}

fn account_id_from_id_token(jwt: &str) -> Option<String> {
    let claims = jwt_payload(jwt)?;
    claims
        .pointer("/https:~1~1api.openai.com~1auth/chatgpt_account_id")
        .and_then(Value::as_str)
        .map(str::to_string)
}

fn convert_messages(messages: &[Message], encrypted_reasoning: &[Option<String>]) -> Vec<Value> {
    let mut out = Vec::new();
    let mut reasoning = encrypted_reasoning.iter();
    for message in messages {
        if message.role == "assistant"
            && message
                .content
                .iter()
                .any(|block| matches!(block, ContentBlock::ToolUse { .. }))
        {
            if let Some(Some(encrypted_content)) = reasoning.next() {
                out.push(json!({
                    "type": "reasoning",
                    "summary": [],
                    "encrypted_content": encrypted_content,
                }));
            }
        }
        for block in &message.content {
            match block {
                ContentBlock::GeminiState { .. } => {}
                ContentBlock::Text { text } => {
                    let text_type = if message.role == "assistant" {
                        "output_text"
                    } else {
                        "input_text"
                    };
                    out.push(json!({
                        "type": "message",
                        "role": message.role,
                        "content": [{ "type": text_type, "text": text }],
                    }));
                }
                ContentBlock::ToolUse { id, name, input } => {
                    out.push(json!({
                        "type": "function_call",
                        "name": name,
                        "arguments": input.to_string(),
                        "call_id": id,
                    }));
                }
                ContentBlock::ToolResult {
                    tool_use_id,
                    content,
                    ..
                } => {
                    use super::{ToolResultContent, ToolResultContentField};
                    let output = match content {
                        ToolResultContentField::Text(text) => json!(text),
                        ToolResultContentField::Blocks(blocks) => Value::Array(
                            blocks.iter().map(|block| match block {
                                ToolResultContent::Text { text } => json!({
                                    "type": "input_text", "text": text,
                                }),
                                ToolResultContent::Image { source } => json!({
                                    "type": "input_image",
                                    "image_url": format!("data:{};base64,{}", source.media_type, source.data),
                                }),
                            }).collect(),
                        ),
                    };
                    out.push(json!({
                        "type": "function_call_output",
                        "call_id": tool_use_id,
                        "output": output,
                    }));
                }
                ContentBlock::Image { source } => {
                    out.push(json!({
                        "type": "message",
                        "role": message.role,
                        "content": [{
                            "type": "input_image",
                            "image_url": format!("data:{};base64,{}", source.media_type, source.data),
                        }],
                    }));
                }
            }
        }
    }
    out
}

fn convert_tools(tools: &[ToolDefinition]) -> Vec<Value> {
    tools
        .iter()
        .map(|tool| {
            json!({
                "type": "function",
                "name": tool.name,
                "description": tool.description,
                "parameters": super::wire_tool_parameters(&tool.parameters),
                // Responses otherwise promotes optional fields to required ones.
                "strict": false,
            })
        })
        .collect()
}

#[cfg(test)]
#[path = "codex_login_schema_tests.rs"]
mod schema_tests;

#[cfg(test)]
#[path = "codex_login_cancellation_tests.rs"]
mod cancellation_tests;

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn replays_encrypted_reasoning_in_tool_turn_order() {
        let messages = vec![
            Message::user("inspect the workspace"),
            Message {
                role: "assistant".to_string(),
                content: vec![ContentBlock::ToolUse {
                    id: "call-1".to_string(),
                    name: "bash".to_string(),
                    input: json!({"command": "pwd"}),
                }],
                reasoning_content: None,
                transcript_text: None,
                transcript_visibility: Default::default(),
            },
            Message::tool_result("call-1", "workspace", false),
            Message {
                role: "assistant".to_string(),
                content: vec![ContentBlock::ToolUse {
                    id: "call-2".to_string(),
                    name: "read".to_string(),
                    input: json!({"path": "README.md"}),
                }],
                reasoning_content: None,
                transcript_text: None,
                transcript_visibility: Default::default(),
            },
            Message::tool_result("call-2", "contents", false),
        ];

        let converted = convert_messages(
            &messages,
            &[
                Some("encrypted-1".to_string()),
                Some("encrypted-2".to_string()),
            ],
        );
        let reasoning = converted
            .iter()
            .filter(|item| item.get("type").and_then(Value::as_str) == Some("reasoning"))
            .map(|item| item["encrypted_content"].as_str().unwrap())
            .collect::<Vec<_>>();
        assert_eq!(reasoning, ["encrypted-1", "encrypted-2"]);
        for item in &converted {
            if item["type"] == "reasoning" {
                assert_eq!(item["summary"], json!([]));
            }
        }
    }

    fn codex_hello_sse(separator: &str) -> String {
        let delta = r#"{"type":"response.output_text.delta","delta":"hello"}"#;
        let done = r#"{"type":"response.completed","response":{"id":"resp-1","usage":{"input_tokens":1,"output_tokens":1,"total_tokens":2}}}"#;
        format!("data: {delta}{separator}{separator}data: {done}{separator}{separator}")
    }

    pub(super) fn codex_client(http: Arc<dyn HttpClient>) -> CodexLoginClient {
        CodexLoginClient::from_parts("token".into(), "acct".into(), "gpt-test", "sess", None)
            .with_http_client(http)
    }

    pub(super) struct ScriptedCodexSse {
        pub(super) incoming:
            std::sync::Mutex<Option<tokio::sync::mpsc::UnboundedReceiver<Option<bytes::Bytes>>>>,
        pub(super) parked: std::sync::Arc<tokio::sync::Notify>,
    }

    #[async_trait]
    impl HttpClient for ScriptedCodexSse {
        async fn post(
            &self,
            _url: &str,
            _headers: Vec<(&str, &str)>,
            _body: &Value,
            _cancel: CancellationToken,
        ) -> Result<crate::llm::HttpResponse> {
            anyhow::bail!("post is unused in the scripted codex test")
        }

        async fn post_streaming(
            &self,
            _url: &str,
            _headers: Vec<(&str, &str)>,
            _body: &Value,
            _cancel: CancellationToken,
        ) -> Result<crate::llm::StreamingHttpResponse> {
            let rx = self
                .incoming
                .lock()
                .expect("scripted sse lock")
                .take()
                .expect("one scripted stream");
            let parked = std::sync::Arc::clone(&self.parked);
            let byte_stream =
                futures::stream::unfold((rx, parked, false), |(mut rx, parked, seen)| async move {
                    if seen {
                        parked.notify_one();
                    }
                    match rx.recv().await {
                        Some(Some(bytes)) => {
                            Some((Ok::<bytes::Bytes, anyhow::Error>(bytes), (rx, parked, true)))
                        }
                        _ => None,
                    }
                });
            Ok(crate::llm::StreamingHttpResponse {
                status: 200,
                retry_after: None,
                byte_stream: Box::pin(byte_stream),
                error_body: String::new(),
            })
        }
    }

    struct ChunkCodexSse {
        chunks: Vec<bytes::Bytes>,
    }

    #[async_trait]
    impl HttpClient for ChunkCodexSse {
        async fn post(
            &self,
            _url: &str,
            _headers: Vec<(&str, &str)>,
            _body: &Value,
            _cancel: CancellationToken,
        ) -> Result<crate::llm::HttpResponse> {
            anyhow::bail!("post is unused in the codex frame test")
        }

        async fn post_streaming(
            &self,
            _url: &str,
            _headers: Vec<(&str, &str)>,
            _body: &Value,
            _cancel: CancellationToken,
        ) -> Result<crate::llm::StreamingHttpResponse> {
            let items = self
                .chunks
                .iter()
                .cloned()
                .map(Ok::<bytes::Bytes, anyhow::Error>)
                .collect::<Vec<_>>();
            Ok(crate::llm::StreamingHttpResponse {
                status: 200,
                retry_after: None,
                byte_stream: Box::pin(futures::stream::iter(items)),
                error_body: String::new(),
            })
        }
    }

    async fn codex_text_deltas(wire: String) -> (Vec<String>, LlmResponse) {
        let client = codex_client(Arc::new(ChunkCodexSse {
            chunks: vec![bytes::Bytes::from(wire)],
        }));
        let mut rx = client
            .complete_streaming(&[Message::user("go")], None, &[], CancellationToken::new())
            .await
            .expect("stream opened");
        let mut deltas = Vec::new();
        let mut done = None;
        while let Some(event) = rx.recv().await {
            match event {
                StreamEvent::TextDelta(delta) => deltas.push(delta),
                StreamEvent::Done(response) => {
                    done = Some(response);
                    break;
                }
                _ => {}
            }
        }
        (deltas, done.expect("Done"))
    }

    #[tokio::test]
    async fn codex_login_crlf_data_frame_matches_lf_payload() {
        let (lf_deltas, lf) = codex_text_deltas(codex_hello_sse("\n")).await;
        let (crlf_deltas, crlf) = codex_text_deltas(codex_hello_sse("\r\n")).await;
        assert_eq!(lf_deltas, vec!["hello".to_string()]);
        assert_eq!(crlf_deltas, lf_deltas);
        assert_eq!(lf.text(), "hello");
        assert_eq!(crlf.text(), lf.text());
        assert!(!crlf.text().contains('\r'));
    }

    #[tokio::test]
    async fn codex_login_split_cr_does_not_emit_partial_event() {
        let wire = codex_hello_sse("\r\n");
        let blank = wire.find("\r\n\r\n").expect("crlf blank line");
        let head = wire[..blank + 1].to_string();
        assert!(head.ends_with('\r'), "the held suffix is the data-line CR");
        let tail = wire[blank + 1..].to_string();

        let (tx, rx) = tokio::sync::mpsc::unbounded_channel();
        let parked = std::sync::Arc::new(tokio::sync::Notify::new());
        let client = codex_client(Arc::new(ScriptedCodexSse {
            incoming: std::sync::Mutex::new(Some(rx)),
            parked: std::sync::Arc::clone(&parked),
        }));
        let mut events = client
            .complete_streaming(&[Message::user("go")], None, &[], CancellationToken::new())
            .await
            .expect("stream opened");

        tx.send(Some(bytes::Bytes::from(head)))
            .expect("reader accepts the partial frame");
        tokio::time::timeout(std::time::Duration::from_secs(2), parked.notified())
            .await
            .expect("reader parked while the buffer ends on CR");
        assert!(
            matches!(
                events.try_recv(),
                Err(tokio::sync::mpsc::error::TryRecvError::Empty)
            ),
            "a buffer ending on CR must not emit a partial event"
        );

        tx.send(Some(bytes::Bytes::from(tail)))
            .expect("reader accepts the rest of the frame");
        tx.send(None).expect("close the scripted stream");
        let mut deltas = Vec::new();
        let mut done = None;
        let finished = tokio::time::timeout(std::time::Duration::from_secs(2), async {
            while let Some(event) = events.recv().await {
                match event {
                    StreamEvent::TextDelta(delta) => deltas.push(delta),
                    StreamEvent::Done(response) => {
                        done = Some(response);
                        break;
                    }
                    _ => {}
                }
            }
        })
        .await;
        assert!(finished.is_ok(), "the completed CRLF frame must finish");
        assert_eq!(deltas, vec!["hello".to_string()]);
        let response = done.expect("Done");
        assert_eq!(response.text(), "hello");
        assert!(!response.text().contains('\r'));
    }

    #[test]
    fn codex_convert_tools_strips_examples() {
        let converted = convert_tools(&[ToolDefinition {
            name: "read".into(),
            description: "Read file".into(),
            parameters: json!({
                "type": "object",
                "additionalProperties": false,
                "properties": {"file_path": {"type": "string", "minLength": 1}},
                "examples": [{"file_path": "src/main.rs"}]
            }),
        }]);
        assert!(converted[0]["parameters"].get("examples").is_none());
        assert!(converted[0]["parameters"]
            .get("additionalProperties")
            .is_none());
        assert!(converted[0]["parameters"]["properties"]["file_path"]
            .get("minLength")
            .is_none());
        assert_eq!(
            converted[0]["parameters"]["properties"]["file_path"]["type"],
            "string"
        );
    }
}
