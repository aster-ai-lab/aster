//! LLM client factory

use super::anthropic::AnthropicClient;
use super::codex_login::CodexLoginClient;
use super::cursor_account::CursorAccountClient;
use super::http::{default_http_client, ReqwestHttpClient};
use super::openai::OpenAiClient;
use super::structured::NativeStructuredSupport;
use super::types::SecretString;
use super::zhipu::ZhipuClient;
use super::LlmClient;
use crate::config::ProviderProtocol;
use crate::retry::RetryConfig;
use std::collections::HashMap;
use std::sync::Arc;
use std::time::Duration;
use url::Url;

/// LLM client configuration
#[derive(Clone, Default)]
pub struct LlmConfig {
    pub provider: String,
    /// Wire protocol selected for this client. Defaults to OpenAI-compatible.
    pub protocol: ProviderProtocol,
    pub model: String,
    pub api_key: SecretString,
    pub base_url: Option<String>,
    pub headers: HashMap<String, String>,
    pub session_id_header: Option<String>,
    pub session_id: Option<String>,
    pub retry_config: Option<RetryConfig>,
    /// Per-model API HTTP timeout in milliseconds. None means no HTTP timeout.
    pub api_timeout_ms: Option<u64>,
    /// Sampling temperature (0.0–1.0). None uses the provider default.
    pub temperature: Option<f32>,
    /// Maximum tokens to generate. None uses the client default.
    pub max_tokens: Option<usize>,
    /// Extended thinking budget in tokens (Anthropic legacy `budget_tokens`).
    pub thinking_budget: Option<usize>,
    /// Provider effort token (`low`, `medium`, `high`, `xhigh`, `max`).
    ///
    /// Clients translate this into the provider's own parameter. It does not
    /// change the session tool-round ceiling.
    pub reasoning_effort: Option<String>,
    pub reasoning_capabilities: Option<crate::config::ReasoningCapabilities>,
    /// Request token-level log probabilities from OpenAI-compatible providers.
    pub logprobs: Option<bool>,
    /// Number of alternative logprobs per token when logprobs are requested.
    pub top_logprobs: Option<usize>,
    /// When true, temperature is never sent to the API (e.g., o1 models).
    pub disable_temperature: bool,
    /// The model's declared input modalities exclude images.
    pub text_only_input: bool,
    /// Explicit native structured-output support. None means infer from provider
    /// and base URL; custom OpenAI-compatible endpoints default to prompt mode.
    pub native_structured_support: Option<NativeStructuredSupport>,
    /// Provider transport override for embedding and hermetic HTTP tests.
    pub http_override: Option<Arc<dyn super::http::HttpClient>>,
}

impl std::fmt::Debug for LlmConfig {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("LlmConfig")
            .field("provider", &self.provider)
            .field("protocol", &self.protocol)
            .field("model", &self.model)
            .field("api_key", &"[REDACTED]")
            .field("base_url", &self.base_url)
            .field("headers", &self.headers.keys().collect::<Vec<_>>())
            .field("session_id_header", &self.session_id_header)
            .field(
                "session_id",
                &self.session_id.as_ref().map(|_| "[REDACTED]"),
            )
            .field("retry_config", &self.retry_config)
            .field("api_timeout_ms", &self.api_timeout_ms)
            .field("temperature", &self.temperature)
            .field("max_tokens", &self.max_tokens)
            .field("thinking_budget", &self.thinking_budget)
            .field("reasoning_effort", &self.reasoning_effort)
            .field("reasoning_capabilities", &self.reasoning_capabilities)
            .field("logprobs", &self.logprobs)
            .field("top_logprobs", &self.top_logprobs)
            .field("disable_temperature", &self.disable_temperature)
            .field("text_only_input", &self.text_only_input)
            .field("native_structured_support", &self.native_structured_support)
            .field("http_override", &self.http_override.as_ref().map(|_| "set"))
            .finish()
    }
}

impl LlmConfig {
    pub fn new(
        provider: impl Into<String>,
        model: impl Into<String>,
        api_key: impl Into<String>,
    ) -> Self {
        let provider = provider.into();
        let protocol = ProviderProtocol::resolve(None, &provider, None);
        Self {
            provider,
            protocol,
            model: model.into(),
            api_key: SecretString::new(api_key.into()),
            base_url: None,
            headers: HashMap::new(),
            session_id_header: None,
            session_id: None,
            retry_config: None,
            api_timeout_ms: None,
            temperature: None,
            max_tokens: None,
            thinking_budget: None,
            reasoning_effort: None,
            reasoning_capabilities: None,
            logprobs: None,
            top_logprobs: None,
            disable_temperature: false,
            text_only_input: false,
            native_structured_support: None,
            http_override: None,
        }
    }

    pub fn with_http_client(mut self, http: Arc<dyn super::http::HttpClient>) -> Self {
        self.http_override = Some(http);
        self
    }

    pub fn with_protocol(mut self, protocol: ProviderProtocol) -> Self {
        self.protocol = protocol;
        self
    }

    pub fn with_base_url(mut self, base_url: impl Into<String>) -> Self {
        self.base_url = Some(base_url.into());
        // Custom account names default to OpenAI-compatible; an Anthropic
        // Messages base URL still selects that wire until ACL sets protocol.
        if self.protocol == ProviderProtocol::Openai
            && ProviderProtocol::resolve(None, "", self.base_url.as_deref())
                == ProviderProtocol::Anthropic
        {
            self.protocol = ProviderProtocol::Anthropic;
        }
        self
    }

    pub fn with_headers(mut self, headers: HashMap<String, String>) -> Self {
        self.headers = headers;
        self
    }

    pub fn with_session_id_header(mut self, header_name: impl Into<String>) -> Self {
        self.session_id_header = Some(header_name.into());
        self
    }

    pub fn with_session_id(mut self, session_id: impl Into<String>) -> Self {
        self.session_id = Some(session_id.into());
        self
    }

    pub fn with_retry_config(mut self, retry_config: RetryConfig) -> Self {
        self.retry_config = Some(retry_config);
        self
    }

    pub fn with_api_timeout(mut self, timeout_ms: u64) -> Self {
        self.api_timeout_ms = Some(timeout_ms);
        self
    }

    pub fn with_temperature(mut self, temperature: f32) -> Self {
        self.temperature = Some(temperature);
        self
    }

    pub fn with_max_tokens(mut self, max_tokens: usize) -> Self {
        self.max_tokens = Some(max_tokens);
        self
    }

    pub fn with_thinking_budget(mut self, budget: usize) -> Self {
        self.thinking_budget = Some(budget);
        self
    }

    pub fn with_reasoning_effort(mut self, effort: impl Into<String>) -> Self {
        let effort = effort.into();
        if effort.trim().is_empty() {
            self.reasoning_effort = None;
        } else {
            self.reasoning_effort = Some(effort);
        }
        self
    }

    pub fn with_logprobs(mut self, enabled: bool) -> Self {
        self.logprobs = Some(enabled);
        self
    }

    pub fn with_top_logprobs(mut self, top_logprobs: usize) -> Self {
        self.logprobs = Some(true);
        self.top_logprobs = Some(top_logprobs);
        self
    }

    pub fn with_native_structured_support(mut self, support: NativeStructuredSupport) -> Self {
        self.native_structured_support = Some(support);
        self
    }

    pub(crate) fn resolved_headers(&self) -> HashMap<String, String> {
        let mut headers = self.headers.clone();
        if let (Some(header_name), Some(session_id)) = (&self.session_id_header, &self.session_id) {
            headers.insert(header_name.clone(), session_id.clone());
        }
        headers
    }
}

fn default_openai_native_structured_support(
    provider: &str,
    base_url: Option<&str>,
) -> NativeStructuredSupport {
    // DeepSeek's reasoning endpoints accept `response_format: json_object`,
    // but reject a forced function `tool_choice` while thinking is enabled.
    // Advertise the narrower capability so structured generation selects the
    // safe JSON-object route instead of sending a request that always returns
    // HTTP 400.  Match the hostname as well for callers that label the
    // provider "openai" while pointing at the official DeepSeek endpoint.
    let provider_is_deepseek = provider.eq_ignore_ascii_case("deepseek");
    let url_is_deepseek = base_url.is_some_and(|url| has_api_host(url, "api.deepseek.com"));
    if provider_is_deepseek || url_is_deepseek {
        return NativeStructuredSupport::JsonObject;
    }

    match base_url {
        None => NativeStructuredSupport::JsonSchema,
        Some(url) if has_api_host(url, "api.openai.com") => NativeStructuredSupport::JsonSchema,
        Some(_) => NativeStructuredSupport::None,
    }
}

fn has_api_host(base_url: &str, expected: &str) -> bool {
    Url::parse(base_url).ok().is_some_and(|url| {
        url.host_str()
            .is_some_and(|host| host.eq_ignore_ascii_case(expected))
    })
}

/// Whether this provider/base URL pair speaks Anthropic Messages (`/v1/messages`).
///
/// Selection is by wire contract, not by a host-local provider nickname:
/// known Anthropic aliases or an Anthropic Messages base URL
/// (including BigModel's `/api/anthropic` gateway).
pub(crate) fn uses_anthropic_messages_api(provider: &str, base_url: Option<&str>) -> bool {
    ProviderProtocol::resolve(None, provider, base_url) == ProviderProtocol::Anthropic
}

/// Create LLM client with full configuration (supports custom base_url)
pub fn create_client_with_config(mut config: LlmConfig) -> Arc<dyn LlmClient> {
    #[cfg(feature = "quark-account")]
    if config.provider == super::quark_account::PROVIDER_NAME {
        return Arc::new(super::quark_account::QuarkAccountClient::from_config(
            config,
        ));
    }
    config.reasoning_capabilities = config.reasoning_capabilities.or_else(|| {
        crate::config::documented_at(config.protocol, &config.model, config.base_url.as_deref())
    });
    if config.reasoning_effort.as_deref() == Some("default") {
        config.reasoning_effort = None;
    }
    let retry = config.retry_config.clone().unwrap_or_default();
    let http = config.http_override.clone().or_else(|| {
        config.api_timeout_ms.map(|timeout_ms| {
            match ReqwestHttpClient::with_timeout(Duration::from_millis(timeout_ms)) {
                Ok(client) => Arc::new(client) as Arc<dyn super::http::HttpClient>,
                // Environment-dependent (TLS init), not a construction
                // invariant: degrade to a client whose every request names
                // the reason — a session-start path must never panic the
                // process (a panic in the exec path kills colocated
                // workloads).
                Err(error) => Arc::new(super::http::UnavailableHttpClient::new(format!(
                    "building the LLM HTTP client with the {} ms API timeout failed: {error:#}",
                    timeout_ms
                ))) as Arc<dyn super::http::HttpClient>,
            }
        })
    });
    let api_key = config.api_key.expose().to_string();
    let headers = config.resolved_headers();
    let protocol = config.protocol;

    match protocol {
        ProviderProtocol::Gemini => Arc::new(super::gemini::GeminiClient::new(
            config,
            headers,
            http.unwrap_or_else(default_http_client),
        )),
        ProviderProtocol::Anthropic => {
            let mut client = AnthropicClient::new(api_key, config.model)
                .with_provider_name(config.provider.clone())
                .with_headers(headers.clone())
                .with_reasoning_capabilities(config.reasoning_capabilities.clone())
                .with_retry_config(retry);
            if let Some(http) = http.clone() {
                client = client.with_http_client(http);
            }
            if let Some(base_url) = config.base_url {
                client = client.with_base_url(base_url);
            }
            if !config.disable_temperature {
                if let Some(temp) = config.temperature {
                    client = client.with_temperature(temp);
                }
            }
            if let Some(max) = config.max_tokens {
                client = client.with_max_tokens(max);
            }
            if let Some(budget) = config.thinking_budget {
                client = client.with_thinking_budget(budget);
            }
            if let Some(effort) = config.reasoning_effort.clone() {
                client = client.with_reasoning_effort(effort);
            }
            Arc::new(client)
        }
        ProviderProtocol::Glm => {
            let mut client = ZhipuClient::new(api_key, config.model)
                .with_reasoning_capabilities(config.reasoning_capabilities.clone())
                .with_retry_config(retry)
                .with_text_only_input(config.text_only_input);
            if let Some(http) = http.clone() {
                client = client.with_http_client(http);
            }
            if let Some(base_url) = config.base_url {
                client = client.with_base_url(base_url);
            }
            if !config.disable_temperature {
                if let Some(temp) = config.temperature {
                    client = client.with_temperature(temp);
                }
            }
            if let Some(max) = config.max_tokens {
                client = client.with_max_tokens(max);
            }
            if let Some(effort) = config.reasoning_effort.clone() {
                client = client.with_reasoning_effort(effort);
            }
            if let Some(enabled) = config.logprobs {
                client = client.with_logprobs(enabled);
            }
            if let Some(top_logprobs) = config.top_logprobs {
                client = client.with_top_logprobs(top_logprobs);
            }
            Arc::new(client)
        }
        ProviderProtocol::Cursor => {
            let transport = config
                .http_override
                .clone()
                .or(http)
                .unwrap_or_else(default_http_client);
            let mut client = CursorAccountClient::new(api_key, config.model)
                .with_reasoning_effort(config.reasoning_effort)
                .with_retry_config(retry)
                .with_http_client(transport);
            if let Some(base_url) = config.base_url {
                client = client.with_base_url(base_url);
            }
            if !headers.is_empty() {
                client = client.with_headers(headers);
            }
            Arc::new(client)
        }
        ProviderProtocol::OpenaiResponses => Arc::new(CodexLoginClient::for_api(
            config,
            headers,
            http.unwrap_or_else(default_http_client),
        )),
        ProviderProtocol::Codex => {
            let transport = config
                .http_override
                .clone()
                .or(http)
                .unwrap_or_else(default_http_client);
            let account_id = headers
                .get("chatgpt-account-id")
                .cloned()
                .unwrap_or_default();
            let reasoning_effort = config.reasoning_effort.clone();
            let client = CodexLoginClient::from_parts(
                api_key,
                account_id,
                &config.model,
                config.session_id.as_deref().unwrap_or(""),
                reasoning_effort,
            )
            .with_reasoning_capabilities(config.reasoning_capabilities)
            .with_retry_config(retry)
            .with_local_auth_reload(
                config.api_key.account_source == Some(crate::config::AccountImport::Codex),
            )
            .with_http_client(transport);
            Arc::new(client)
        }
        ProviderProtocol::Openai => {
            tracing::info!(
                provider = %config.provider,
                protocol = protocol.as_str(),
                "using OpenAI-compatible client"
            );
            let native_structured_support = config.native_structured_support.unwrap_or_else(|| {
                default_openai_native_structured_support(
                    &config.provider,
                    config.base_url.as_deref(),
                )
            });
            let mut client = OpenAiClient::new(api_key, config.model)
                .with_provider_name(config.provider.clone())
                .with_reasoning_capabilities(config.reasoning_capabilities.clone())
                .with_retry_config(retry)
                .with_native_structured_support(native_structured_support)
                .with_text_only_input(config.text_only_input);
            if let Some(http) = http.clone() {
                client = client.with_http_client(http);
            }
            if let Some(base_url) = config.base_url {
                client = client.with_base_url(base_url);
            }
            if !headers.is_empty() {
                client = client.with_headers(headers.clone());
            }
            if !config.disable_temperature {
                if let Some(temp) = config.temperature {
                    client = client.with_temperature(temp);
                }
            }
            if let Some(max) = config.max_tokens {
                client = client.with_max_tokens(max);
            }
            if let Some(effort) = config.reasoning_effort.clone() {
                client = client.with_reasoning_effort(effort);
            }
            if let Some(enabled) = config.logprobs {
                client = client.with_logprobs(enabled);
            }
            if let Some(top_logprobs) = config.top_logprobs {
                client = client.with_top_logprobs(top_logprobs);
            }
            Arc::new(client)
        }
    }
}

#[cfg(test)]
mod protocol_routing_tests {
    use super::{uses_anthropic_messages_api, LlmConfig};
    use crate::config::ProviderProtocol;

    #[test]
    fn explicit_protocol_selects_the_wire() {
        let anthropic = LlmConfig::new("glm-01", "glm-5.3-flash", "sk")
            .with_protocol(ProviderProtocol::Anthropic)
            .with_base_url("https://open.bigmodel.cn/api/anthropic");
        assert_eq!(anthropic.protocol, ProviderProtocol::Anthropic);

        let openai = LlmConfig::new("custom", "m", "sk");
        assert_eq!(openai.protocol, ProviderProtocol::Openai);
    }

    #[test]
    fn anthropic_messages_follow_aliases_or_base_url() {
        assert!(uses_anthropic_messages_api("anthropic", None));
        assert!(uses_anthropic_messages_api("claude", None));
        assert!(!uses_anthropic_messages_api("glm-01", None));
        assert!(uses_anthropic_messages_api(
            "glm-01",
            Some("https://open.bigmodel.cn/api/anthropic")
        ));
        assert!(!uses_anthropic_messages_api(
            "glm",
            Some("https://open.bigmodel.cn/api/paas/v4")
        ));
    }
}
