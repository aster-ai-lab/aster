//! Anthropic Claude LLM client

use super::http::{default_http_client, normalize_base_url, HttpClient};
use super::structured;
use super::types::*;
use super::{LlmClient, ModelGenerationPool};
use crate::retry::{AttemptOutcome, RetryConfig};
use anyhow::{Context, Result};
use async_trait::async_trait;
use futures::StreamExt;
use serde::Deserialize;
use std::sync::Arc;
use std::time::Instant;
use tokio::sync::mpsc;
use tokio_util::sync::CancellationToken;

/// Default max tokens for LLM responses
pub(crate) const DEFAULT_MAX_TOKENS: usize = 8192;

/// Anthropic rejects `budget_tokens` below this value.
const MIN_THINKING_BUDGET: usize = 1024;

/// Tokens kept for the visible answer when extended thinking is enabled.
const THINKING_ANSWER_RESERVE: usize = 1024;

/// Anthropic Claude client
#[derive(Clone)]
pub struct AnthropicClient {
    pub(crate) provider_name: String,
    pub(crate) api_key: SecretString,
    pub(crate) model: String,
    pub(crate) base_url: String,
    pub(crate) max_tokens: usize,
    max_tokens_explicit: bool,
    pub(crate) temperature: Option<f32>,
    pub(crate) thinking_budget: Option<usize>,
    pub(crate) reasoning_effort: Option<String>,
    pub(crate) reasoning_capabilities: Option<crate::config::ReasoningCapabilities>,
    pub(crate) http: Arc<dyn HttpClient>,
    pub(crate) retry_config: RetryConfig,
    headers: std::collections::HashMap<String, String>,
}

impl AnthropicClient {
    pub fn new(api_key: String, model: String) -> Self {
        Self {
            provider_name: "anthropic".to_string(),
            api_key: SecretString::new(api_key),
            reasoning_capabilities: crate::config::documented_reasoning(
                crate::config::ProviderProtocol::Anthropic,
                &model,
            ),
            model,
            base_url: "https://api.anthropic.com".to_string(),
            max_tokens: DEFAULT_MAX_TOKENS,
            max_tokens_explicit: false,
            temperature: None,
            thinking_budget: None,
            reasoning_effort: None,
            http: default_http_client(),
            retry_config: RetryConfig::default(),
            headers: Default::default(),
        }
    }

    pub fn with_base_url(mut self, base_url: String) -> Self {
        self.base_url = normalize_base_url(&base_url);
        if self
            .reasoning_capabilities
            .as_ref()
            .is_none_or(|caps| caps.source() == "documented")
        {
            self.reasoning_capabilities = crate::config::documented_at(
                crate::config::ProviderProtocol::Anthropic,
                &self.model,
                Some(&self.base_url),
            );
        }
        self
    }

    pub fn with_provider_name(mut self, provider_name: impl Into<String>) -> Self {
        self.provider_name = provider_name.into();
        self
    }

    pub fn with_max_tokens(mut self, max_tokens: usize) -> Self {
        self.max_tokens = max_tokens;
        self.max_tokens_explicit = true;
        self
    }

    pub fn with_temperature(mut self, temperature: f32) -> Self {
        self.temperature = Some(temperature);
        self
    }

    pub fn with_thinking_budget(mut self, budget: usize) -> Self {
        self.thinking_budget = Some(budget);
        self
    }

    pub(crate) fn with_reasoning_capabilities(
        mut self,
        capabilities: Option<crate::config::ReasoningCapabilities>,
    ) -> Self {
        self.reasoning_capabilities = capabilities;
        self
    }

    pub fn with_reasoning_effort(mut self, effort: impl Into<String>) -> Self {
        let effort = effort.into();
        self.reasoning_effort = (!effort.trim().is_empty()).then_some(effort);
        self
    }

    pub fn with_retry_config(mut self, retry_config: RetryConfig) -> Self {
        self.retry_config = retry_config;
        self
    }

    pub fn with_http_client(mut self, http: Arc<dyn HttpClient>) -> Self {
        self.http = http;
        self
    }

    pub fn with_headers(mut self, headers: std::collections::HashMap<String, String>) -> Self {
        self.headers = headers;
        self
    }

    fn request_headers(&self) -> Vec<(String, String)> {
        let mut headers: Vec<_> = self
            .headers
            .iter()
            .map(|(name, value)| (name.clone(), value.clone()))
            .collect();
        for (name, value) in [
            ("x-api-key", self.api_key.expose()),
            ("anthropic-version", "2023-06-01"),
            ("anthropic-beta", "prompt-caching-2024-07-31"),
        ] {
            if !headers
                .iter()
                .any(|(configured, _)| configured.eq_ignore_ascii_case(name))
            {
                headers.push((name.to_owned(), value.to_owned()));
            }
        }
        super::http::invocation_headers(headers)
    }

    fn is_cacheable_block(block: &serde_json::Value) -> bool {
        match block.get("type").and_then(|v| v.as_str()) {
            Some("thinking" | "redacted_thinking") => false,
            Some("text") => block
                .get("text")
                .and_then(|v| v.as_str())
                .is_some_and(|text| !text.is_empty()),
            _ => true,
        }
    }

    fn mark_message_cache_breakpoint(message: &mut serde_json::Value) {
        match &message["content"] {
            serde_json::Value::String(text) if !text.is_empty() => {
                message["content"] = serde_json::json!([{
                    "type": "text",
                    "text": text,
                    "cache_control": { "type": "ephemeral" }
                }]);
            }
            serde_json::Value::Array(blocks) => {
                let mut blocks = blocks.clone();
                if let Some(block) = blocks
                    .iter_mut()
                    .rev()
                    .find(|block| Self::is_cacheable_block(block))
                {
                    block["cache_control"] = serde_json::json!({ "type": "ephemeral" });
                }
                message["content"] = serde_json::Value::Array(blocks);
            }
            _ => {}
        }
    }

    fn initial_tool_input_json(input: &serde_json::Value) -> Option<String> {
        match input {
            serde_json::Value::Object(map) if map.is_empty() => None,
            serde_json::Value::Null => None,
            value => serde_json::to_string(value).ok(),
        }
    }

    fn request_max_tokens(&self) -> usize {
        let effort = self.reasoning_effort.as_deref().filter(|token| {
            self.reasoning_capabilities
                .as_ref()
                .is_some_and(|caps| caps.supports(token))
        });
        effort.map_or(self.max_tokens, |level| {
            super::effort::resolved_max_tokens(
                self.max_tokens_explicit.then_some(self.max_tokens),
                self.max_tokens,
                level,
            )
        })
    }

    pub(crate) fn build_request(
        &self,
        messages: &[Message],
        system: Option<&str>,
        tools: &[ToolDefinition],
    ) -> serde_json::Value {
        // Strip NUL bytes and guard against empty content arrays so Anthropic
        // never rejects follow-up turns with HTTP 400 on malformed wire blocks.
        let sanitized_messages: Vec<Message> = messages
            .iter()
            .map(|msg| {
                let mut content: Vec<ContentBlock> = msg
                    .content
                    .iter()
                    .map(|block| match block {
                        ContentBlock::Text { text } => ContentBlock::Text {
                            text: super::sanitize::strip_nul(text).into_owned(),
                        },
                        ContentBlock::ToolResult {
                            tool_use_id,
                            content,
                            is_error,
                            trust,
                            redaction_reviewed,
                        } => {
                            let sanitized_content = match content {
                                super::ToolResultContentField::Text(text) => {
                                    super::ToolResultContentField::Text(
                                        super::sanitize::strip_nul(text).into_owned(),
                                    )
                                }
                                super::ToolResultContentField::Blocks(blocks) => {
                                    super::ToolResultContentField::Blocks(
                                        blocks
                                            .iter()
                                            .map(|part| match part {
                                                super::ToolResultContent::Text { text } => {
                                                    super::ToolResultContent::Text {
                                                        text: super::sanitize::strip_nul(text)
                                                            .into_owned(),
                                                    }
                                                }
                                                other => other.clone(),
                                            })
                                            .collect(),
                                    )
                                }
                            };
                            ContentBlock::ToolResult {
                                tool_use_id: tool_use_id.clone(),
                                content: sanitized_content,
                                is_error: *is_error,
                                trust: *trust,
                                redaction_reviewed: *redaction_reviewed,
                            }
                        }
                        other => other.clone(),
                    })
                    .collect();
                if content.is_empty() {
                    content.push(ContentBlock::Text {
                        text: String::new(),
                    });
                }
                Message {
                    role: msg.role.clone(),
                    content,
                    reasoning_content: msg
                        .reasoning_content
                        .as_deref()
                        .map(|r| super::sanitize::strip_nul(r).into_owned()),
                    transcript_text: msg.transcript_text.clone(),
                    transcript_visibility: msg.transcript_visibility,
                }
            })
            .collect();
        let mut request = serde_json::json!({
            "model": self.model,
            "max_tokens": self.request_max_tokens(),
            "messages": sanitized_messages,
        });

        // System prompt with cache_control for prompt caching.
        // Anthropic caches system content blocks marked with
        // `cache_control: { type: "ephemeral" }`.
        if let Some(sys) = system {
            let sys = super::sanitize::strip_nul(sys);
            request["system"] = serde_json::json!([
                {
                    "type": "text",
                    "text": sys,
                    "cache_control": { "type": "ephemeral" }
                }
            ]);
        }

        if !tools.is_empty() {
            let mut tool_defs: Vec<serde_json::Value> = tools
                .iter()
                .map(|t| {
                    serde_json::json!({
                        "name": t.name,
                        "description": t.description,
                        "input_schema": super::wire_tool_parameters(&t.parameters),
                    })
                })
                .collect();

            // Mark the last tool definition with cache_control so the
            // entire tool block is cached on subsequent requests.
            if let Some(last) = tool_defs.last_mut() {
                last["cache_control"] = serde_json::json!({ "type": "ephemeral" });
            }

            request["tools"] = serde_json::json!(tool_defs);
        }

        // Conversation-prefix breakpoints: mark both the penultimate message
        // (anchored prefix when the final tool result carries transient tail
        // notes) and the final message, using up to four total breakpoints
        // (`system`, `tools`, penultimate message, final message).
        if let Some(messages_value) = request["messages"].as_array_mut() {
            let len = messages_value.len();
            if len >= 2 {
                Self::mark_message_cache_breakpoint(&mut messages_value[len - 2]);
            }
            if let Some(last) = messages_value.last_mut() {
                Self::mark_message_cache_breakpoint(last);
            }
            group_parallel_tool_results(messages_value);
        }

        // Apply optional sampling parameters
        if let Some(temp) = self.temperature {
            request["temperature"] = serde_json::json!(temp);
        }

        if let Some(level) = self.reasoning_effort.as_deref().filter(|token| {
            self.reasoning_capabilities
                .as_ref()
                .is_some_and(|caps| caps.supports(token))
        }) {
            match self.reasoning_capabilities.as_ref().map(|caps| caps.mode()) {
                Some(crate::config::ReasoningMode::Effort) => {
                    request["thinking"] = serde_json::json!({ "type": if level == "none" { "disabled" } else { "enabled" } });
                    request["reasoning_effort"] = serde_json::json!(level);
                }
                Some(crate::config::ReasoningMode::OutputConfig) => {
                    request["output_config"] = serde_json::json!({ "effort": level });
                }
                Some(crate::config::ReasoningMode::Adaptive) => {
                    request["thinking"] = serde_json::json!({ "type": "adaptive" });
                    request["output_config"] = serde_json::json!({ "effort": level });
                }
                _ => {}
            }
            request["temperature"] = serde_json::json!(1.0);
        } else if let Some(budget) = fitted_thinking_budget(self.max_tokens, self.thinking_budget)
            .filter(|_| {
                self.reasoning_capabilities
                    .as_ref()
                    .is_some_and(|caps| caps.mode() == crate::config::ReasoningMode::Budget)
            })
        {
            // A budget that does not leave room for the answer is omitted.
            // Raising max_tokens to fit it makes the model think for the whole
            // effort budget before any visible text.
            request["thinking"] = serde_json::json!({
                "type": "enabled",
                "budget_tokens": budget
            });
            // Thinking requires temperature=1 per Anthropic docs
            request["temperature"] = serde_json::json!(1.0);
        }

        request
    }
}

/// Messages requires all results of a tool-use batch in the next user message.
/// Group only adjacent result messages, after marking their original blocks.
fn group_parallel_tool_results(messages: &mut Vec<serde_json::Value>) {
    fn result_blocks(message: &mut serde_json::Value) -> Option<&mut Vec<serde_json::Value>> {
        if message["role"] != "user" {
            return None;
        }
        message["content"].as_array_mut().filter(|blocks| {
            !blocks.is_empty() && blocks.iter().all(|block| block["type"] == "tool_result")
        })
    }

    let mut grouped = Vec::with_capacity(messages.len());
    for mut message in messages.drain(..) {
        if let (Some(previous), Some(current)) = (
            grouped.last_mut().and_then(result_blocks),
            result_blocks(&mut message),
        ) {
            previous.append(current);
        } else {
            grouped.push(message);
        }
    }
    *messages = grouped;
}

/// Keep a thinking budget only when Anthropic can accept it and the output
/// window still has room for the visible answer.
pub(crate) fn fitted_thinking_budget(max_tokens: usize, budget: Option<usize>) -> Option<usize> {
    let budget = budget.filter(|budget| *budget >= MIN_THINKING_BUDGET)?;
    let answer_room = max_tokens.saturating_sub(THINKING_ANSWER_RESERVE);
    if budget < answer_room && budget < max_tokens {
        Some(budget)
    } else {
        None
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum ForcedToolPolicy {
    DisableThinking,
    PreserveThinking,
    Unsupported,
}

impl AnthropicClient {
    fn forced_tool_policy(&self) -> ForcedToolPolicy {
        if super::effort::kimi_requires_automatic_tools(&self.model, &self.base_url) {
            ForcedToolPolicy::Unsupported
        } else if super::effort::is_glm_model(&self.model) {
            ForcedToolPolicy::PreserveThinking
        } else {
            ForcedToolPolicy::DisableThinking
        }
    }

    fn validate_request(&self, body: &serde_json::Value) -> Result<()> {
        if self.forced_tool_policy() == ForcedToolPolicy::Unsupported {
            if matches!(body["tool_choice"]["type"].as_str(), Some("tool" | "any")) {
                return Err(super::NonRetryableLlmError::new(
                    "Kimi Messages requires thinking and cannot force tool choice. Use automatic tools or structured JSON prompting."
                ).into());
            }
            if body["thinking"]["type"] == "disabled" {
                return Err(super::NonRetryableLlmError::new(
                    "Kimi Messages requires thinking. Select a supported reasoning effort.",
                )
                .into());
            }
        }
        super::effort::validate_selection(
            crate::config::ProviderProtocol::Anthropic,
            self.reasoning_capabilities.as_ref(),
            self.reasoning_effort.as_deref(),
        )
    }

    // Preserve explicit directives for validation. Only the structured engine
    // may negotiate a fallback, since it also supplies the schema and parser.
    fn apply_directive(
        &self,
        request: &mut serde_json::Value,
        directive: &structured::StructuredDirective,
    ) {
        if let Some(tool) = &directive.force_tool {
            request["tool_choice"] = serde_json::json!({ "type": "tool", "name": tool });
            if self.forced_tool_policy() == ForcedToolPolicy::DisableThinking {
                request["thinking"] = serde_json::json!({ "type": "disabled" });
            }
        }
    }

    /// Execute a fully-built (non-streaming) request body.
    async fn send_request(
        &self,
        request_body: serde_json::Value,
        cancel_token: CancellationToken,
    ) -> Result<LlmResponse> {
        self.validate_request(&request_body)?;
        {
            let request_started_at = Instant::now();
            let url = format!("{}/v1/messages", self.base_url);

            let owned_headers = self.request_headers();
            let headers: Vec<_> = owned_headers
                .iter()
                .map(|(name, value)| (name.as_str(), value.as_str()))
                .collect();

            let reset_budget = crate::llm::http::TransientResetBudget::new();
            let response = crate::retry::with_retry_cancellable(
                &self.retry_config,
                &cancel_token,
                |_attempt| {
                    let http = &self.http;
                    let url = &url;
                    let headers = headers.clone();
                    let request_body = &request_body;
                    let cancel_token = cancel_token.clone();
                    let reset_budget = &reset_budget;
                    async move {
                        match http.post(url, headers, request_body, cancel_token).await {
                            Ok(resp) => {
                                let status = reqwest::StatusCode::from_u16(resp.status)
                                    .unwrap_or(reqwest::StatusCode::INTERNAL_SERVER_ERROR);
                                if status.is_success() {
                                    AttemptOutcome::Success(resp.body)
                                } else if self.retry_config.is_retryable_status(status)
                                    && !crate::llm::error::is_zhipu_account_exhausted(
                                        &self.provider_name,
                                        &self.base_url,
                                        status,
                                        &resp.body,
                                    )
                                    && !crate::llm::NonRetryableLlmError::is_non_retryable_body(
                                        status.as_u16(),
                                        &resp.body,
                                    )
                                {
                                    AttemptOutcome::Retryable {
                                        status,
                                        body: resp.body,
                                        retry_after: crate::retry::RetryConfig::parse_retry_after(
                                            resp.retry_after.as_deref(),
                                        ),
                                    }
                                } else {
                                    AttemptOutcome::Fatal(anyhow::Error::new(
                                        crate::llm::NonRetryableLlmError::from_chat_response(
                                            &self.provider_name,
                                            &self.model,
                                            &self.base_url,
                                            url,
                                            status.as_u16(),
                                            &resp.body,
                                        ),
                                    ))
                                }
                            }
                            Err(e) => {
                                reset_budget.classify_transport_error(e, &self.retry_config, None)
                            }
                        }
                    }
                },
            )
            .await?;

            let parsed: AnthropicResponse =
                serde_json::from_str(&response).context("Failed to parse Anthropic response")?;
            Ok(Self::response_to_llm(
                parsed,
                &self.provider_name,
                &self.model,
                &url,
                None,
                request_started_at.elapsed().as_millis() as u64,
            ))
        }
    }

    fn response_to_llm(
        parsed: AnthropicResponse,
        provider_name: &str,
        request_model: &str,
        request_url: &str,
        first_token_ms: Option<u64>,
        duration_ms: u64,
    ) -> LlmResponse {
        tracing::debug!(
            stop_reason = ?parsed.stop_reason,
            content_blocks = parsed.content.len(),
            input_tokens = parsed.usage.input_tokens,
            output_tokens = parsed.usage.output_tokens,
            "Anthropic response received"
        );

        let content: Vec<ContentBlock> = parsed
            .content
            .into_iter()
            .filter_map(|block| match block {
                AnthropicContentBlock::Text { text } => Some(ContentBlock::Text { text }),
                AnthropicContentBlock::ToolUse { id, name, input } => {
                    let (name, input) = super::quarantine_tool_call(name, input);
                    Some(ContentBlock::ToolUse { id, name, input })
                }
                AnthropicContentBlock::Thinking { .. } => None,
            })
            .collect();

        let llm_response = LlmResponse {
            message: Message {
                role: "assistant".to_string(),
                content,
                reasoning_content: None,
                transcript_text: None,
                transcript_visibility: Default::default(),
            },
            usage: parsed.usage.token_usage(),
            stop_reason: Some(parsed.stop_reason),
            token_logprobs: Vec::new(),
            meta: Some(LlmResponseMeta {
                provider: Some(provider_name.to_owned()),
                request_model: Some(request_model.to_owned()),
                request_url: Some(request_url.to_owned()),
                response_id: parsed.id,
                response_model: parsed.model,
                response_object: parsed.response_type,
                first_token_ms,
                duration_ms: Some(duration_ms),
            }),
        };

        crate::telemetry::record_llm_usage(
            llm_response.usage.prompt_tokens,
            llm_response.usage.completion_tokens,
            llm_response.usage.total_tokens,
            llm_response.stop_reason.as_deref(),
        );

        llm_response
    }
}

#[async_trait]
impl LlmClient for AnthropicClient {
    fn context_output_reserve(&self) -> usize {
        self.request_max_tokens()
    }

    fn with_output_cap(&self, max_tokens: u32) -> Option<std::sync::Arc<dyn LlmClient>> {
        // The generation-enforced cap for sampling bridges (SEC-SAMPLE1);
        // Anthropic's request body carries max_tokens natively.
        let max_tokens = self.request_max_tokens().min(max_tokens as usize);
        if max_tokens == 0 {
            return None;
        }
        Some(std::sync::Arc::new(
            self.clone().with_max_tokens(max_tokens),
        ))
    }

    fn with_minimal_reasoning(&self) -> Option<std::sync::Arc<dyn LlmClient>> {
        if let Some(level) = self
            .reasoning_capabilities
            .as_ref()
            .and_then(|caps| caps.lowest_effort())
        {
            if self.reasoning_effort.as_deref() == Some(level) && self.thinking_budget.is_none() {
                return None;
            }
            let mut client = self.clone().with_reasoning_effort(level);
            client.thinking_budget = None;
            return Some(std::sync::Arc::new(client));
        }
        if self.thinking_budget.is_some() {
            let mut client = self.clone();
            client.thinking_budget = None;
            return Some(std::sync::Arc::new(client));
        }
        None
    }

    fn model_generation_concurrency(&self) -> super::ModelGenerationConcurrency {
        super::STATELESS_HTTP_GENERATION_CONCURRENCY
    }

    fn model_generation_pool(&self) -> Option<ModelGenerationPool> {
        ModelGenerationPool::for_endpoint(
            &self.provider_name,
            &self.model,
            &self.base_url,
            self.model_generation_concurrency(),
        )
        .ok()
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
        super::gemini::refuse_foreign_state(messages)?;
        self.send_request(self.build_request(messages, system, tools), cancel_token)
            .await
    }

    async fn complete_structured(
        &self,
        messages: &[Message],
        system: Option<&str>,
        tools: &[ToolDefinition],
        directive: &structured::StructuredDirective,
    ) -> Result<LlmResponse> {
        self.complete_structured_cancellable(
            messages,
            system,
            tools,
            directive,
            CancellationToken::new(),
        )
        .await
    }

    async fn complete_structured_cancellable(
        &self,
        messages: &[Message],
        system: Option<&str>,
        tools: &[ToolDefinition],
        directive: &structured::StructuredDirective,
        cancel_token: CancellationToken,
    ) -> Result<LlmResponse> {
        super::gemini::refuse_foreign_state(messages)?;
        let mut request_body = self.build_request(messages, system, tools);
        self.apply_directive(&mut request_body, directive);
        self.send_request(request_body, cancel_token).await
    }

    fn native_structured_support(&self) -> structured::NativeStructuredSupport {
        match self.forced_tool_policy() {
            ForcedToolPolicy::Unsupported => structured::NativeStructuredSupport::None,
            _ => structured::NativeStructuredSupport::ForcedTool,
        }
    }

    fn has_distinct_non_streaming_transport(&self) -> bool {
        true
    }

    async fn complete_streaming(
        &self,
        messages: &[Message],
        system: Option<&str>,
        tools: &[ToolDefinition],
        cancel_token: CancellationToken,
    ) -> Result<mpsc::Receiver<StreamEvent>> {
        super::gemini::refuse_foreign_state(messages)?;
        self.send_streaming(self.build_request(messages, system, tools), cancel_token)
            .await
    }

    async fn complete_streaming_structured(
        &self,
        messages: &[Message],
        system: Option<&str>,
        tools: &[ToolDefinition],
        directive: &structured::StructuredDirective,
        cancel_token: CancellationToken,
    ) -> Result<mpsc::Receiver<StreamEvent>> {
        super::gemini::refuse_foreign_state(messages)?;
        let mut request_body = self.build_request(messages, system, tools);
        self.apply_directive(&mut request_body, directive);
        self.send_streaming(request_body, cancel_token).await
    }
}

impl AnthropicClient {
    /// Execute a fully-built streaming request body (sets `stream: true`).
    async fn send_streaming(
        &self,
        mut request_body: serde_json::Value,
        cancel_token: CancellationToken,
    ) -> Result<mpsc::Receiver<StreamEvent>> {
        self.validate_request(&request_body)?;
        {
            let request_started_at = Instant::now();
            request_body["stream"] = serde_json::json!(true);

            let url = format!("{}/v1/messages", self.base_url);

            let owned_headers = self.request_headers();
            let headers: Vec<_> = owned_headers
                .iter()
                .map(|(name, value)| (name.as_str(), value.as_str()))
                .collect();

            let reset_budget = crate::llm::http::TransientResetBudget::new();
            let streaming_resp = crate::retry::with_retry_cancellable(
                &self.retry_config,
                &cancel_token,
                |_attempt| {
                let http = &self.http;
                let url = &url;
                let headers = headers.clone();
                let request_body = &request_body;
                let cancel_token = cancel_token.clone();
                let reset_budget = &reset_budget;
                async move {
                    let resp = tokio::select! {
                        _ = cancel_token.cancelled() => {
                            return AttemptOutcome::Fatal(anyhow::Error::new(
                                crate::llm::HttpClientError::cancelled(
                                    "Anthropic streaming HTTP request",
                                ),
                            ));
                        }
                        result = http.post_streaming(url, headers, request_body, cancel_token.clone()) => {
                            match result {
                                Ok(r) => r,
                                Err(e) => {
                                    return reset_budget.classify_transport_error(
                                        e,
                                        &self.retry_config,
                                        Some("HTTP request failed"),
                                    );
                                }
                            }
                        }
                    };
                    let status = reqwest::StatusCode::from_u16(resp.status)
                        .unwrap_or(reqwest::StatusCode::INTERNAL_SERVER_ERROR);
                    if status.is_success() {
                        AttemptOutcome::Success(resp)
                    } else {
                        let retry_after = resp
                            .retry_after
                            .as_deref()
                            .and_then(|v| RetryConfig::parse_retry_after(Some(v)));
                        if self.retry_config.is_retryable_status(status)
                            && !crate::llm::error::is_zhipu_account_exhausted(
                                &self.provider_name,
                                &self.base_url,
                                status,
                                &resp.error_body,
                            )
                            && !crate::llm::NonRetryableLlmError::is_non_retryable_body(
                                status.as_u16(),
                                &resp.error_body,
                            )
                        {
                            AttemptOutcome::Retryable {
                                status,
                                body: resp.error_body,
                                retry_after,
                            }
                        } else {
                            AttemptOutcome::Fatal(anyhow::Error::new(
                                crate::llm::NonRetryableLlmError::from_chat_response(
                                    &self.provider_name, &self.model, &self.base_url, url,
                                    status.as_u16(), &resp.error_body,
                                ),
                            ))
                        }
                    }
                }
                },
            )
            .await?;

            let (tx, rx) = mpsc::channel(100);

            let mut stream = streaming_resp.byte_stream;
            let provider_name = self.provider_name.clone();
            let request_model = self.model.clone();
            let request_url = url.clone();
            let stream_cancellation = cancel_token.clone();
            tokio::spawn(async move {
                let mut buffer = String::new();
                let mut utf8_decoder = crate::sse::Utf8StreamDecoder::default();
                let mut content_blocks: Vec<ContentBlock> = Vec::new();
                let mut text_content = String::new();
                let mut current_tool_id = String::new();
                let mut current_tool_name = String::new();
                let mut current_tool_input = String::new();
                let mut usage = AnthropicUsage::default();
                let mut stop_reason = None;
                let mut response_id = None;
                let mut response_model = None;
                let mut response_object = Some("message".to_string());
                let mut first_token_ms = None;
                let mut emitted_done = false;
                let mut stream_failed = false;

                'stream: loop {
                    let chunk_result = tokio::select! {
                        biased;
                        _ = stream_cancellation.cancelled() => break 'stream,
                        _ = tx.closed() => break 'stream,
                        chunk = stream.next() => match chunk {
                            Some(chunk) => chunk,
                            None => break 'stream,
                        },
                    };
                    let chunk = match chunk_result {
                        Ok(c) => c,
                        Err(e) => {
                            tracing::error!("Stream error: {}", e);
                            stream_failed = true;
                            break 'stream;
                        }
                    };

                    if let Err(error) = utf8_decoder.push_to(&chunk, &mut buffer) {
                        tracing::error!(%error, "Anthropic stream returned invalid UTF-8");
                        stream_failed = true;
                        break 'stream;
                    }

                    // A trailing CR stays in the buffer. The next chunk may
                    // finish a CRLF blank line, and a partial frame is not an event.
                    for event_data in crate::sse::take_sse_events(&mut buffer, false) {
                        for line in event_data.lines() {
                            if let Some(data) = crate::sse::data_field_value(line) {
                                if data == "[DONE]" {
                                    continue;
                                }

                                if let Ok(event) =
                                    serde_json::from_str::<AnthropicStreamEvent>(data)
                                {
                                    match event {
                                        AnthropicStreamEvent::ContentBlockStart {
                                            index: _,
                                            content_block,
                                        } => match content_block {
                                            AnthropicContentBlock::Text { .. }
                                            | AnthropicContentBlock::Thinking { .. } => {}
                                            AnthropicContentBlock::ToolUse { id, name, input } => {
                                                if !text_content.is_empty() {
                                                    content_blocks.push(ContentBlock::Text {
                                                        text: std::mem::take(&mut text_content),
                                                    });
                                                }
                                                current_tool_id = id.clone();
                                                current_tool_name = name.clone();
                                                current_tool_input =
                                                    Self::initial_tool_input_json(&input)
                                                        .unwrap_or_default();
                                                let safe_name = super::safe_stream_tool_name(&name);
                                                if !crate::llm::send_stream_event(
                                                    &tx,
                                                    StreamEvent::ToolUseStart {
                                                        id,
                                                        name: safe_name,
                                                    },
                                                    &stream_cancellation,
                                                )
                                                .await
                                                {
                                                    return;
                                                }
                                                if !current_tool_input.is_empty() {
                                                    if first_token_ms.is_none() {
                                                        first_token_ms = Some(
                                                            request_started_at.elapsed().as_millis()
                                                                as u64,
                                                        );
                                                    }
                                                    if !crate::llm::send_stream_event(
                                                        &tx,
                                                        StreamEvent::ToolUseInputDelta {
                                                            id: Some(current_tool_id.clone()),
                                                            delta: current_tool_input.clone(),
                                                        },
                                                        &stream_cancellation,
                                                    )
                                                    .await
                                                    {
                                                        return;
                                                    }
                                                }
                                            }
                                        },
                                        AnthropicStreamEvent::ContentBlockDelta {
                                            index: _,
                                            delta,
                                        } => match delta {
                                            AnthropicDelta::Text { text } => {
                                                if first_token_ms.is_none() {
                                                    first_token_ms = Some(
                                                        request_started_at.elapsed().as_millis()
                                                            as u64,
                                                    );
                                                }
                                                text_content.push_str(&text);
                                                if !crate::llm::send_stream_event(
                                                    &tx,
                                                    StreamEvent::TextDelta(text),
                                                    &stream_cancellation,
                                                )
                                                .await
                                                {
                                                    return;
                                                }
                                            }
                                            AnthropicDelta::Thinking { thinking } => {
                                                if thinking.is_empty() {
                                                    continue;
                                                }
                                                if first_token_ms.is_none() {
                                                    first_token_ms = Some(
                                                        request_started_at.elapsed().as_millis()
                                                            as u64,
                                                    );
                                                }
                                                if !crate::llm::send_stream_event(
                                                    &tx,
                                                    StreamEvent::ReasoningDelta(thinking),
                                                    &stream_cancellation,
                                                )
                                                .await
                                                {
                                                    return;
                                                }
                                            }
                                            AnthropicDelta::Signature { .. } => {}
                                            AnthropicDelta::InputJson { partial_json } => {
                                                if first_token_ms.is_none() {
                                                    first_token_ms = Some(
                                                        request_started_at.elapsed().as_millis()
                                                            as u64,
                                                    );
                                                }
                                                current_tool_input.push_str(&partial_json);
                                                if !crate::llm::send_stream_event(
                                                    &tx,
                                                    StreamEvent::ToolUseInputDelta {
                                                        id: Some(current_tool_id.clone()),
                                                        delta: partial_json,
                                                    },
                                                    &stream_cancellation,
                                                )
                                                .await
                                                {
                                                    return;
                                                }
                                            }
                                        },
                                        AnthropicStreamEvent::ContentBlockStop { index: _ }
                                            if !current_tool_id.is_empty() =>
                                        {
                                            let tool_id = std::mem::take(&mut current_tool_id);
                                            let tool_name = std::mem::take(&mut current_tool_name);
                                            let tool_input =
                                                std::mem::take(&mut current_tool_input);
                                            content_blocks.push(super::sanitize_tool_use_block(
                                                tool_id,
                                                tool_name,
                                                |name| {
                                                    if tool_input.trim().is_empty() {
                                                        serde_json::Value::Object(
                                                            Default::default(),
                                                        )
                                                    } else {
                                                        serde_json::from_str(&tool_input)
                                                            .unwrap_or_else(|e| {
                                                                tracing::warn!(
                                                                    "Failed to parse tool input JSON for tool '{}': {}",
                                                                    name, e
                                                                );
                                                                let preview =
                                                                    super::bound_malformed_tool_args_preview(
                                                                        &tool_input,
                                                                    );
                                                                serde_json::json!({
                                                                    "__parse_error": format!(
                                                                        "Malformed tool arguments: {}. Raw input: {}",
                                                                        e, preview
                                                                    )
                                                                })
                                                            })
                                                    }
                                                },
                                            ));
                                        }
                                        AnthropicStreamEvent::MessageStart { message } => {
                                            response_id = message.id;
                                            response_model = message.model;
                                            response_object = message.message_type;
                                            usage = message.usage;
                                        }
                                        AnthropicStreamEvent::MessageDelta {
                                            delta,
                                            usage: msg_usage,
                                        } => {
                                            stop_reason = Some(delta.stop_reason);
                                            if let Some(input) = msg_usage.input_tokens {
                                                usage.input_tokens = input;
                                            }
                                            usage.cache_read_input_tokens = msg_usage
                                                .cache_read_input_tokens
                                                .or(usage.cache_read_input_tokens);
                                            usage.cache_creation_input_tokens = msg_usage
                                                .cache_creation_input_tokens
                                                .or(usage.cache_creation_input_tokens);
                                            usage.output_tokens = msg_usage.output_tokens;
                                        }
                                        AnthropicStreamEvent::MessageStop => {
                                            let usage = usage.token_usage();
                                            if !text_content.is_empty() {
                                                content_blocks.push(ContentBlock::Text {
                                                    text: std::mem::take(&mut text_content),
                                                });
                                            }
                                            crate::telemetry::record_llm_usage(
                                                usage.prompt_tokens,
                                                usage.completion_tokens,
                                                usage.total_tokens,
                                                stop_reason.as_deref(),
                                            );

                                            let response = LlmResponse {
                                                message: Message {
                                                    role: "assistant".to_string(),
                                                    content: std::mem::take(&mut content_blocks),
                                                    reasoning_content: None,
                                                    transcript_text: None,
                                                    transcript_visibility: Default::default(),
                                                },
                                                usage: usage.clone(),
                                                stop_reason: stop_reason.clone(),
                                                token_logprobs: Vec::new(),
                                                meta: Some(LlmResponseMeta {
                                                    provider: Some(provider_name.clone()),
                                                    request_model: Some(request_model.clone()),
                                                    request_url: Some(request_url.clone()),
                                                    response_id: response_id.clone(),
                                                    response_model: response_model.clone(),
                                                    response_object: response_object.clone(),
                                                    first_token_ms,
                                                    duration_ms: Some(
                                                        request_started_at.elapsed().as_millis()
                                                            as u64,
                                                    ),
                                                }),
                                            };
                                            emitted_done = true;
                                            let _ = crate::llm::send_stream_event(
                                                &tx,
                                                StreamEvent::Done(response),
                                                &stream_cancellation,
                                            )
                                            .await;
                                        }
                                        AnthropicStreamEvent::Error { error } => {
                                            tracing::error!(
                                                error_type = %error.error_type,
                                                message = %error.message,
                                                "Anthropic SSE stream returned inline error"
                                            );
                                            stream_failed = true;
                                            break 'stream;
                                        }
                                        _ => {}
                                    }
                                }
                            }
                        }
                    }
                }
                if let Err(error) = utf8_decoder.finish() {
                    tracing::error!(%error, "Anthropic stream ended inside a UTF-8 code point");
                } else if !emitted_done
                    && !stream_failed
                    && !stream_cancellation.is_cancelled()
                    && !tx.is_closed()
                {
                    // Some Anthropic-compatible proxies (and test servers) ignore
                    // `"stream": true` and return one complete JSON response body.
                    let trimmed = buffer.trim();
                    if trimmed.starts_with('{') {
                        if let Ok(parsed) = serde_json::from_str::<AnthropicResponse>(trimmed) {
                            let response = Self::response_to_llm(
                                parsed,
                                &provider_name,
                                &request_model,
                                &request_url,
                                first_token_ms,
                                request_started_at.elapsed().as_millis() as u64,
                            );
                            let _ = crate::llm::send_stream_event(
                                &tx,
                                StreamEvent::Done(response),
                                &stream_cancellation,
                            )
                            .await;
                        }
                    }
                }
            });

            Ok(rx)
        }
    }
}

// Anthropic API response types (private)
#[derive(Debug, Deserialize)]
pub(crate) struct AnthropicResponse {
    #[serde(default)]
    pub(crate) id: Option<String>,
    #[serde(default)]
    pub(crate) model: Option<String>,
    #[serde(rename = "type", default)]
    pub(crate) response_type: Option<String>,
    pub(crate) content: Vec<AnthropicContentBlock>,
    pub(crate) stop_reason: String,
    pub(crate) usage: AnthropicUsage,
}

#[derive(Debug, Deserialize)]
#[serde(tag = "type")]
pub(crate) enum AnthropicContentBlock {
    #[serde(rename = "text")]
    Text { text: String },
    #[serde(rename = "tool_use")]
    ToolUse {
        id: String,
        name: String,
        input: serde_json::Value,
    },
    #[serde(rename = "thinking")]
    Thinking {
        #[serde(default, rename = "thinking")]
        _thinking: String,
        #[serde(default, rename = "signature")]
        _signature: String,
    },
}

#[derive(Debug, Default, Deserialize)]
pub(crate) struct AnthropicUsage {
    pub(crate) input_tokens: usize,
    pub(crate) output_tokens: usize,
    pub(crate) cache_read_input_tokens: Option<usize>,
    pub(crate) cache_creation_input_tokens: Option<usize>,
}

impl AnthropicUsage {
    fn token_usage(&self) -> TokenUsage {
        // Messages reports cache buckets separately; SDK input totals include them once.
        let prompt_tokens = self
            .input_tokens
            .saturating_add(self.cache_read_input_tokens.unwrap_or(0))
            .saturating_add(self.cache_creation_input_tokens.unwrap_or(0));
        TokenUsage {
            prompt_tokens,
            completion_tokens: self.output_tokens,
            total_tokens: prompt_tokens.saturating_add(self.output_tokens),
            cache_read_tokens: self.cache_read_input_tokens,
            cache_write_tokens: self.cache_creation_input_tokens,
        }
    }
}

#[cfg(test)]
#[path = "anthropic_usage_tests.rs"]
mod usage_tests;

#[derive(Debug, Deserialize)]
#[serde(tag = "type")]
#[allow(dead_code)]
pub(crate) enum AnthropicStreamEvent {
    #[serde(rename = "message_start")]
    MessageStart { message: AnthropicMessageStart },
    #[serde(rename = "content_block_start")]
    ContentBlockStart {
        index: usize,
        content_block: AnthropicContentBlock,
    },
    #[serde(rename = "content_block_delta")]
    ContentBlockDelta { index: usize, delta: AnthropicDelta },
    #[serde(rename = "content_block_stop")]
    ContentBlockStop { index: usize },
    #[serde(rename = "message_delta")]
    MessageDelta {
        delta: AnthropicMessageDeltaData,
        usage: AnthropicOutputUsage,
    },
    #[serde(rename = "message_stop")]
    MessageStop,
    #[serde(rename = "ping")]
    Ping,
    #[serde(rename = "error")]
    Error { error: AnthropicError },
}

#[derive(Debug, Deserialize)]
pub(crate) struct AnthropicMessageStart {
    #[serde(default)]
    pub(crate) id: Option<String>,
    #[serde(default)]
    pub(crate) model: Option<String>,
    #[serde(rename = "type", default)]
    pub(crate) message_type: Option<String>,
    pub(crate) usage: AnthropicUsage,
}

#[derive(Debug, Deserialize)]
#[serde(tag = "type")]
pub(crate) enum AnthropicDelta {
    #[serde(rename = "text_delta")]
    Text { text: String },
    #[serde(rename = "thinking_delta")]
    Thinking { thinking: String },
    #[serde(rename = "signature_delta")]
    Signature {
        #[serde(rename = "signature")]
        _signature: String,
    },
    #[serde(rename = "input_json_delta")]
    InputJson { partial_json: String },
}

#[derive(Debug, Deserialize)]
pub(crate) struct AnthropicMessageDeltaData {
    pub(crate) stop_reason: String,
}

#[derive(Debug, Deserialize)]
pub(crate) struct AnthropicOutputUsage {
    pub(crate) output_tokens: usize,
    pub(crate) input_tokens: Option<usize>,
    pub(crate) cache_read_input_tokens: Option<usize>,
    pub(crate) cache_creation_input_tokens: Option<usize>,
}

#[derive(Debug, Deserialize)]
#[allow(dead_code)]
pub(crate) struct AnthropicError {
    #[serde(rename = "type")]
    pub(crate) error_type: String,
    pub(crate) message: String,
}

// ============================================================================
// Tests
// ============================================================================

#[cfg(test)]
#[path = "anthropic/forced_tool_tests.rs"]
mod forced_tool_tests;

#[cfg(test)]
#[path = "anthropic/tool_result_batch_tests.rs"]
mod tool_result_batch_tests;

#[cfg(test)]
mod tests {
    use super::*;
    use crate::llm::types::{Message, ToolDefinition};

    fn make_client() -> AnthropicClient {
        AnthropicClient::new("test-key".to_string(), "claude-opus-4-6".to_string())
    }

    fn budget_client() -> AnthropicClient {
        AnthropicClient::new("test-key".into(), "claude-sonnet-4-20250514".into())
    }

    #[test]
    fn test_build_request_basic() {
        let client = make_client();
        let messages = vec![Message::user("Hello")];
        let req = client.build_request(&messages, None, &[]);

        assert_eq!(req["model"], "claude-opus-4-6");
        assert_eq!(req["max_tokens"], DEFAULT_MAX_TOKENS);
        assert!(req["thinking"].is_null());
    }

    #[test]
    fn test_build_request_with_thinking_budget() {
        let client = budget_client()
            .with_max_tokens(16_000)
            .with_thinking_budget(10_000);
        let messages = vec![Message::user("Think carefully.")];
        let req = client.build_request(&messages, None, &[]);

        // thinking block must be present
        assert_eq!(req["thinking"]["type"], "enabled");
        assert_eq!(req["thinking"]["budget_tokens"], 10_000);
        // temperature must be 1.0 when thinking is enabled
        assert_eq!(req["temperature"], 1.0_f64);
    }

    #[test]
    fn claude_effort_uses_output_config_and_leaves_answer_room() {
        let client = make_client().with_reasoning_effort("high");
        let req = client.build_request(&[Message::user("fix the bug")], None, &[]);

        assert_eq!(req["thinking"]["type"], "adaptive");
        assert!(req["thinking"].get("budget_tokens").is_none());
        assert_eq!(req["output_config"]["effort"], "high");
        assert!(req["max_tokens"].as_u64().unwrap() >= 65_536);
    }

    #[test]
    fn claude_low_effort_keeps_room_for_a_full_answer() {
        let client = make_client().with_reasoning_effort("low");
        let req = client.build_request(&[Message::user("fix the bug")], None, &[]);

        assert_eq!(req["output_config"]["effort"], "low");
        assert!(req["max_tokens"].as_u64().unwrap() >= 65_536);
    }

    #[test]
    fn glm_effort_token_is_the_provider_parameter() {
        let client =
            AnthropicClient::new("test-key".into(), "glm-5.3".into()).with_reasoning_effort("max");
        let req = client.build_request(&[Message::user("fix the bug")], None, &[]);

        assert_eq!(req["reasoning_effort"], "max");
        assert!(req["thinking"].get("budget_tokens").is_none());
        assert!(req["max_tokens"].as_u64().unwrap() >= 65_536);
    }

    #[test]
    fn oversized_thinking_budget_is_omitted_on_the_default_window() {
        // A legacy 16384 thinking budget does not fit the 8192 window. Sending
        // it would be an invalid Anthropic request and a long hidden think.
        let client = budget_client().with_thinking_budget(16_384);
        let req = client.build_request(&[Message::user("fix the bug")], None, &[]);

        assert_eq!(req["max_tokens"], DEFAULT_MAX_TOKENS);
        assert!(req["thinking"].is_null());
    }

    #[test]
    fn glm_defaults_do_not_derive_from_host_budgets() {
        for model in ["glm-5.3", "glm-5.3-flash", "glm-5.3-flashx"] {
            for budget in [None, Some(2048), Some(65536)] {
                let mut client = AnthropicClient::new("test-key".into(), model.into());
                client.thinking_budget = budget;
                let request = client.build_request(&[Message::user("hi")], None, &[]);
                assert!(request.get("thinking").is_none(), "{request}");
                assert!(request.get("reasoning_effort").is_none(), "{request}");
                assert_eq!(request["max_tokens"], DEFAULT_MAX_TOKENS);
            }
        }
    }

    #[test]
    fn thinking_budget_that_fits_stays_under_the_answer_reserve() {
        let client = budget_client().with_thinking_budget(2_048);
        let req = client.build_request(&[Message::user("fix the bug")], None, &[]);

        assert_eq!(req["max_tokens"], DEFAULT_MAX_TOKENS);
        assert_eq!(req["thinking"]["budget_tokens"], 2_048);
    }

    #[test]
    fn thinking_delta_deserializes_for_the_stream_parser() {
        let event: AnthropicStreamEvent = serde_json::from_str(
            r#"{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"look at the call site"}}"#,
        )
        .expect("thinking delta");
        match event {
            AnthropicStreamEvent::ContentBlockDelta { delta, .. } => match delta {
                AnthropicDelta::Thinking { thinking } => {
                    assert_eq!(thinking, "look at the call site");
                }
                other => panic!("unexpected delta: {other:?}"),
            },
            other => panic!("unexpected event: {other:?}"),
        }

        let signature: AnthropicStreamEvent = serde_json::from_str(
            r#"{"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"abc"}}"#,
        )
        .expect("signature delta");
        assert!(matches!(
            signature,
            AnthropicStreamEvent::ContentBlockDelta {
                delta: AnthropicDelta::Signature { .. },
                ..
            }
        ));
    }

    #[test]
    fn test_build_request_thinking_overrides_temperature() {
        // Even if temperature was set, thinking forces it to 1.0
        let client = budget_client()
            .with_temperature(0.5)
            .with_thinking_budget(5_000);
        let messages = vec![Message::user("Test")];
        let req = client.build_request(&messages, None, &[]);

        assert_eq!(req["temperature"], 1.0_f64);
        assert_eq!(req["thinking"]["budget_tokens"], 5_000);
    }

    #[test]
    fn test_build_request_no_thinking_uses_temperature() {
        let client = make_client().with_temperature(0.7);
        let messages = vec![Message::user("Test")];
        let req = client.build_request(&messages, None, &[]);

        // Use approximate comparison for f64
        let temp = req["temperature"].as_f64().unwrap();
        assert!((temp - 0.7).abs() < 0.01);
        assert!(req["thinking"].is_null());
    }

    #[test]
    fn test_build_request_with_system_prompt() {
        let client = make_client();
        let messages = vec![Message::user("Hello")];
        let req = client.build_request(&messages, Some("You are helpful."), &[]);

        let system = &req["system"];
        assert!(system.is_array());
        assert_eq!(system[0]["type"], "text");
        assert_eq!(system[0]["text"], "You are helpful.");
        assert!(system[0]["cache_control"].is_object());
    }

    #[test]
    fn test_build_request_with_tools() {
        let client = make_client();
        let messages = vec![Message::user("Use a tool")];
        let tools = vec![ToolDefinition {
            name: "read_file".to_string(),
            description: "Read a file".to_string(),
            parameters: serde_json::json!({"type": "object", "properties": {}}),
        }];
        let req = client.build_request(&messages, None, &tools);

        assert!(req["tools"].is_array());
        assert_eq!(req["tools"][0]["name"], "read_file");
        // Last tool should have cache_control
        assert!(req["tools"][0]["cache_control"].is_object());
    }

    #[test]
    fn test_build_request_thinking_budget_sets_max_tokens() {
        // max_tokens is still respected when thinking is enabled
        let client = budget_client()
            .with_max_tokens(16_000)
            .with_thinking_budget(8_000);
        let messages = vec![Message::user("Test")];
        let req = client.build_request(&messages, None, &[]);

        assert_eq!(req["max_tokens"], 16_000);
        assert_eq!(req["thinking"]["budget_tokens"], 8_000);
    }

    #[test]
    fn test_apply_directive_forces_tool_choice() {
        let mut req = serde_json::json!({ "model": "m", "messages": [] });
        let directive = structured::StructuredDirective {
            force_tool: Some("emit_person".to_string()),
            response_format: None,
            validation_schema: None,
        };
        make_client().apply_directive(&mut req, &directive);
        assert_eq!(req["tool_choice"]["type"], "tool");
        assert_eq!(req["tool_choice"]["name"], "emit_person");
    }

    #[test]
    fn a_forced_tool_turns_thinking_off_except_for_always_reasoning_glm() {
        let directive = structured::StructuredDirective {
            force_tool: Some("emit_person".to_string()),
            response_format: None,
            validation_schema: None,
        };
        let claude = AnthropicClient::new("k".to_string(), "claude-sonnet-4-6".to_string())
            .with_reasoning_effort("high");
        let mut req = claude.build_request(&[Message::user("x")], None, &[]);
        assert_eq!(req["thinking"]["type"], "adaptive");
        claude.apply_directive(&mut req, &directive);
        assert_eq!(
            req["thinking"]["type"], "disabled",
            "thinking with a forced tool_choice is refused"
        );
        assert_eq!(req["tool_choice"]["name"], "emit_person");

        let unforced = claude.build_request(&[Message::user("x")], None, &[]);
        let mut kept = unforced.clone();
        claude.apply_directive(&mut kept, &structured::StructuredDirective::default());
        assert_eq!(kept, unforced, "no forced tool, no change");

        let glm = AnthropicClient::new("k".to_string(), "glm-5.3".to_string());
        let mut req = glm.build_request(&[Message::user("x")], None, &[]);
        glm.apply_directive(&mut req, &directive);
        assert_ne!(req["thinking"]["type"], "disabled");
        assert!(req.get("reasoning_effort").is_none());
    }

    #[test]
    fn test_apply_directive_ignores_response_format() {
        // Anthropic has no response_format; both a response_format-only and an
        // empty directive must be no-ops.
        let mut req = serde_json::json!({ "model": "m" });
        make_client().apply_directive(
            &mut req,
            &structured::StructuredDirective {
                force_tool: None,
                response_format: Some(structured::ResponseFormat::JsonObject),
                validation_schema: None,
            },
        );
        assert!(req.get("response_format").is_none());
        assert!(req.get("tool_choice").is_none());
    }

    #[test]
    fn test_native_structured_support_is_forced_tool() {
        assert_eq!(
            make_client().native_structured_support(),
            structured::NativeStructuredSupport::ForcedTool
        );
    }

    #[test]
    fn build_request_marks_the_final_message_as_the_conversation_breakpoint() {
        let client = AnthropicClient::new("test-key".to_string(), "claude-sonnet-4".to_string());
        let messages = vec![
            Message::user("first turn"),
            Message::assistant("first reply"),
            Message::user("second turn"),
        ];
        let request = client.build_request(
            &messages,
            Some("system"),
            &[ToolDefinition {
                name: "bash".to_string(),
                description: "run".to_string(),
                parameters: serde_json::json!({}),
            }],
        );
        let wire_messages = request["messages"].as_array().unwrap();
        assert_eq!(wire_messages.len(), 3);
        // Earlier messages keep their plain block content, unmarked.
        let earlier = wire_messages[0]["content"].as_array().unwrap();
        assert_eq!(earlier[0]["text"], "first turn");
        assert!(earlier[0].get("cache_control").is_none());
        // The penultimate and final messages both carry ephemeral breakpoints.
        let penultimate = &wire_messages[1];
        let penultimate_blocks = penultimate["content"].as_array().unwrap();
        assert_eq!(penultimate_blocks.len(), 1);
        assert_eq!(penultimate_blocks[0]["text"], "first reply");
        assert_eq!(penultimate_blocks[0]["cache_control"]["type"], "ephemeral");
        // The final message becomes a cache-marked block.
        let last = wire_messages.last().unwrap();
        let blocks = last["content"].as_array().unwrap();
        assert_eq!(blocks.len(), 1);
        assert_eq!(blocks[0]["type"], "text");
        assert_eq!(blocks[0]["text"], "second turn");
        assert_eq!(blocks[0]["cache_control"]["type"], "ephemeral");

        // Four breakpoints: system, tools, penultimate message, final message.
        let serialized = serde_json::to_string(&request).unwrap();
        let breakpoint_count = serialized.matches("cache_control").count();
        assert_eq!(breakpoint_count, 4, "breakpoint budget: {serialized}");
    }

    #[test]
    fn build_request_strips_schema_examples_and_preserves_penultimate_breakpoint() {
        let client = AnthropicClient::new("test-key".to_string(), "claude-sonnet-4".to_string());
        let turn_one = client.build_request(
            &[
                Message::user("go"),
                Message::assistant("ok"),
                Message::tool_result("c1", "result\n\n[host verification state]", false),
            ],
            Some("system"),
            &[ToolDefinition {
                name: "read".to_string(),
                description: "Read file".to_string(),
                parameters: serde_json::json!({
                    "type": "object",
                    "properties": {"file_path": {"type": "string"}},
                    "examples": [{"file_path": "src/main.rs"}]
                }),
            }],
        );
        let turn_two = client.build_request(
            &[
                Message::user("go"),
                Message::assistant("ok"),
                Message::tool_result("c1", "result", false),
                Message::assistant("done"),
            ],
            Some("system"),
            &[ToolDefinition {
                name: "read".to_string(),
                description: "Read file".to_string(),
                parameters: serde_json::json!({
                    "type": "object",
                    "properties": {"file_path": {"type": "string"}},
                    "examples": [{"file_path": "src/main.rs"}]
                }),
            }],
        );
        assert!(turn_one["tools"][0]["input_schema"]
            .get("examples")
            .is_none());
        assert_eq!(
            turn_one["tools"][0]["input_schema"]["properties"]["file_path"]["type"],
            "string"
        );
        assert_eq!(
            turn_one["messages"][1]["content"][0]["cache_control"]["type"],
            "ephemeral"
        );
        assert_eq!(
            turn_two["messages"][2]["content"][0]["cache_control"]["type"],
            "ephemeral"
        );
        let mut turn_one_penultimate = turn_one["messages"][1].clone();
        turn_one_penultimate["content"][0]
            .as_object_mut()
            .unwrap()
            .remove("cache_control");
        assert_eq!(
            turn_one_penultimate, turn_two["messages"][1],
            "earlier message prefix stays identical even when transient tail verification text disappears next turn"
        );
    }

    #[test]
    fn build_request_marks_block_content_on_its_last_block() {
        let client = AnthropicClient::new("test-key".to_string(), "claude-sonnet-4".to_string());
        let mut final_message = Message::assistant("done");
        final_message
            .content
            .push(crate::llm::ContentBlock::ToolUse {
                id: "tu-1".to_string(),
                name: "bash".to_string(),
                input: serde_json::json!({"command": "ls"}),
            });
        let request = client.build_request(&[final_message], None, &[]);
        let last = request["messages"].as_array().unwrap().last().unwrap();
        let blocks = last["content"].as_array().unwrap();
        assert_eq!(blocks.len(), 2);
        assert!(
            blocks[0].get("cache_control").is_none(),
            "only the last block carries the breakpoint"
        );
        assert_eq!(blocks[1]["cache_control"]["type"], "ephemeral");
    }

    #[test]
    fn mark_message_cache_breakpoint_skips_empty_text_and_thinking_blocks() {
        let mut empty_str = serde_json::json!({"role": "user", "content": ""});
        AnthropicClient::mark_message_cache_breakpoint(&mut empty_str);
        assert_eq!(empty_str["content"], "");

        let mut trailing_thinking = serde_json::json!({
            "role": "assistant",
            "content": [
                {"type": "tool_use", "id": "tu-1", "name": "read", "input": {}},
                {"type": "text", "text": ""},
                {"type": "thinking", "thinking": "step"},
                {"type": "redacted_thinking", "data": "abc"}
            ]
        });
        AnthropicClient::mark_message_cache_breakpoint(&mut trailing_thinking);
        let blocks = trailing_thinking["content"].as_array().unwrap();
        assert_eq!(blocks[0]["cache_control"]["type"], "ephemeral");
        assert!(blocks[1].get("cache_control").is_none());
        assert!(blocks[2].get("cache_control").is_none());
        assert!(blocks[3].get("cache_control").is_none());
    }

    #[test]
    fn with_minimal_reasoning_drops_to_lowest_level_or_clears_budget() {
        let glm = AnthropicClient::new("test-key".to_string(), "glm-5.3".to_string())
            .with_reasoning_effort("max");
        assert!(glm.with_minimal_reasoning().is_some());
        let caps_lowest = glm
            .reasoning_capabilities
            .as_ref()
            .and_then(|c| c.lowest_effort());
        assert_eq!(caps_lowest, Some("low"));

        let claude = AnthropicClient::new("test-key".to_string(), "claude-sonnet-4-6".to_string())
            .with_reasoning_effort("max");
        assert!(claude.with_minimal_reasoning().is_some());

        let budget_claude = AnthropicClient::new(
            "test-key".to_string(),
            "claude-sonnet-4-20250514".to_string(),
        )
        .with_thinking_budget(4096);
        assert!(budget_claude.with_minimal_reasoning().is_some());
    }
}
