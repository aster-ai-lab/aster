//! LLM client abstraction layer
//!
//! Provides a unified interface for interacting with LLM providers
//! (Anthropic Claude, OpenAI, Zhipu AI GLM, native Gemini, and compatible providers).

mod admission;
pub mod anthropic;
pub mod codex_login;
mod cursor_account;
mod effort;
#[cfg(test)]
mod output_cap_tests;
pub use effort::{
    deepseek_thinking_top_p, model_sends_native_effort, native_effort_menu,
    TOOL_ROUND_SAFETY_CEILING,
};
mod error;
pub mod factory;
pub mod gemini;
pub mod http;
pub mod local_policy;
pub mod metering;
pub mod model_discovery;
pub mod openai;
#[cfg(feature = "quark-account")]
pub mod quark_account;
mod sanitize;
pub mod structured;
#[cfg(test)]
mod structured_repair_soak;
mod text_tool_calls;
pub(crate) mod token_estimation;
mod types;
pub mod zhipu;

// Re-export public types
pub use crate::agent::{FactModelBinding, FactModelBindingRequest};
pub use admission::{
    ModelGenerationAdmission, ModelGenerationAdmissionError, ModelGenerationConcurrency,
    ModelGenerationPermit, ModelGenerationPool, ModelGenerationPoolError,
    ModelGenerationPoolHealthSnapshot,
};

/// Bounded active-generation concurrency advertised by stateless HTTP API
/// provider clients (`OpenAIClient`, `AnthropicClient`, `GeminiClient`).
/// Account-bound OAuth transports (`CodexLoginClient`) and unknown custom
/// clients retain the conservative `ModelGenerationConcurrency::single_flight()`
/// trait default.
pub(crate) const STATELESS_HTTP_GENERATION_CONCURRENCY: ModelGenerationConcurrency =
    ModelGenerationConcurrency::bounded(match std::num::NonZeroUsize::new(4) {
        Some(n) => n,
        None => unreachable!(),
    });
pub use anthropic::AnthropicClient;
pub use codex_login::CodexLoginClient;
pub(crate) use error::{
    context_overflow_llm_error_message, non_retryable_llm_error_message,
    tokenization_failure_llm_error_message, StreamEndedBeforeResponse,
};
pub use error::{LlmErrorRecoveryKind, NonRetryableLlmError, RetryableProviderFailure};
pub use factory::{create_client_with_config, LlmConfig};
pub use gemini::{GeminiError, GeminiState};
pub use http::{
    clear_http_metrics_callback, default_http_client, set_http_metrics_callback, HttpClient,
    HttpClientError, HttpMetricsCallback, HttpMetricsRecord, HttpResponse, StreamingHttpResponse,
};
pub use openai::OpenAiClient;
#[cfg(feature = "quark-account")]
pub use quark_account::QuarkAccountClient;
pub(crate) use sanitize::{
    bound_malformed_tool_args_preview, malformed_tool_name_reason, quarantine_tool_call,
    safe_stream_tool_name, sanitize_messages_for_tokenization, sanitize_tool_use_block,
    sanitize_wire_text, strip_nul, INVALID_TOOL_NAME_SENTINEL,
};
pub(crate) use text_tool_calls::{has_unquoted_tool_call, recover_text_tool_calls};
pub use text_tool_calls::{recover_leaked_tool_calls, strip_leaked_tool_protocol};
pub(crate) use token_estimation::{
    estimate_message_tokens, estimate_prompt_tokens, estimate_text_tokens,
    estimate_tool_result_contents_tokens,
};
pub use types::*;
pub(crate) use types::{media_type_for_attachment, media_type_from_extension};
pub use zhipu::ZhipuClient;

use anyhow::Result;
use async_trait::async_trait;
use std::time::Duration;
use tokio::sync::mpsc;
use tokio_util::sync::CancellationToken;

// `LlmConfig::retry_config` and provider builder methods already expose this
// type in the public API. Re-export it from the same module so hosts can
// configure retry authority without reaching into a crate-private module.
pub use crate::retry::{
    with_retry_observer, RetryConfig, RetryExhaustedError, RetryNotice, RetryObserver, MAX_RETRIES,
};

/// Bearer and base URL already used for this session's model calls.
/// The decision request reuses them. The key is not written into traces.
#[derive(Clone)]
pub struct GatewayDecisionAuth {
    pub base_url: String,
    pub api_key: String,
}

/// LLM client trait
#[async_trait]
pub trait LlmClient: Send + Sync {
    /// Whether this transport supports the compact catalog and its exact-definition follow-up.
    fn supports_deferred_tool_catalog(&self) -> bool {
        false
    }

    /// Opaque same-original fact governance. Unknown managed decorators refuse
    /// by default; a boolean or self-described label is not provenance.
    fn bind_fact_model_governance(
        &self,
        _request: &FactModelBindingRequest,
    ) -> Option<FactModelBinding> {
        None
    }

    /// Credentials for `POST /v1/systemone` on the same gateway as this client.
    fn gateway_decision_auth(&self) -> Option<GatewayDecisionAuth> {
        None
    }

    /// Report the client's explicitly supported active-generation capacity.
    ///
    /// The conservative default is single-flight. Providers that can safely
    /// serve more active generations must override this with a typed contract;
    /// callers must not infer concurrency from provider names or endpoint
    /// strings.
    fn model_generation_concurrency(&self) -> ModelGenerationConcurrency {
        ModelGenerationConcurrency::single_flight()
    }

    /// Describe the non-secret provider/model capacity pool shared by this
    /// client. The default is `None` for custom clients that do not expose a
    /// stable routing identity; they retain the existing per-client gate.
    fn model_generation_pool(&self) -> Option<ModelGenerationPool> {
        None
    }

    /// Rebind a governed model facade to an invocation-owned generation gate.
    ///
    /// This is primarily used when a nested workflow supplies a tighter
    /// admission gate than the surrounding session (for example, a Flow step
    /// with its own `maxConcurrentGenerations` limit). Raw provider clients do
    /// not need to implement this hook; the agent runtime can wrap them. A
    /// client that already owns model-generation admission should preserve the
    /// provider transport while replacing the facade's gate and, when given,
    /// consuming the one pre-admitted permit exactly once.
    fn bind_model_generation_admission(
        &self,
        _admission: ModelGenerationAdmission,
        _preadmitted: Option<std::sync::Arc<ModelGenerationPermit>>,
    ) -> Option<std::sync::Arc<dyn LlmClient>> {
        None
    }

    /// Whether this client already applies the model-generation admission
    /// contract around every provider call. Built-in run-bound clients use
    /// this marker so structured tools do not acquire the same permit twice.
    fn model_generation_is_managed(&self) -> bool {
        false
    }

    /// Take queue wait accumulated by a managed client since the previous
    /// observation. Unmanaged clients report zero.
    fn take_model_generation_queue_wait(&self) -> Duration {
        Duration::ZERO
    }

    /// Take a typed terminal error observed inside the most recent streaming
    /// response body (for example an SSE `response.failed` carrying
    /// `context_length_exceeded`), if any.
    fn take_last_stream_error(&self) -> Option<anyhow::Error> {
        None
    }

    /// Whether [`Self::complete_cancellable`] uses a distinct non-streaming
    /// wire path worth trying as a fallback when [`Self::complete_streaming`]
    /// fails to open. Protocols whose non-streaming method delegates directly
    /// back to streaming (such as Codex Responses and Cursor duplex Run)
    /// return `false` to avoid redundant same-endpoint replay.
    fn has_distinct_non_streaming_fallback(&self) -> bool {
        true
    }

    /// Derive a provider client bound to one logical agent session.
    ///
    /// Stateless providers can keep the default and share the existing client.
    /// Account-backed providers whose transport uses a live session identity
    /// should return an independent client so parallel child agents do not
    /// contend for the parent's active operation.
    fn fork_for_session(&self, _session_id: &str) -> Option<std::sync::Arc<dyn LlmClient>> {
        None
    }

    /// Return a view of this client configured for one active generation
    /// deadline. The caller still owns and enforces the outer deadline.
    ///
    /// Composite and account-backed clients can use this budget to configure
    /// their underlying transport without inferring timeout intent from error
    /// text. Stateless clients may keep the default.
    fn with_active_generation_timeout(
        &self,
        _timeout: Duration,
    ) -> Option<std::sync::Arc<dyn LlmClient>> {
        None
    }

    /// Return a view of this client with a hard output-token cap enforced
    /// on GENERATION, without widening an existing lower cap. A zero cap
    /// refuses generation. A sampling bridge must route a server-requested
    /// maxTokens through this — never clamp only the reported usage.
    /// Clients that cannot express the cap keep the default `None`, and
    /// the caller REFUSES: unbounded generation is not a substitute
    /// (fail closed).
    fn with_output_cap(&self, _max_tokens: u32) -> Option<std::sync::Arc<dyn LlmClient>> {
        None
    }

    /// Return a view configured with minimal reasoning effort (or thinking
    /// disabled where supported) for lightweight internal calls such as intent
    /// classification, title generation, and post-turn memory extraction.
    fn with_minimal_reasoning(&self) -> Option<std::sync::Arc<dyn LlmClient>> {
        None
    }

    /// Requested output tokens that share this client's input context window.
    /// Clients with separate limits or without a known reservation return zero.
    fn context_output_reserve(&self) -> usize {
        0
    }

    /// Complete a conversation (non-streaming)
    async fn complete(
        &self,
        messages: &[Message],
        system: Option<&str>,
        tools: &[ToolDefinition],
    ) -> Result<LlmResponse>;

    /// Cancellable non-streaming completion.
    /// Providers that implement retry loops override this so cancellation immediately
    /// aborts HTTP waits and backoff sleeps; custom clients inherit `complete`.
    async fn complete_cancellable(
        &self,
        messages: &[Message],
        system: Option<&str>,
        tools: &[ToolDefinition],
        cancel_token: CancellationToken,
    ) -> Result<LlmResponse> {
        let _ = cancel_token;
        self.complete(messages, system, tools).await
    }

    /// Complete a conversation with streaming
    /// Returns a receiver for streaming events.
    /// The cancel_token is checked during the HTTP request; if cancelled, the request is aborted.
    async fn complete_streaming(
        &self,
        messages: &[Message],
        system: Option<&str>,
        tools: &[ToolDefinition],
        cancel_token: CancellationToken,
    ) -> Result<mpsc::Receiver<StreamEvent>>;

    /// Report the strongest provider-native structured-output enforcement this
    /// client supports. Used by [`structured`] to decide whether to force a
    /// tool call, request a native `response_format`, or fall back to
    /// prompt-and-parse. Defaults to no native support.
    fn native_structured_support(&self) -> structured::NativeStructuredSupport {
        structured::NativeStructuredSupport::None
    }

    /// Report whether [`LlmClient::complete_structured`] uses a transport that
    /// is independent from the streaming implementation.
    ///
    /// The conservative default is false because several account-backed
    /// clients implement `complete` by opening a stream and waiting for its
    /// terminal event. Composite reliability layers use this capability to
    /// avoid presenting the same streaming failure mode as a non-streaming
    /// fallback.
    fn has_distinct_non_streaming_transport(&self) -> bool {
        false
    }

    /// Complete a conversation while honoring a structured-output directive
    /// (forced `tool_choice` and/or native `response_format`).
    ///
    /// The default implementation ignores the directive and behaves exactly
    /// like [`LlmClient::complete`], so existing clients keep working unchanged;
    /// providers that support native structured output override this.
    async fn complete_structured(
        &self,
        messages: &[Message],
        system: Option<&str>,
        tools: &[ToolDefinition],
        _directive: &structured::StructuredDirective,
    ) -> Result<LlmResponse> {
        self.complete(messages, system, tools).await
    }

    /// Cancellable variant of [`LlmClient::complete_structured`].
    async fn complete_structured_cancellable(
        &self,
        messages: &[Message],
        system: Option<&str>,
        tools: &[ToolDefinition],
        directive: &structured::StructuredDirective,
        cancel_token: CancellationToken,
    ) -> Result<LlmResponse> {
        let _ = cancel_token;
        self.complete_structured(messages, system, tools, directive)
            .await
    }

    /// Streaming counterpart of [`LlmClient::complete_structured`]. Defaults to
    /// [`LlmClient::complete_streaming`], ignoring the directive.
    async fn complete_streaming_structured(
        &self,
        messages: &[Message],
        system: Option<&str>,
        tools: &[ToolDefinition],
        _directive: &structured::StructuredDirective,
        cancel_token: CancellationToken,
    ) -> Result<mpsc::Receiver<StreamEvent>> {
        self.complete_streaming(messages, system, tools, cancel_token)
            .await
    }
}

/// Forward a streaming event without stalling behind a full channel once the
/// stream has been cancelled or the receiver has closed.
pub(crate) async fn send_stream_event(
    tx: &mpsc::Sender<StreamEvent>,
    event: StreamEvent,
    cancel: &CancellationToken,
) -> bool {
    tokio::select! {
        biased;
        _ = cancel.cancelled() => false,
        sent = tx.send(event) => sent.is_ok(),
    }
}

#[cfg(test)]
mod stream_send_tests {
    use super::*;

    #[tokio::test]
    async fn send_stream_event_aborts_immediately_on_cancel_when_channel_is_full() {
        let (tx, _rx) = mpsc::channel(1);
        let cancel = CancellationToken::new();
        assert!(send_stream_event(&tx, StreamEvent::TextDelta("first".into()), &cancel).await);
        let cancel_trigger = cancel.clone();
        let sender = tokio::spawn(async move {
            send_stream_event(&tx, StreamEvent::TextDelta("second".into()), &cancel).await
        });
        tokio::time::sleep(std::time::Duration::from_millis(15)).await;
        cancel_trigger.cancel();
        let sent = tokio::time::timeout(std::time::Duration::from_secs(1), sender)
            .await
            .expect("send_stream_event must exit on cancel")
            .unwrap();
        assert!(!sent);
    }
}

// Include test modules — these reference internal types via crate paths
#[cfg(test)]
#[path = "tests.rs"]
mod tests_file;

#[cfg(test)]
mod reasoning_contract_tests;

#[cfg(test)]
mod resilience_formal_verification;
