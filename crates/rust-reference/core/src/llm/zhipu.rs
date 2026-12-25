//! Zhipu AI (GLM) LLM client
//!
//! GLM uses an OpenAI-compatible API but with a different endpoint path.
//! This client wraps `OpenAiClient` with the correct GLM defaults.

use super::openai::OpenAiClient;
use super::structured;
use super::types::*;
use super::{LlmClient, ModelGenerationPool};
use crate::retry::RetryConfig;
use anyhow::Result;
use async_trait::async_trait;
use tokio::sync::mpsc;
use tokio_util::sync::CancellationToken;
use {super::http::HttpClient, std::sync::Arc};

const GLM_BASE_URL: &str = "https://open.bigmodel.cn";
const GLM_CHAT_PATH: &str = "/api/paas/v4/chat/completions";

/// Zhipu AI (GLM) client
#[derive(Clone)]
pub struct ZhipuClient(OpenAiClient);

impl ZhipuClient {
    pub fn new(api_key: String, model: String) -> Self {
        Self(
            OpenAiClient::new(api_key, model)
                .with_provider_name("zhipu")
                .with_base_url(GLM_BASE_URL.to_string())
                .with_chat_completions_path(GLM_CHAT_PATH),
        )
    }

    pub fn with_temperature(mut self, temperature: f32) -> Self {
        self.0 = self.0.with_temperature(temperature);
        self
    }

    pub fn with_max_tokens(mut self, max_tokens: usize) -> Self {
        self.0 = self.0.with_max_tokens(max_tokens);
        self
    }

    pub fn with_text_only_input(mut self, text_only: bool) -> Self {
        self.0 = self.0.with_text_only_input(text_only);
        self
    }

    pub(crate) fn with_reasoning_capabilities(
        mut self,
        capabilities: Option<crate::config::ReasoningCapabilities>,
    ) -> Self {
        self.0 = self.0.with_reasoning_capabilities(capabilities);
        self
    }

    pub fn with_reasoning_effort(mut self, effort: impl Into<String>) -> Self {
        self.0 = self.0.with_reasoning_effort(effort);
        self
    }

    pub fn with_logprobs(mut self, enabled: bool) -> Self {
        self.0 = self.0.with_logprobs(enabled);
        self
    }

    pub fn with_top_logprobs(mut self, top_logprobs: usize) -> Self {
        self.0 = self.0.with_top_logprobs(top_logprobs);
        self
    }

    pub fn with_base_url(mut self, base_url: String) -> Self {
        self.0 = self.0.with_base_url(base_url);
        self
    }

    pub fn with_retry_config(mut self, retry_config: RetryConfig) -> Self {
        self.0 = self.0.with_retry_config(retry_config);
        self
    }

    pub fn with_http_client(mut self, http: Arc<dyn HttpClient>) -> Self {
        self.0 = self.0.with_http_client(http);
        self
    }
}

#[async_trait]
impl LlmClient for ZhipuClient {
    fn context_output_reserve(&self) -> usize {
        self.0.context_output_reserve()
    }

    fn with_output_cap(&self, max_tokens: u32) -> Option<std::sync::Arc<dyn LlmClient>> {
        self.0.with_output_cap(max_tokens)
    }

    fn with_minimal_reasoning(&self) -> Option<std::sync::Arc<dyn LlmClient>> {
        self.0.with_minimal_reasoning()
    }

    fn gateway_decision_auth(&self) -> Option<crate::llm::GatewayDecisionAuth> {
        self.0.gateway_decision_auth()
    }

    fn model_generation_concurrency(&self) -> crate::llm::ModelGenerationConcurrency {
        self.0.model_generation_concurrency()
    }

    fn model_generation_pool(&self) -> Option<ModelGenerationPool> {
        self.0.model_generation_pool()
    }

    fn take_last_stream_error(&self) -> Option<anyhow::Error> {
        self.0.take_last_stream_error()
    }

    fn has_distinct_non_streaming_fallback(&self) -> bool {
        self.0.has_distinct_non_streaming_fallback()
    }

    async fn complete(
        &self,
        messages: &[Message],
        system: Option<&str>,
        tools: &[ToolDefinition],
    ) -> Result<LlmResponse> {
        self.0.complete(messages, system, tools).await
    }

    async fn complete_cancellable(
        &self,
        messages: &[Message],
        system: Option<&str>,
        tools: &[ToolDefinition],
        cancel_token: CancellationToken,
    ) -> Result<LlmResponse> {
        self.0
            .complete_cancellable(messages, system, tools, cancel_token)
            .await
    }

    async fn complete_streaming(
        &self,
        messages: &[Message],
        system: Option<&str>,
        tools: &[ToolDefinition],
        cancel_token: CancellationToken,
    ) -> Result<mpsc::Receiver<StreamEvent>> {
        self.0
            .complete_streaming(messages, system, tools, cancel_token)
            .await
    }

    fn native_structured_support(&self) -> structured::NativeStructuredSupport {
        self.0.native_structured_support()
    }

    fn has_distinct_non_streaming_transport(&self) -> bool {
        self.0.has_distinct_non_streaming_transport()
    }

    async fn complete_structured(
        &self,
        messages: &[Message],
        system: Option<&str>,
        tools: &[ToolDefinition],
        directive: &structured::StructuredDirective,
    ) -> Result<LlmResponse> {
        self.0
            .complete_structured(messages, system, tools, directive)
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
        self.0
            .complete_structured_cancellable(messages, system, tools, directive, cancel_token)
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
        self.0
            .complete_streaming_structured(messages, system, tools, directive, cancel_token)
            .await
    }
}
