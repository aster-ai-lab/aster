//! OpenAI-compatible LLM client

use super::http::{default_http_client, join_chat_completions_url, normalize_base_url, HttpClient};
use super::structured;
use super::types::*;
use super::{LlmClient, ModelGenerationPool};
use crate::llm::types::{ToolResultContent, ToolResultContentField};
use crate::retry::{AttemptOutcome, RetryConfig};
use anyhow::{Context, Result};
use async_trait::async_trait;
use futures::StreamExt;
use serde::Deserialize;

const IMAGE_WITHHELD: &str =
    "[image withheld: this model accepts text input only; inspect the file with tools]";
use std::collections::HashMap;
use std::sync::Arc;
use std::time::Instant;
use tokio::sync::mpsc;

/// OpenAI client
#[derive(Clone)]
pub struct OpenAiClient {
    pub(crate) provider_name: String,
    pub(crate) api_key: SecretString,
    pub(crate) model: String,
    pub(crate) base_url: String,
    pub(crate) chat_completions_path: String,
    pub(crate) headers: HashMap<String, String>,
    pub(crate) temperature: Option<f32>,
    pub(crate) max_tokens: Option<usize>,
    pub(crate) reasoning_effort: Option<String>,
    pub(crate) reasoning_capabilities: Option<crate::config::ReasoningCapabilities>,
    pub(crate) logprobs: bool,
    pub(crate) top_logprobs: Option<usize>,
    pub(crate) http: Arc<dyn HttpClient>,
    pub(crate) retry_config: RetryConfig,
    pub(crate) native_structured_support: structured::NativeStructuredSupport,
    /// The model declares text-only input: images become a text note instead
    /// of an `image_url` part the provider rejects.
    pub(crate) text_only_input: bool,
}

impl OpenAiClient {
    pub(crate) fn parse_tool_arguments(tool_name: &str, arguments: &str) -> serde_json::Value {
        if arguments.trim().is_empty() {
            return serde_json::Value::Object(Default::default());
        }

        serde_json::from_str(arguments).unwrap_or_else(|e| {
            tracing::warn!(
                "Failed to parse tool arguments JSON for tool '{}': {}",
                tool_name,
                e
            );
            let preview = super::bound_malformed_tool_args_preview(arguments);
            serde_json::json!({
                "__parse_error": format!(
                    "Malformed tool arguments: {}. Raw input: {}",
                    e, preview
                )
            })
        })
    }

    // A delta carries new bytes even when it repeats earlier content. Only
    // explicit message snapshots use merge_stream_text's replay handling.
    // Take ownership so callers that already hold a String (serde delta) do
    // not pay a second heap copy into StreamEvent::TextDelta / ReasoningDelta.
    pub(crate) fn append_stream_delta(
        text_content: &mut String,
        incoming: String,
    ) -> Option<String> {
        if incoming.is_empty() {
            return None;
        }
        text_content.push_str(&incoming);
        Some(incoming)
    }

    /// Merge a full-message snapshot into the accumulator without recloning the
    /// growing body when the provider re-sends the whole prefix each tick.
    pub(crate) fn merge_stream_text(text_content: &mut String, incoming: String) -> Option<String> {
        if incoming.is_empty() {
            return None;
        }
        if text_content.is_empty() {
            text_content.push_str(&incoming);
            return Some(incoming);
        }
        if incoming.as_str() == text_content.as_str() || text_content.ends_with(incoming.as_str()) {
            return None;
        }
        // If incoming contains text_content as a prefix (incoming is the full content),
        // replace text_content instead of appending (avoids duplicate full content)
        if incoming.starts_with(text_content.as_str()) && incoming.len() > text_content.len() {
            let suffix = incoming[text_content.len()..].to_string();
            if suffix.is_empty() {
                return None;
            }
            *text_content = incoming;
            return Some(suffix);
        }
        if let Some(suffix) = incoming.strip_prefix(text_content.as_str()) {
            if suffix.is_empty() {
                return None;
            }
            let owned = suffix.to_string();
            text_content.push_str(&owned);
            return Some(owned);
        }
        text_content.push_str(&incoming);
        Some(incoming)
    }

    pub fn new(api_key: String, model: String) -> Self {
        Self {
            provider_name: "openai".to_string(),
            api_key: SecretString::new(api_key),
            reasoning_capabilities: crate::config::documented_reasoning(
                crate::config::ProviderProtocol::Openai,
                &model,
            ),
            model,
            base_url: "https://api.openai.com".to_string(),
            chat_completions_path: "/v1/chat/completions".to_string(),
            headers: HashMap::new(),
            temperature: None,
            max_tokens: None,
            reasoning_effort: None,
            logprobs: false,
            top_logprobs: None,
            http: default_http_client(),
            retry_config: RetryConfig::default(),
            native_structured_support: structured::NativeStructuredSupport::JsonSchema,
            text_only_input: false,
        }
    }

    pub fn with_text_only_input(mut self, text_only: bool) -> Self {
        self.text_only_input = text_only;
        self
    }

    fn image_part(&self, source: &ImageSource) -> serde_json::Value {
        if self.text_only_input {
            return serde_json::json!({ "type": "text", "text": IMAGE_WITHHELD });
        }
        serde_json::json!({
            "type": "image_url",
            "image_url": {
                "url": format!("data:{};base64,{}", source.media_type, source.data),
            }
        })
    }

    pub fn with_base_url(mut self, base_url: String) -> Self {
        self.base_url = normalize_base_url(&base_url);
        if self
            .reasoning_capabilities
            .as_ref()
            .is_none_or(|caps| caps.source() == "documented")
        {
            self.reasoning_capabilities = crate::config::documented_at(
                crate::config::ProviderProtocol::Openai,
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

    pub fn with_chat_completions_path(mut self, path: impl Into<String>) -> Self {
        let path = path.into();
        self.chat_completions_path = if path.starts_with('/') {
            path
        } else {
            format!("/{}", path)
        };
        self
    }

    pub fn with_temperature(mut self, temperature: f32) -> Self {
        self.temperature = Some(temperature);
        self
    }

    pub fn with_headers(mut self, headers: HashMap<String, String>) -> Self {
        self.headers = headers;
        self
    }

    pub fn with_max_tokens(mut self, max_tokens: usize) -> Self {
        self.max_tokens = Some(max_tokens);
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

    pub fn with_logprobs(mut self, enabled: bool) -> Self {
        self.logprobs = enabled;
        self
    }

    pub fn with_top_logprobs(mut self, top_logprobs: usize) -> Self {
        self.logprobs = true;
        self.top_logprobs = Some(top_logprobs);
        self
    }

    pub fn with_retry_config(mut self, retry_config: RetryConfig) -> Self {
        self.retry_config = retry_config;
        self
    }

    pub fn with_native_structured_support(
        mut self,
        support: structured::NativeStructuredSupport,
    ) -> Self {
        self.native_structured_support = support;
        self
    }

    pub fn with_http_client(mut self, http: Arc<dyn HttpClient>) -> Self {
        self.http = http;
        self
    }

    pub(crate) fn request_headers(&self) -> Vec<(String, String)> {
        let mut headers = Vec::with_capacity(self.headers.len() + 1);
        let has_authorization = self
            .headers
            .keys()
            .any(|key| key.eq_ignore_ascii_case("authorization"));
        if !has_authorization {
            headers.push((
                "Authorization".to_string(),
                format!("Bearer {}", self.api_key.expose()),
            ));
        }
        headers.extend(
            self.headers
                .iter()
                .map(|(key, value)| (key.clone(), value.clone())),
        );
        super::http::invocation_headers(headers)
    }

    fn tool_result_wire_message(
        &self,
        tool_use_id: &str,
        content: &ToolResultContentField,
    ) -> serde_json::Value {
        let content_value = match content {
            ToolResultContentField::Text(s) => serde_json::json!(super::strip_nul(s)),
            ToolResultContentField::Blocks(blocks) => {
                let mut parts = Vec::new();
                let mut has_image = false;
                for block in blocks {
                    match block {
                        ToolResultContent::Text { text } => {
                            parts.push(serde_json::json!({
                                "type": "text",
                                "text": super::strip_nul(text),
                            }));
                        }
                        ToolResultContent::Image { source } => {
                            has_image |= !self.text_only_input;
                            parts.push(self.image_part(source));
                        }
                    }
                }
                if has_image {
                    serde_json::json!(parts)
                } else {
                    let text = parts
                        .iter()
                        .filter_map(|part| part.get("text")?.as_str())
                        .collect::<Vec<_>>()
                        .join("\n");
                    serde_json::json!(text)
                }
            }
        };
        serde_json::json!({
            "role": "tool",
            "tool_call_id": super::strip_nul(tool_use_id),
            "content": content_value,
        })
    }

    pub(crate) fn convert_messages(&self, messages: &[Message]) -> Vec<serde_json::Value> {
        let last_user_turn_idx = messages.iter().rposition(|m| {
            m.role == "user"
                && !m.content.is_empty()
                && !m
                    .content
                    .iter()
                    .all(|b| matches!(b, ContentBlock::ToolResult { .. }))
        });
        let mut wire = Vec::with_capacity(messages.len());
        for (idx, msg) in messages.iter().enumerate() {
            // Handle assistant messages — kimi-k2.5 requires the
            // `reasoning_content` field on assistant messages in thinking
            // mode, but completed prior user turns only need `""` rather
            // than replaying full historical CoT traces.
            if msg.role == "assistant" {
                let keep_reasoning = last_user_turn_idx.is_none_or(|boundary| idx > boundary);
                let rc = if keep_reasoning {
                    super::strip_nul(msg.reasoning_content.as_deref().unwrap_or(""))
                } else {
                    std::borrow::Cow::Borrowed("")
                };
                let tool_calls: Vec<_> = msg.tool_calls();
                if !tool_calls.is_empty() {
                    let text = msg.text();
                    wire.push(serde_json::json!({
                        "role": "assistant",
                        "content": super::strip_nul(&text),
                        "reasoning_content": rc,
                        "tool_calls": tool_calls.iter().map(|tc| {
                            let args = tc.args.to_string();
                            serde_json::json!({
                                "id": super::strip_nul(&tc.id),
                                "type": "function",
                                "function": {
                                    "name": super::strip_nul(&tc.name),
                                    "arguments": super::strip_nul(&args),
                                }
                            })
                        }).collect::<Vec<_>>(),
                    }));
                    continue;
                }
                let content = self.convert_non_tool_result_content(&msg.content);
                wire.push(serde_json::json!({
                    "role": "assistant",
                    "content": content,
                    "reasoning_content": rc,
                }));
                continue;
            }

            // Split any ToolResult blocks into standalone `role: "tool"` wire
            // messages so OpenAI-compatible Jinja chat templates never see
            // invalid `{}` objects inside `content: [...]`.
            let has_tool_result = msg
                .content
                .iter()
                .any(|block| matches!(block, ContentBlock::ToolResult { .. }));
            if has_tool_result {
                let mut other_blocks = Vec::new();
                for block in &msg.content {
                    match block {
                        ContentBlock::ToolResult {
                            tool_use_id,
                            content,
                            ..
                        } => {
                            wire.push(self.tool_result_wire_message(tool_use_id, content));
                        }
                        other => other_blocks.push(other.clone()),
                    }
                }
                if !other_blocks.is_empty() {
                    wire.push(serde_json::json!({
                        "role": msg.role,
                        "content": self.convert_non_tool_result_content(&other_blocks),
                    }));
                }
                continue;
            }

            wire.push(serde_json::json!({
                "role": msg.role,
                "content": self.convert_non_tool_result_content(&msg.content),
            }));
        }
        wire
    }

    fn convert_non_tool_result_content(&self, blocks: &[ContentBlock]) -> serde_json::Value {
        match blocks {
            [] => serde_json::json!(""),
            [single] => match single {
                ContentBlock::Text { text } => serde_json::json!(super::strip_nul(text)),
                ContentBlock::Image { source } => serde_json::json!([self.image_part(source)]),
                _ => serde_json::json!(""),
            },
            many => {
                let parts: Vec<serde_json::Value> = many
                    .iter()
                    .filter_map(|block| match block {
                        ContentBlock::Text { text } => Some(serde_json::json!({
                            "type": "text",
                            "text": super::strip_nul(text),
                        })),
                        ContentBlock::Image { source } => Some(self.image_part(source)),
                        ContentBlock::ToolUse { id, name, input } => {
                            let args = input.to_string();
                            Some(serde_json::json!({
                                "type": "function",
                                "id": super::strip_nul(id),
                                "function": {
                                    "name": super::strip_nul(name),
                                    "arguments": super::strip_nul(&args),
                                }
                            }))
                        }
                        ContentBlock::ToolResult { .. } | ContentBlock::GeminiState { .. } => None,
                    })
                    .collect();
                if parts.is_empty() {
                    serde_json::json!("")
                } else {
                    serde_json::json!(parts)
                }
            }
        }
    }

    pub(crate) fn convert_tools(&self, tools: &[ToolDefinition]) -> Vec<serde_json::Value> {
        self.render_tools(tools, true)
    }

    fn render_tools(&self, tools: &[ToolDefinition], compact: bool) -> Vec<serde_json::Value> {
        let deepseek = super::effort::is_deepseek_model(&self.model);
        tools
            .iter()
            .map(|t| {
                let parameters = if deepseek {
                    super::wire_tool_parameters_deepseek(&t.parameters, compact)
                } else {
                    super::wire_tool_parameters(&t.parameters)
                };
                serde_json::json!({
                    "type": "function",
                    "function": {
                        "name": t.name,
                        "description": t.description,
                        "parameters": parameters,
                    }
                })
            })
            .collect()
    }
}

impl OpenAiClient {
    /// Apply a structured-output directive to an OpenAI-compatible request.
    ///
    /// OpenAI-compatible APIs support both forced function `tool_choice` and
    /// native `response_format` (`json_object` / `json_schema` + `strict`).
    fn apply_directive(
        request: &mut serde_json::Value,
        directive: &structured::StructuredDirective,
    ) {
        if let Some(tool) = &directive.force_tool {
            request["tool_choice"] = serde_json::json!({
                "type": "function",
                "function": { "name": tool }
            });
        }
        if let Some(rf) = &directive.response_format {
            request["response_format"] = match rf {
                structured::ResponseFormat::JsonObject => {
                    serde_json::json!({ "type": "json_object" })
                }
                structured::ResponseFormat::JsonSchema { name, schema } => serde_json::json!({
                    "type": "json_schema",
                    "json_schema": { "name": name, "schema": schema, "strict": true }
                }),
            };
        }
    }

    fn request_reasoning_effort(&self) -> Option<&str> {
        let token = self.reasoning_effort.as_deref()?;
        self.reasoning_capabilities
            .as_ref()
            .filter(|caps| caps.supports(token))
            .map(|_| token)
    }

    fn request_max_tokens(&self) -> Option<usize> {
        if super::effort::is_deepseek_model(&self.model) {
            return self.max_tokens;
        }
        let Some(level) = self.request_reasoning_effort() else {
            return self.max_tokens;
        };
        let max = super::effort::resolved_max_tokens(self.max_tokens, 0, level);
        (self.max_tokens.is_some() || max > 0).then_some(max)
    }

    fn validate_request(&self, request: &serde_json::Value) -> Result<()> {
        if (request["tool_choice"].is_object() || request["tool_choice"] == "required")
            && super::effort::kimi_requires_automatic_tools(&self.model, &self.base_url)
        {
            return Err(super::NonRetryableLlmError::new(
                "Kimi requires automatic tools. Use structured JSON prompting instead of forcing a function."
            ).into());
        }
        super::effort::validate_selection(
            crate::config::ProviderProtocol::Openai,
            self.reasoning_capabilities.as_ref(),
            self.reasoning_effort.as_deref(),
        )
    }

    /// Build a chat-completions request body, optionally applying a directive.
    fn build_chat_request(
        &self,
        messages: &[Message],
        system: Option<&str>,
        tools: &[ToolDefinition],
        directive: Option<&structured::StructuredDirective>,
    ) -> serde_json::Value {
        let mut openai_messages = Vec::new();

        if let Some(sys) = system {
            openai_messages.push(serde_json::json!({
                "role": "system",
                "content": sys,
            }));
        }

        openai_messages.extend(self.convert_messages(messages));

        let mut request = serde_json::json!({
            "model": self.model,
            "messages": openai_messages,
        });
        if let Some(max) = self.request_max_tokens() {
            request["max_tokens"] = serde_json::json!(max);
        }

        if let Some(temp) = self.temperature {
            if !super::effort::is_kimi_fixed_temperature_model(&self.model) {
                request["temperature"] = serde_json::json!(temp);
            }
        }
        if super::effort::is_deepseek_model(&self.model) {
            // DeepSeek owns the output window for each effort. Forcing the
            // OpenAI floor here would cap a turn the provider already sizes.
            if let Some(level) = self.request_reasoning_effort() {
                request["reasoning_effort"] = serde_json::json!(level);
                request["thinking"] = serde_json::json!({
                    "type": if level == "none" { "disabled" } else { "enabled" }
                });
                if let Some(top_p) = super::effort::deepseek_thinking_top_p(level) {
                    request["top_p"] = serde_json::json!(top_p);
                }
            }
        } else if let Some(level) = self.request_reasoning_effort() {
            request["reasoning_effort"] = serde_json::json!(level);
        }
        if self.logprobs {
            request["logprobs"] = serde_json::json!(true);
            if let Some(top_logprobs) = self.top_logprobs {
                request["top_logprobs"] = serde_json::json!(top_logprobs);
            }
        }

        if !tools.is_empty() {
            let tools = if directive.is_some() {
                self.render_tools(tools, false)
            } else {
                self.convert_tools(tools)
            };
            request["tools"] = serde_json::Value::Array(tools);
        }

        if let Some(directive) = directive {
            Self::apply_directive(&mut request, directive);
        }

        request
    }

    fn zhipu_account_exhausted(&self, status: reqwest::StatusCode, body: &str) -> bool {
        crate::llm::error::is_zhipu_account_exhausted(
            &self.provider_name,
            &self.base_url,
            status,
            body,
        )
    }

    /// Execute a fully-built (non-streaming) chat-completions request.
    #[cfg(test)]
    pub(crate) async fn send_request(&self, request: serde_json::Value) -> Result<LlmResponse> {
        self.send_request_cancellable(request, tokio_util::sync::CancellationToken::new())
            .await
    }

    /// Execute a fully-built (non-streaming) chat-completions request with cancellation.
    pub(crate) async fn send_request_cancellable(
        &self,
        request: serde_json::Value,
        cancel_token: tokio_util::sync::CancellationToken,
    ) -> Result<LlmResponse> {
        self.validate_request(&request)?;
        {
            let request_started_at = Instant::now();
            let url = join_chat_completions_url(&self.base_url, &self.chat_completions_path);
            let request_headers = self.request_headers();

            let reset_budget = crate::llm::http::TransientResetBudget::new();
            let response = crate::retry::with_retry_cancellable(
                &self.retry_config,
                &cancel_token,
                |_attempt| {
                    let http = &self.http;
                    let url = &url;
                    let request_headers = request_headers.clone();
                    let request = &request;
                    let cancel_token = cancel_token.clone();
                    let reset_budget = &reset_budget;
                    async move {
                        let headers = request_headers
                            .iter()
                            .map(|(key, value)| (key.as_str(), value.as_str()))
                            .collect::<Vec<_>>();
                        match http.post(url, headers, request, cancel_token).await {
                            Ok(resp) => {
                                let status = reqwest::StatusCode::from_u16(resp.status)
                                    .unwrap_or(reqwest::StatusCode::INTERNAL_SERVER_ERROR);
                                if status.is_success() {
                                    AttemptOutcome::Success(resp.body)
                                } else if self.retry_config.is_retryable_status(status)
                                    && !self.zhipu_account_exhausted(status, &resp.body)
                                    && !crate::llm::NonRetryableLlmError::is_non_retryable_body(
                                        status.as_u16(),
                                        &resp.body,
                                    )
                                {
                                    AttemptOutcome::Retryable {
                                        status,
                                        body: resp.body,
                                        retry_after: RetryConfig::parse_retry_after(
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
                                if matches!(
                                    e.downcast_ref::<crate::llm::http::HttpClientError>(),
                                    Some(crate::llm::http::HttpClientError::Cancelled { .. })
                                ) {
                                    tracing::debug!("HTTP request cancelled: {e:?}");
                                } else {
                                    tracing::error!("HTTP error: {e:?}");
                                }
                                reset_budget.classify_transport_error(e, &self.retry_config, None)
                            }
                        }
                    }
                },
            )
            .await?;

            let parsed: OpenAiResponse =
                serde_json::from_str(&response).context("Failed to parse OpenAI response")?;

            let choice = parsed.choices.into_iter().next().context("No choices")?;
            let token_logprobs = choice
                .logprobs
                .as_ref()
                .map(openai_logprobs_to_token_logprobs)
                .unwrap_or_default();

            let mut content = vec![];

            let reasoning_content = choice.message.reasoning_content;

            let text_content = choice.message.content;

            if let Some(text) = text_content {
                if !text.is_empty() {
                    content.push(ContentBlock::Text { text });
                }
            }

            if let Some(tool_calls) = choice.message.tool_calls {
                for (index, tc) in tool_calls.into_iter().enumerate() {
                    let id = if tc.id.trim().is_empty() {
                        format!("call_{index}")
                    } else {
                        tc.id
                    };
                    content.push(super::sanitize_tool_use_block(
                        id,
                        tc.function.name,
                        |name| Self::parse_tool_arguments(name, &tc.function.arguments),
                    ));
                }
            }

            let llm_response = LlmResponse {
                message: Message {
                    role: "assistant".to_string(),
                    content,
                    reasoning_content,
                    transcript_text: None,
                    transcript_visibility: Default::default(),
                },
                usage: TokenUsage {
                    prompt_tokens: parsed.usage.prompt_tokens,
                    completion_tokens: parsed.usage.completion_tokens,
                    total_tokens: {
                        let t = parsed.usage.total_tokens;
                        // MiniMax: fall back to total_characters when total_tokens is 0.
                        if t == 0 {
                            parsed.usage.total_characters.unwrap_or(0)
                        } else {
                            t
                        }
                    },
                    cache_read_tokens: parsed
                        .usage
                        .prompt_tokens_details
                        .as_ref()
                        .and_then(|d| d.cached_tokens),
                    cache_write_tokens: None,
                },
                stop_reason: choice.finish_reason,
                token_logprobs,
                meta: Some(LlmResponseMeta {
                    provider: Some(self.provider_name.clone()),
                    request_model: Some(self.model.clone()),
                    request_url: Some(url.clone()),
                    response_id: parsed.id,
                    response_model: parsed.model,
                    response_object: parsed.object,
                    first_token_ms: None,
                    duration_ms: Some(request_started_at.elapsed().as_millis() as u64),
                }),
            };

            crate::telemetry::record_llm_usage(
                llm_response.usage.prompt_tokens,
                llm_response.usage.completion_tokens,
                llm_response.usage.total_tokens,
                llm_response.stop_reason.as_deref(),
            );

            Ok(llm_response)
        }
    }
}

#[async_trait]
impl LlmClient for OpenAiClient {
    fn supports_deferred_tool_catalog(&self) -> bool {
        self.model == "deepseek-flash" && self.request_reasoning_effort() == Some("none")
    }

    fn context_output_reserve(&self) -> usize {
        self.request_max_tokens().unwrap_or_default()
    }

    fn with_output_cap(&self, max_tokens: u32) -> Option<std::sync::Arc<dyn LlmClient>> {
        // The generation-enforced cap for sampling bridges (SEC-SAMPLE1);
        // the request body's max_tokens is set when configured.
        let max_tokens = self
            .request_max_tokens()
            .map_or(max_tokens as usize, |max| max.min(max_tokens as usize));
        if max_tokens == 0 {
            return None;
        }
        Some(std::sync::Arc::new(
            self.clone().with_max_tokens(max_tokens),
        ))
    }

    fn with_minimal_reasoning(&self) -> Option<std::sync::Arc<dyn LlmClient>> {
        let level = self
            .reasoning_capabilities
            .as_ref()
            .and_then(|caps| caps.lowest_effort())?;
        if self.reasoning_effort.as_deref() == Some(level) {
            return None;
        }
        Some(std::sync::Arc::new(
            self.clone().with_reasoning_effort(level),
        ))
    }

    fn gateway_decision_auth(&self) -> Option<super::GatewayDecisionAuth> {
        let api_key = self.api_key.expose().trim();
        if api_key.is_empty() || self.base_url.trim().is_empty() {
            return None;
        }
        Some(super::GatewayDecisionAuth {
            base_url: self.base_url.clone(),
            api_key: api_key.to_owned(),
        })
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
        self.complete_cancellable(
            messages,
            system,
            tools,
            tokio_util::sync::CancellationToken::new(),
        )
        .await
    }

    async fn complete_cancellable(
        &self,
        messages: &[Message],
        system: Option<&str>,
        tools: &[ToolDefinition],
        cancel_token: tokio_util::sync::CancellationToken,
    ) -> Result<LlmResponse> {
        super::gemini::refuse_foreign_state(messages)?;
        self.send_request_cancellable(
            self.build_chat_request(messages, system, tools, None),
            cancel_token,
        )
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
            tokio_util::sync::CancellationToken::new(),
        )
        .await
    }

    async fn complete_structured_cancellable(
        &self,
        messages: &[Message],
        system: Option<&str>,
        tools: &[ToolDefinition],
        directive: &structured::StructuredDirective,
        cancel_token: tokio_util::sync::CancellationToken,
    ) -> Result<LlmResponse> {
        super::gemini::refuse_foreign_state(messages)?;
        self.send_request_cancellable(
            self.build_chat_request(messages, system, tools, Some(directive)),
            cancel_token,
        )
        .await
    }

    fn native_structured_support(&self) -> structured::NativeStructuredSupport {
        if super::effort::kimi_requires_automatic_tools(&self.model, &self.base_url) {
            structured::NativeStructuredSupport::None
        } else {
            self.native_structured_support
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
        cancel_token: tokio_util::sync::CancellationToken,
    ) -> Result<mpsc::Receiver<StreamEvent>> {
        super::gemini::refuse_foreign_state(messages)?;
        self.send_streaming(
            self.build_chat_request(messages, system, tools, None),
            cancel_token,
        )
        .await
    }

    async fn complete_streaming_structured(
        &self,
        messages: &[Message],
        system: Option<&str>,
        tools: &[ToolDefinition],
        directive: &structured::StructuredDirective,
        cancel_token: tokio_util::sync::CancellationToken,
    ) -> Result<mpsc::Receiver<StreamEvent>> {
        super::gemini::refuse_foreign_state(messages)?;
        self.send_streaming(
            self.build_chat_request(messages, system, tools, Some(directive)),
            cancel_token,
        )
        .await
    }
}

#[path = "openai/streaming.rs"]
mod streaming;
use streaming::openai_logprobs_to_token_logprobs;

// OpenAI API response types (private)
#[derive(Debug, Deserialize)]
pub(crate) struct OpenAiResponse {
    #[serde(default)]
    pub(crate) id: Option<String>,
    #[serde(default)]
    pub(crate) object: Option<String>,
    #[serde(default)]
    pub(crate) model: Option<String>,
    pub(crate) choices: Vec<OpenAiChoice>,
    pub(crate) usage: OpenAiUsage,
}

#[derive(Debug, Deserialize)]
pub(crate) struct OpenAiChoice {
    pub(crate) message: OpenAiMessage,
    pub(crate) finish_reason: Option<String>,
    #[serde(default)]
    pub(crate) logprobs: Option<OpenAiChoiceLogprobs>,
}

#[derive(Debug, Deserialize)]
pub(crate) struct OpenAiChoiceLogprobs {
    #[serde(default)]
    pub(crate) content: Option<Vec<OpenAiTokenLogprob>>,
}

#[derive(Debug, Deserialize)]
pub(crate) struct OpenAiTokenLogprob {
    pub(crate) token: String,
    pub(crate) logprob: f64,
    #[serde(default)]
    pub(crate) bytes: Option<Vec<u8>>,
    #[serde(default)]
    pub(crate) top_logprobs: Vec<OpenAiTopLogprob>,
}

#[derive(Debug, Deserialize)]
pub(crate) struct OpenAiTopLogprob {
    pub(crate) token: String,
    pub(crate) logprob: f64,
    #[serde(default)]
    pub(crate) bytes: Option<Vec<u8>>,
}

#[derive(Debug, Deserialize)]
pub(crate) struct OpenAiMessage {
    // glm5.1 (and other GLM/zhipu reasoning models) stream/return reasoning under
    // `reasoning`, not the `reasoning_content` kimi/deepseek use. Without this alias the
    // reasoning phase yields zero recognized deltas → no ReasoningDelta events → the
    // stream-stall watchdog kills long reasoning mid-flight (asset-diagnose "未返回结构化输出").
    #[serde(alias = "reasoning")]
    pub(crate) reasoning_content: Option<String>,
    pub(crate) content: Option<String>,
    pub(crate) tool_calls: Option<Vec<OpenAiToolCall>>,
}

#[derive(Debug, Deserialize)]
pub(crate) struct OpenAiToolCall {
    pub(crate) id: String,
    pub(crate) function: OpenAiFunction,
}

#[derive(Debug, Deserialize)]
pub(crate) struct OpenAiFunction {
    pub(crate) name: String,
    pub(crate) arguments: String,
}

#[derive(Debug, Deserialize)]
pub(crate) struct OpenAiUsage {
    #[serde(default)]
    pub(crate) prompt_tokens: usize,
    #[serde(default)]
    pub(crate) completion_tokens: usize,
    #[serde(default)]
    pub(crate) total_tokens: usize,
    /// MiniMax uses `total_characters` instead of token counts.
    #[serde(default)]
    pub(crate) total_characters: Option<usize>,
    /// OpenAI returns cached token count in `prompt_tokens_details.cached_tokens`
    #[serde(default)]
    pub(crate) prompt_tokens_details: Option<OpenAiPromptTokensDetails>,
}

#[derive(Debug, Deserialize)]
pub(crate) struct OpenAiPromptTokensDetails {
    #[serde(default)]
    pub(crate) cached_tokens: Option<usize>,
}

// OpenAI streaming types
#[derive(Debug, Deserialize)]
pub(crate) struct OpenAiStreamChunk {
    #[serde(default)]
    pub(crate) id: Option<String>,
    #[serde(default)]
    pub(crate) object: Option<String>,
    #[serde(default)]
    pub(crate) model: Option<String>,
    #[serde(default)]
    pub(crate) choices: Vec<OpenAiStreamChoice>,
    pub(crate) error: Option<serde_json::Value>,
    pub(crate) usage: Option<OpenAiUsage>,
}

#[derive(Debug, Deserialize)]
pub(crate) struct OpenAiStreamChoice {
    pub(crate) message: Option<OpenAiMessage>,
    pub(crate) delta: Option<OpenAiDelta>,
    pub(crate) finish_reason: Option<String>,
    #[serde(default)]
    pub(crate) logprobs: Option<OpenAiChoiceLogprobs>,
}

#[derive(Debug, Deserialize)]
pub(crate) struct OpenAiDelta {
    // glm5.1 (and other GLM/zhipu reasoning models) stream/return reasoning under
    // `reasoning`, not the `reasoning_content` kimi/deepseek use. Without this alias the
    // reasoning phase yields zero recognized deltas → no ReasoningDelta events → the
    // stream-stall watchdog kills long reasoning mid-flight (asset-diagnose "未返回结构化输出").
    #[serde(alias = "reasoning")]
    pub(crate) reasoning_content: Option<String>,
    pub(crate) content: Option<String>,
    pub(crate) tool_calls: Option<Vec<OpenAiToolCallDelta>>,
}

#[derive(Debug, Deserialize)]
pub(crate) struct OpenAiToolCallDelta {
    pub(crate) index: usize,
    pub(crate) id: Option<String>,
    pub(crate) function: Option<OpenAiFunctionDelta>,
}

#[derive(Debug, Deserialize)]
pub(crate) struct OpenAiFunctionDelta {
    pub(crate) name: Option<String>,
    pub(crate) arguments: Option<String>,
}

// ============================================================================
// Tests
// ============================================================================

#[cfg(test)]
mod tests;
