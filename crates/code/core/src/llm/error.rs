//! Error markers shared by LLM clients and the agent retry loop.

use thiserror::Error;

/// A provider error that cannot succeed through an immediate retry.
///
/// The message must be safe to show directly to an end user. Provider clients
/// should use this only for precise terminal conditions, such as an exhausted
/// account quota, and not for ordinary transient rate limits.
const MAX_PROVIDER_ERROR_MESSAGE_BYTES: usize = 4 * 1024;

/// Typed marker emitted when a provider stream closes or stalls before a
/// terminal completion event. Preserves the exact wire message while letting
/// callers classify it without matching rendered prose.
#[derive(Debug, Error)]
#[error("stream ended before a response")]
pub(crate) struct StreamEndedBeforeResponse;

/// Transient provider exhaustion retained for the exact live Run.
///
/// Contains only status and attempt count, never response bodies or credentials.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct RetryableProviderFailure {
    status: u16,
    attempts: u32,
}

impl RetryableProviderFailure {
    /// Classify a typed provider failure, including errors with anyhow context.
    /// Permanent account/quota refusals and hard connect errors (refused, DNS)
    /// are not transient provider failures.
    pub fn from_error(error: &anyhow::Error) -> Option<Self> {
        if let Some(error) = error.downcast_ref::<crate::retry::RetryExhaustedError>() {
            return matches!(error.status_code(), 408 | 429 | 500..=599).then_some(Self {
                status: error.status_code(),
                attempts: error.attempts(),
            });
        }
        if crate::llm::http::is_retryable_http_failure(error)
            || crate::llm::http::is_transient_connection_reset(error)
            || error.downcast_ref::<StreamEndedBeforeResponse>().is_some()
            || error
                .downcast_ref::<crate::llm::codex_login::CodexStreamClosedError>()
                .is_some()
        {
            return Some(Self {
                status: 503,
                attempts: 1,
            });
        }
        None
    }

    pub fn status_code(self) -> u16 {
        self.status
    }

    pub fn attempts(self) -> u32 {
        self.attempts
    }

    /// Construct a typed transient timeout failure (HTTP 504) when an outer
    /// model idle deadline aborts a stalled provider stream before completion.
    pub(crate) fn timeout() -> Self {
        Self {
            status: 504,
            attempts: 1,
        }
    }
}

#[cfg(test)]
#[path = "provider_failure_tests.rs"]
mod provider_failure_tests;

/// Closed set describing how the turn runtime may recover from a
/// non-retryable provider status without blind retries.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LlmErrorRecoveryKind {
    /// Permanent provider rejection (auth, billing, invalid schema, etc.).
    Terminal,
    /// Prompt exceeded the provider context window; compact history and retry.
    ContextOverflow,
    /// Provider failed to tokenize the request; sanitize wire payload first,
    /// then fall back to bounded compaction before failing closed.
    TokenizationFailure,
}

impl LlmErrorRecoveryKind {
    pub fn parse(value: &str) -> anyhow::Result<Self> {
        match value {
            "terminal" => Ok(Self::Terminal),
            "context_overflow" => Ok(Self::ContextOverflow),
            "tokenization_failure" => Ok(Self::TokenizationFailure),
            other => anyhow::bail!(
                "unknown llm error recovery kind {other:?}: expected one of terminal, context_overflow, tokenization_failure"
            ),
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Terminal => "terminal",
            Self::ContextOverflow => "context_overflow",
            Self::TokenizationFailure => "tokenization_failure",
        }
    }
}

#[derive(Debug, Error)]
#[error("{message}")]
pub struct NonRetryableLlmError {
    message: String,
    provider: Option<String>,
    status: Option<u16>,
    recovery: LlmErrorRecoveryKind,
}

impl NonRetryableLlmError {
    pub fn new(message: impl Into<String>) -> Self {
        Self {
            message: bound_message(message.into()),
            provider: None,
            status: None,
            recovery: LlmErrorRecoveryKind::Terminal,
        }
    }

    pub(crate) fn from_chat_response(
        provider: &str,
        model: &str,
        base_url: &str,
        url: &str,
        status: u16,
        body: &str,
    ) -> Self {
        if matches!(status, 400 | 403)
            && super::effort::kimi_requires_automatic_tools(model, base_url)
        {
            let detail = if status == 403 {
                "Kimi denied access. Check account and endpoint permissions."
            } else {
                "Kimi rejected the request. Check model and reasoning settings."
            };
            return Self::from_status_with_display(provider, status, body, detail);
        }
        Self::from_status(provider, status, format!("at {url}: {body}"))
    }

    /// Construct a terminal provider response without relying on rendered
    /// error text for retry decisions. The response body is bounded because
    /// provider gateways may return arbitrarily large diagnostic payloads.
    pub fn from_status(provider: impl Into<String>, status: u16, body: impl Into<String>) -> Self {
        let body = body.into();
        Self::from_status_with_display(provider, status, &body, &body)
    }

    /// Construct a terminal provider response that classifies recovery lanes
    /// from `raw_body` while exposing only `display_body` in rendered errors.
    pub fn from_status_with_display(
        provider: impl Into<String>,
        status: u16,
        raw_body: &str,
        display_body: &str,
    ) -> Self {
        let provider = provider.into();
        let recovery = if is_context_length_exceeded(status, raw_body) {
            LlmErrorRecoveryKind::ContextOverflow
        } else if is_tokenization_failure(status, raw_body) {
            LlmErrorRecoveryKind::TokenizationFailure
        } else {
            LlmErrorRecoveryKind::Terminal
        };
        // Boyue reports an empty account as HTTP 401 "Invalid token". That is
        // no balance, not a missing child credential.
        let message = if boyue_account_has_no_balance(&provider, status, raw_body) {
            format!("{provider} API account has no balance (HTTP {status})")
        } else {
            format!("{provider} API returned HTTP {status}: {display_body}")
        };
        let mut error = Self::new(message);
        error.provider = Some(provider);
        error.status = Some(status);
        error.recovery = recovery;
        error
    }

    /// Provider label, when the error came from an HTTP response.
    pub fn provider(&self) -> Option<&str> {
        self.provider.as_deref()
    }

    /// HTTP status, when the error came from an HTTP response.
    pub fn status(&self) -> Option<u16> {
        self.status
    }

    /// Typed recovery lane for this non-retryable provider status.
    pub fn recovery_kind(&self) -> LlmErrorRecoveryKind {
        self.recovery
    }

    /// True when the provider rejected the prompt for exceeding its context window.
    pub fn is_context_overflow(&self) -> bool {
        self.recovery == LlmErrorRecoveryKind::ContextOverflow
    }

    /// True when the provider rejected request tokenization.
    pub fn is_tokenization_failure(&self) -> bool {
        self.recovery == LlmErrorRecoveryKind::TokenizationFailure
    }

    /// Deterministic prompt errors and explicit billing limits cannot recover through backoff.
    pub fn is_non_retryable_body(status: u16, body: &str) -> bool {
        if status == 429 {
            if let Ok(value) = serde_json::from_str::<serde_json::Value>(body) {
                let error = &value["error"];
                if ["code", "type"].iter().any(|key| {
                    matches!(
                        error[*key].as_str(),
                        Some("insufficient_quota" | "billing_hard_limit_reached")
                    )
                }) {
                    return true;
                }
            }
        }
        is_tokenization_failure(status, body) || is_context_length_exceeded(status, body)
    }
}

/// True when a Zhipu/BigModel endpoint returns HTTP 429 with structured
/// `error.code == "1113"` (account arrears / insufficient balance, not a
/// transient rate limit). Shared across OpenAI and Anthropic transports.
pub(crate) fn is_zhipu_account_exhausted(
    provider_name: &str,
    base_url: &str,
    status: reqwest::StatusCode,
    body: &str,
) -> bool {
    if status != reqwest::StatusCode::TOO_MANY_REQUESTS {
        return false;
    }
    let is_bigmodel = provider_name == "zhipu"
        || reqwest::Url::parse(base_url)
            .ok()
            .and_then(|url| {
                url.host_str().map(|host| {
                    let host = host.to_ascii_lowercase();
                    host == "bigmodel.cn" || host.ends_with(".bigmodel.cn")
                })
            })
            .unwrap_or(false);
    if !is_bigmodel {
        return false;
    }
    #[derive(serde::Deserialize)]
    struct ErrorResponse {
        error: ErrorCode,
    }
    #[derive(serde::Deserialize)]
    struct ErrorCode {
        code: String,
    }
    serde_json::from_str::<ErrorResponse>(body).is_ok_and(|response| response.error.code == "1113")
}

fn is_tokenization_failure(status: u16, body: &str) -> bool {
    if !matches!(status, 400 | 422 | 500) {
        return false;
    }
    let lower = body.to_ascii_lowercase();
    lower.contains("tokenization failed")
        || lower.contains("failed to tokenize")
        || lower.contains("unable to tokenize")
        || lower.contains("tokenizer error")
        || lower.contains("disallowed special token")
}

fn is_context_length_exceeded(status: u16, body: &str) -> bool {
    if !matches!(status, 400 | 413 | 422) {
        return false;
    }
    let lower = body.to_ascii_lowercase();
    lower.contains("context_length_exceeded")
        || lower.contains("maximum context length")
        || lower.contains("prompt is too long")
        || lower.contains("input is too long")
        || lower.contains("too many tokens")
        || lower.contains("exceeds the context window")
        || lower.contains("exceeds the maximum number of tokens")
        || lower.contains("request_too_large")
        || lower.contains("token limit exceeded")
        || ((lower.contains("prompt_tokens") || lower.contains("input token count"))
            && lower.contains("exceed"))
}

fn boyue_account_has_no_balance(provider: &str, status: u16, body: &str) -> bool {
    if !provider.to_ascii_lowercase().contains("boyue") {
        return false;
    }
    if !matches!(status, 401..=403) {
        return false;
    }
    let body = body.to_ascii_lowercase();
    body.contains("invalid token")
        || body.contains("insufficient balance")
        || body.contains("no balance")
        || body.contains("quota")
}

fn bound_message(message: String) -> String {
    if message.len() <= MAX_PROVIDER_ERROR_MESSAGE_BYTES {
        return message;
    }
    let mut bounded = String::with_capacity(MAX_PROVIDER_ERROR_MESSAGE_BYTES);
    for character in message.chars() {
        if bounded.len() + character.len_utf8() + 3 > MAX_PROVIDER_ERROR_MESSAGE_BYTES {
            break;
        }
        bounded.push(character);
    }
    bounded.push('…');
    bounded
}

pub(crate) fn non_retryable_llm_error_message(error: &anyhow::Error) -> Option<&str> {
    if let Some(error) = error.downcast_ref::<NonRetryableLlmError>() {
        return Some(error.message.as_str());
    }
    // Some providers return transport errors directly. Stop both fallback and
    // whole-turn replay without exposing request URLs in the terminal message.
    if matches!(
        error.downcast_ref::<crate::llm::HttpClientError>(),
        Some(crate::llm::HttpClientError::Transport { .. })
    ) && RetryableProviderFailure::from_error(error).is_none()
    {
        return Some(
            "Cannot connect to the model provider. Check the API base URL and network connection.",
        );
    }
    error
        .downcast_ref::<crate::retry::RetryExhaustedError>()
        .map(crate::retry::RetryExhaustedError::non_retryable_message)
}

pub(crate) fn context_overflow_llm_error_message(error: &anyhow::Error) -> Option<&str> {
    error
        .downcast_ref::<NonRetryableLlmError>()
        .filter(|err| err.is_context_overflow())
        .map(|err| err.message.as_str())
}

pub(crate) fn tokenization_failure_llm_error_message(error: &anyhow::Error) -> Option<&str> {
    error
        .downcast_ref::<NonRetryableLlmError>()
        .filter(|err| err.is_tokenization_failure())
        .map(|err| err.message.as_str())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn marker_survives_anyhow_context() {
        let error = anyhow::Error::new(NonRetryableLlmError::new("quota exhausted"))
            .context("LLM call failed");

        assert_eq!(
            non_retryable_llm_error_message(&error),
            Some("quota exhausted")
        );
    }

    #[test]
    fn boyue_invalid_token_means_the_account_has_no_balance() {
        let error = NonRetryableLlmError::from_status("boyue", 401, "Invalid token");
        assert_eq!(error.provider(), Some("boyue"));
        assert_eq!(error.status(), Some(401));
        let message = error.to_string();
        assert!(message.contains("no balance"), "{message}");
        assert!(!message.to_ascii_lowercase().contains("invalid token"));
    }

    #[test]
    fn another_provider_invalid_token_stays_an_auth_error() {
        let error = NonRetryableLlmError::from_status("openai", 401, "Invalid token");
        assert!(error.to_string().contains("Invalid token"));
        assert!(!error.to_string().contains("no balance"));
    }

    #[test]
    fn provider_status_is_typed_and_message_is_bounded() {
        let error = NonRetryableLlmError::from_status("deepseek", 402, "x".repeat(10_000));
        assert_eq!(error.provider(), Some("deepseek"));
        assert_eq!(error.status(), Some(402));
        assert!(error.to_string().len() <= MAX_PROVIDER_ERROR_MESSAGE_BYTES);
        assert!(error.to_string().ends_with('…'));
    }

    #[test]
    fn retry_exhaustion_is_terminal_at_the_agent_boundary() {
        let error = anyhow::Error::new(crate::retry::RetryExhaustedError::new(
            3,
            reqwest::StatusCode::TOO_MANY_REQUESTS,
            "rate limited",
        ));
        let message = non_retryable_llm_error_message(&error)
            .expect("retry exhaustion must be terminal at the Agent boundary");
        assert!(message.contains("LLM API request failed after 3 attempts"));
        assert!(message.contains("429"));
        assert!(message.contains("rate limited"));
    }

    #[test]
    fn context_length_exceeded_status_is_typed_overflow_across_providers() {
        for (provider, status, body) in [
            (
                "openai",
                400,
                r#"{"error":{"code":"context_length_exceeded","message":"This model's maximum context length is 128000 tokens."}}"#,
            ),
            (
                "anthropic",
                400,
                r#"{"error":{"type":"invalid_request_error","message":"prompt is too long: 210000 tokens > 200000 maximum"}}"#,
            ),
            ("gemini", 413, "input is too long; request_too_large"),
            (
                "azure",
                422,
                "prompt_tokens count exceeds the context window limit",
            ),
        ] {
            let err = NonRetryableLlmError::from_status(provider, status, body);
            assert!(
                err.is_context_overflow(),
                "{provider} ({status}) must be classified as context overflow"
            );
            let boxed = anyhow::Error::new(err);
            assert!(context_overflow_llm_error_message(&boxed).is_some());
        }

        let ordinary = NonRetryableLlmError::from_status("openai", 400, "invalid tool schema");
        assert!(!ordinary.is_context_overflow());
        assert!(!ordinary.is_tokenization_failure());
        assert!(context_overflow_llm_error_message(&anyhow::Error::new(ordinary)).is_none());
    }

    #[test]
    fn tokenization_failure_status_is_typed_and_roundtrips_closed_set() {
        for value in ["terminal", "context_overflow", "tokenization_failure"] {
            assert_eq!(LlmErrorRecoveryKind::parse(value).unwrap().as_str(), value);
        }
        assert!(LlmErrorRecoveryKind::parse("unknown").is_err());

        for (provider, status, body) in [
            (
                "kimi-01",
                400,
                r#"{"error":{"message":"Invalid request: tokenization failed","type":"invalid_request_error"}}"#,
            ),
            ("vllm", 422, "Failed to tokenize chat prompt"),
            (
                "openai",
                400,
                "Encountered disallowed special token in input",
            ),
        ] {
            let err = NonRetryableLlmError::from_status(provider, status, body);
            assert!(
                err.is_tokenization_failure(),
                "{provider} ({status}) must be classified as tokenization failure"
            );
            assert_eq!(
                err.recovery_kind(),
                LlmErrorRecoveryKind::TokenizationFailure
            );
            assert!(!err.is_context_overflow());
            let boxed = anyhow::Error::new(err);
            assert!(tokenization_failure_llm_error_message(&boxed).is_some());
            assert!(non_retryable_llm_error_message(&boxed).is_some());
        }

        // Auth/401 with arbitrary text must not misclassify as tokenization failure.
        let auth = NonRetryableLlmError::from_status("kimi-01", 401, "tokenization failed");
        assert!(!auth.is_tokenization_failure());
    }

    #[test]
    fn zhipu_1113_is_classified_for_bigmodel_anthropic_and_openai_hosts_only() {
        let anthropic_body = r#"{"type":"error","error":{"type":"rate_limit_error","code":"1113","message":"[1113][insufficient balance]"},"request_id":"req-1"}"#;
        assert!(is_zhipu_account_exhausted(
            "glm-01",
            "https://open.bigmodel.cn/api/anthropic",
            reqwest::StatusCode::TOO_MANY_REQUESTS,
            anthropic_body,
        ));
        assert!(is_zhipu_account_exhausted(
            "zhipu",
            "http://127.0.0.1:8080/v1",
            reqwest::StatusCode::TOO_MANY_REQUESTS,
            r#"{"error":{"code":"1113","message":"opaque"}}"#,
        ));
        // Unrelated hosts with custom provider names must retain normal 429 retries.
        assert!(!is_zhipu_account_exhausted(
            "custom-zhipu",
            "http://127.0.0.1:8080/v1",
            reqwest::StatusCode::TOO_MANY_REQUESTS,
            anthropic_body,
        ));
        // Non-1113 codes and non-429 statuses remain retryable.
        assert!(!is_zhipu_account_exhausted(
            "glm-01",
            "https://open.bigmodel.cn/api/anthropic",
            reqwest::StatusCode::TOO_MANY_REQUESTS,
            r#"{"type":"error","error":{"type":"rate_limit_error","code":"1302","message":"rate limited"}}"#,
        ));
        assert!(!is_zhipu_account_exhausted(
            "glm-01",
            "https://open.bigmodel.cn/api/anthropic",
            reqwest::StatusCode::SERVICE_UNAVAILABLE,
            anthropic_body,
        ));
    }
}
