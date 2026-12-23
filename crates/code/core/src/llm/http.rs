//! HTTP utilities and abstraction for LLM API calls

use anyhow::{Context, Result};
use async_trait::async_trait;
use futures::{FutureExt, StreamExt};
use std::env;
use std::pin::Pin;
use std::sync::Arc;
use std::time::Duration;
use tokio_util::sync::CancellationToken;

/// Typed failures emitted before an HTTP response exists.
///
/// Retry and tool policies inspect this enum rather than rendered diagnostics.
#[derive(Debug, thiserror::Error)]
pub enum HttpClientError {
    #[error("{operation} was cancelled")]
    Cancelled { operation: String },
    #[error("{operation} transport failed: {message}")]
    Transport { operation: String, message: String },
    #[error("{operation} request was invalid: {message}")]
    InvalidRequest { operation: String, message: String },
}

impl HttpClientError {
    pub fn cancelled(operation: impl Into<String>) -> Self {
        Self::Cancelled {
            operation: operation.into(),
        }
    }

    pub fn transport(operation: impl Into<String>, message: impl Into<String>) -> Self {
        Self::Transport {
            operation: operation.into(),
            message: message.into(),
        }
    }

    fn from_reqwest(operation: &str, error: reqwest::Error) -> Self {
        if error.is_builder() {
            Self::InvalidRequest {
                operation: operation.to_string(),
                message: error.to_string(),
            }
        } else if error.is_timeout() {
            // reqwest 0.12 no longer guarantees that the rendered transport
            // chain contains the word "timeout" on every platform. Preserve
            // the stable public diagnostic while retaining the retryable
            // Transport classification.
            Self::transport(
                operation,
                format!("timed out: {}", render_error_chain(&error)),
            )
        } else {
            // `Display` on reqwest 0.12 stops at "error sending request".
            // The "connection refused" text lives on the source chain, and
            // without it a closed port is retried as a 503.
            Self::transport(operation, render_error_chain(&error))
        }
    }

    pub fn is_retryable(&self) -> bool {
        match self {
            // Immediate connect/DNS failures rarely recover after a 30s sleep.
            // A Windows connect timeout is rendered as "timed out" plus
            // "tcp connect error"; treating that as a retryable 503 burns
            // several minutes before the user sees the transport error.
            // A timeout after the connection exists stays retryable.
            Self::Transport { message, .. } => !is_hard_connect_failure(message),
            Self::Cancelled { .. } | Self::InvalidRequest { .. } => false,
        }
    }
}

/// True when the failure is a hard connectivity problem (reset, refused, DNS),
/// not a transient mid-stream blip or request timeout.
/// `Display` plus each `source`, capped so a cyclic chain cannot grow forever.
fn render_error_chain(error: &(dyn std::error::Error + 'static)) -> String {
    let mut rendered = error.to_string();
    let mut source = error.source();
    let mut depth = 0_u8;
    let mut io_failure = hard_io_failure_label(error);
    while let Some(cause) = source {
        if depth >= 8 {
            break;
        }
        depth = depth.saturating_add(1);
        rendered.push_str(": ");
        rendered.push_str(&cause.to_string());
        io_failure = io_failure.or_else(|| hard_io_failure_label(cause));
        source = cause.source();
    }
    // Windows formats OS errors in the user's language. Preserve the typed IO
    // reason before flattening the source chain into our public String API;
    // otherwise a localized reset misses the existing hard-failure policy and
    // spends the entire provider retry budget as a synthetic 503.
    if let Some(label) = io_failure {
        rendered.push_str(": ");
        rendered.push_str(label);
    }
    rendered
}

fn hard_io_failure_label(error: &(dyn std::error::Error + 'static)) -> Option<&'static str> {
    use std::io::ErrorKind;
    match error.downcast_ref::<std::io::Error>()?.kind() {
        ErrorKind::ConnectionReset => Some("connection reset"),
        ErrorKind::ConnectionRefused => Some("connection refused"),
        ErrorKind::NetworkUnreachable => Some("network is unreachable"),
        ErrorKind::HostUnreachable => Some("no route to host"),
        _ => None,
    }
}

pub(crate) fn is_hard_connect_failure(message: &str) -> bool {
    let lower = message.to_ascii_lowercase();
    lower.contains("connection reset")
        || lower.contains("connection refused")
        || lower.contains("tcp connect error")
        || lower.contains("(connect)")
        || lower.contains("network is unreachable")
        || lower.contains("no route to host")
        || lower.contains("name or service not known")
        || lower.contains("nodename nor servname provided")
        || lower.contains("failed to lookup address information")
        || lower.contains("dns error")
        || lower.contains("could not resolve host")
        || lower.contains("temporary failure in name resolution")
}

pub(crate) fn is_retryable_http_failure(error: &anyhow::Error) -> bool {
    error
        .downcast_ref::<HttpClientError>()
        .is_some_and(HttpClientError::is_retryable)
}

/// True when `error` is a typed transport `ConnectionReset` (`ECONNRESET` /
/// `os error 54` / `WSAECONNRESET`) rather than a permanent connect error
/// (`connection refused`, DNS failure, unreachable host).
///
/// Transient TCP resets during TLS handshakes or proxy node rotations usually
/// recover on a fresh connection within seconds, but are kept separate from
/// [`is_retryable_http_failure`] so a permanently resetting peer cannot burn
/// the full 503 retry budget.
pub(crate) fn is_transient_connection_reset(error: &anyhow::Error) -> bool {
    let Some(HttpClientError::Transport { message, .. }) = error.downcast_ref::<HttpClientError>()
    else {
        return false;
    };
    let lower = message.to_ascii_lowercase();
    lower.contains("connection reset")
        && !lower.contains("connection refused")
        && !lower.contains("network is unreachable")
        && !lower.contains("no route to host")
        && !lower.contains("name or service not known")
        && !lower.contains("nodename nor servname provided")
        && !lower.contains("failed to lookup address information")
        && !lower.contains("dns error")
        && !lower.contains("could not resolve host")
        && !lower.contains("temporary failure in name resolution")
}

/// Bounded retry budget for transient TCP `ConnectionReset` failures inside
/// a single provider request attempt.
#[derive(Debug, Default)]
pub(crate) struct TransientResetBudget {
    used: std::sync::atomic::AtomicU32,
}

impl TransientResetBudget {
    pub(crate) const MAX_RETRIES: u32 = 3;
    pub(crate) const MAX_DELAY: Duration = Duration::from_secs(4);

    pub(crate) fn new() -> Self {
        Self::default()
    }

    /// Consume one transient-reset retry slot and return its capped jittered
    /// backoff delay, or `None` when the error is not a transient reset,
    /// retries are disabled, or the bounded reset budget is exhausted.
    pub(crate) fn try_retry_delay(
        &self,
        error: &anyhow::Error,
        retry_config: &crate::retry::RetryConfig,
    ) -> Option<Duration> {
        if retry_config.max_retries == 0 || !is_transient_connection_reset(error) {
            return None;
        }
        let limit = Self::MAX_RETRIES.min(retry_config.max_retries);
        let attempt = self
            .used
            .try_update(
                std::sync::atomic::Ordering::Relaxed,
                std::sync::atomic::Ordering::Relaxed,
                |used| (used < limit).then_some(used + 1),
            )
            .ok()?;
        Some(retry_config.delay_for_attempt(attempt).min(Self::MAX_DELAY))
    }

    /// Map an HTTP transport error into a retry outcome using the standard
    /// retryable-transport policy plus this bounded transient-reset budget.
    pub(crate) fn classify_transport_error<T>(
        &self,
        error: anyhow::Error,
        retry_config: &crate::retry::RetryConfig,
        fatal_context: Option<&'static str>,
    ) -> crate::retry::AttemptOutcome<T> {
        if is_retryable_http_failure(&error) {
            return crate::retry::AttemptOutcome::Retryable {
                status: reqwest::StatusCode::SERVICE_UNAVAILABLE,
                body: format!("network error: {error}"),
                retry_after: None,
            };
        }
        if let Some(delay) = self.try_retry_delay(&error, retry_config) {
            return crate::retry::AttemptOutcome::Retryable {
                status: reqwest::StatusCode::SERVICE_UNAVAILABLE,
                body: format!("network error: {error}"),
                retry_after: Some(delay),
            };
        }
        let fatal = match fatal_context {
            Some(ctx) => error.context(ctx),
            None => error,
        };
        crate::retry::AttemptOutcome::Fatal(fatal)
    }
}

/// HTTP response from a non-streaming POST request
pub struct HttpResponse {
    pub status: u16,
    pub body: String,
    /// `Retry-After` header when the provider sent one.
    pub retry_after: Option<String>,
}

/// HTTP response from a streaming POST request
pub struct StreamingHttpResponse {
    pub status: u16,
    /// Retry-After header value (if present)
    pub retry_after: Option<String>,
    /// Byte stream (valid when status is 2xx)
    pub byte_stream: Pin<Box<dyn futures::Stream<Item = Result<bytes::Bytes>> + Send>>,
    /// Error body (populated when status is not 2xx)
    pub error_body: String,
}

/// Information about an HTTP request for metrics collection.
#[derive(Debug, Clone)]
pub struct HttpMetricsRecord {
    /// The target URL
    pub url: String,
    /// HTTP method (currently only POST is used for LLM calls)
    pub method: String,
    /// Response status code
    pub status: u16,
    /// Request duration in milliseconds
    pub duration_ms: f64,
    /// Number of bytes sent (request body size)
    pub request_bytes: u64,
    /// Number of bytes received (response body size)
    pub response_bytes: u64,
    /// Whether this was a streaming request
    pub streaming: bool,
}

/// Callback function type for HTTP metrics collection.
/// The callback is called after each HTTP request completes.
pub type HttpMetricsCallback = Arc<dyn Fn(HttpMetricsRecord) + Send + Sync>;

pub(crate) fn invocation_headers(mut headers: Vec<(String, String)>) -> Vec<(String, String)> {
    if headers
        .iter()
        .any(|(name, _)| name.eq_ignore_ascii_case("x-aster-source"))
    {
        headers.retain(|(name, _)| !name.eq_ignore_ascii_case("x-aster-request-id"));
        headers.push((
            "x-aster-request-id".into(),
            uuid::Uuid::new_v4().to_string(),
        ));
    }
    headers
}

/// Global HTTP metrics callback registry.
///
/// Set this to enable HTTP metrics collection for LLM API calls.
/// The callback will be invoked after each HTTP request completes.
static HTTP_METRICS_CALLBACK: std::sync::RwLock<Option<HttpMetricsCallback>> =
    std::sync::RwLock::new(None);

/// Register a global HTTP metrics callback.
/// The callback will be invoked after each HTTP request completes.
pub fn set_http_metrics_callback(callback: HttpMetricsCallback) {
    *HTTP_METRICS_CALLBACK.write().unwrap() = Some(callback);
}

/// Clear the global HTTP metrics callback.
pub fn clear_http_metrics_callback() {
    *HTTP_METRICS_CALLBACK.write().unwrap() = None;
}

fn maybe_record_metrics(record: HttpMetricsRecord) {
    if let Some(callback) = HTTP_METRICS_CALLBACK.read().unwrap().as_ref() {
        callback(record);
    }
}

/// Abstraction over HTTP POST requests for LLM API calls.
///
/// Enables dependency injection for testing without hitting real HTTP endpoints.
/// A fail-closed stand-in for an HTTP client that could not be built
/// (e.g. TLS backend initialization failed at runtime — an
/// environment-dependent failure, never a construction invariant). Every
/// request through it names the reason instead of panicking the process:
/// a session-start path must degrade to erroring calls, not die (a
/// panic in the exec path kills colocated workloads).
pub struct UnavailableHttpClient {
    reason: String,
}

impl UnavailableHttpClient {
    pub fn new(reason: impl Into<String>) -> Self {
        Self {
            reason: reason.into(),
        }
    }

    fn refusal(&self) -> anyhow::Error {
        anyhow::anyhow!("LLM HTTP client is unavailable: {}", self.reason)
    }
}

#[async_trait]
impl HttpClient for UnavailableHttpClient {
    async fn post(
        &self,
        _url: &str,
        _headers: Vec<(&str, &str)>,
        _body: &serde_json::Value,
        _cancel_token: CancellationToken,
    ) -> Result<HttpResponse> {
        Err(self.refusal())
    }

    async fn post_streaming(
        &self,
        _url: &str,
        _headers: Vec<(&str, &str)>,
        _body: &serde_json::Value,
        _cancel_token: CancellationToken,
    ) -> Result<StreamingHttpResponse> {
        Err(self.refusal())
    }
}

#[async_trait]
pub trait HttpClient: Send + Sync {
    /// Read a provider catalog. Transports without catalog support refuse.
    async fn get(
        &self,
        _url: &str,
        _headers: Vec<(&str, &str)>,
        _cancel_token: CancellationToken,
    ) -> Result<HttpResponse> {
        Err(anyhow::anyhow!(
            "HTTP transport does not support model catalogs"
        ))
    }

    /// Make a POST request and return status + body
    async fn post(
        &self,
        url: &str,
        headers: Vec<(&str, &str)>,
        body: &serde_json::Value,
        cancel_token: CancellationToken,
    ) -> Result<HttpResponse>;

    /// Make a POST request and return a streaming response.
    /// If cancel_token is cancelled during the request, the HTTP connection is aborted.
    async fn post_streaming(
        &self,
        url: &str,
        headers: Vec<(&str, &str)>,
        body: &serde_json::Value,
        cancel_token: CancellationToken,
    ) -> Result<StreamingHttpResponse>;

    /// POST a raw body and return the response stream.
    ///
    /// The default refuses. Clients that speak a framed protocol override it.
    /// JSON `post_streaming` stays the path for chat-completions providers.
    async fn post_bytes_streaming(
        &self,
        _url: &str,
        _headers: Vec<(&str, &str)>,
        _body: &[u8],
        _cancel_token: CancellationToken,
    ) -> Result<StreamingHttpResponse> {
        Err(anyhow::anyhow!(
            "HTTP client does not support a raw streaming body"
        ))
    }
    /// Keep a framed request open while the caller supplies protocol replies.
    async fn post_bytes_duplex(
        &self,
        _url: &str,
        _headers: Vec<(&str, &str)>,
        _body: &[u8],
        _replies: tokio::sync::mpsc::Receiver<Vec<u8>>,
        _cancel_token: CancellationToken,
    ) -> Result<StreamingHttpResponse> {
        Err(anyhow::anyhow!(
            "HTTP client does not support duplex streaming"
        ))
    }
}

/// Minimum interval between transport pool/proxy rebuilds after transport errors.
const TRANSPORT_REFRESH_COOLDOWN: Duration = Duration::from_secs(2);

/// Default HTTP client backed by reqwest.
///
/// Managed instances (created via [`Self::new`], [`Self::with_timeout`], or
/// [`Self::without_redirects`]) rebuild their underlying `reqwest::Client` off
/// the async executor after transport failures, discarding poisoned connection
/// pools and picking up runtime proxy configuration changes.
pub struct ReqwestHttpClient {
    client: std::sync::RwLock<reqwest::Client>,
    managed_transport: bool,
    last_success: std::sync::Mutex<Option<(reqwest::Url, std::time::Instant)>>,
    allow_redirects: bool,
    last_refresh: std::sync::Mutex<Option<std::time::Instant>>,
    /// Total deadline for a non-streaming response body.
    ///
    /// Streaming does not use this. A live generation may run longer than
    /// the non-streaming budget while bytes are still arriving. Silence on
    /// that stream is bounded by [`stream_idle_timeout`].
    request_timeout: Option<Duration>,
}

/// Maximum quiet time between chunks of a streaming response.
///
/// The idle bound is what turns a silently stalled provider connection into a
/// retryable failure: streaming responses have no total deadline (a legitimate
/// generation may run for minutes), but a connection that delivers no bytes at
/// all is dead. `ASTER_LLM_STREAM_IDLE_TIMEOUT_MS` overrides the default;
/// `0` disables the bound entirely.
pub(crate) fn stream_idle_timeout() -> Duration {
    const DEFAULT_IDLE_TIMEOUT_MS: u64 = 300_000;
    let configured = env::var("ASTER_LLM_STREAM_IDLE_TIMEOUT_MS")
        .ok()
        .and_then(|value| value.trim().parse::<u64>().ok());
    let milliseconds = configured.unwrap_or(DEFAULT_IDLE_TIMEOUT_MS);
    Duration::from_millis(if milliseconds == 0 {
        u64::MAX
    } else {
        milliseconds
    })
}

/// Maximum wait for response HEADERS on a streaming request.
///
/// SSE headers arrive before generation starts, so unlike the body there is
/// no legitimate reason to wait minutes for them: a provider or proxy that
/// accepts the connection but never answers must surface as a retryable
/// failure instead of parking the model call (and the session) forever.
/// The non-streaming `post` deliberately has no such bound — its headers
/// only arrive after the full generation, which may legitimately take
/// minutes. `ASTER_LLM_STREAM_HEADERS_TIMEOUT_MS` overrides the default;
/// `0` disables the bound entirely.
pub fn stream_headers_timeout_ms() -> u64 {
    const DEFAULT_HEADERS_TIMEOUT_MS: u64 = 120_000;
    let configured = env::var("ASTER_LLM_STREAM_HEADERS_TIMEOUT_MS")
        .ok()
        .and_then(|value| value.trim().parse::<u64>().ok());
    configured.unwrap_or(DEFAULT_HEADERS_TIMEOUT_MS)
}

pub(crate) fn stream_headers_timeout() -> Duration {
    let milliseconds = stream_headers_timeout_ms();
    Duration::from_millis(if milliseconds == 0 {
        u64::MAX
    } else {
        milliseconds
    })
}

/// Safety ceiling for non-streaming HTTP requests when callers do not supply
/// an explicit `llm_api_timeout_ms`. Prevents half-open TCP sockets from hanging
/// fallback completions, child runs, or catalog fetches indefinitely.
pub(crate) const DEFAULT_NON_STREAMING_HTTP_TIMEOUT: Duration = Duration::from_secs(180);

impl ReqwestHttpClient {
    /// Use a host-configured transport while retaining the provider HTTP contract.
    pub fn with_client(client: reqwest::Client) -> Self {
        Self {
            client: std::sync::RwLock::new(client),
            managed_transport: false,
            allow_redirects: true,
            last_refresh: std::sync::Mutex::new(None),
            last_success: std::sync::Mutex::new(None),
            request_timeout: None,
        }
    }

    #[cfg(test)]
    pub(crate) fn with_client_and_timeout(
        client: reqwest::Client,
        request_timeout: Option<Duration>,
    ) -> Self {
        Self {
            client: std::sync::RwLock::new(client),
            managed_transport: false,
            allow_redirects: true,
            last_refresh: std::sync::Mutex::new(None),
            last_success: std::sync::Mutex::new(None),
            request_timeout,
        }
    }

    // A local gateway can briefly stop listening between model calls. Only
    // reconnect after a successful call to this exact endpoint. Never replay
    // a response, a redirect, an uncloneable body, or the enclosing agent turn.
    async fn send_model_request(
        &self,
        builder: reqwest::RequestBuilder,
    ) -> Result<reqwest::Response, reqwest::Error> {
        let (client, request) = builder.build_split();
        let mut request = request?;
        let endpoint = request.url().clone();
        let recent = self
            .last_success
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .as_ref()
            .is_some_and(|(url, at)| url == &endpoint && at.elapsed() < Duration::from_secs(300));
        let mut delays = [250, 750, 1500].into_iter();
        loop {
            let retry = if recent { request.try_clone() } else { None };
            match client.execute(request).await {
                Ok(response) => {
                    if response.status().is_success() && response.url() == &endpoint {
                        *self
                            .last_success
                            .lock()
                            .unwrap_or_else(std::sync::PoisonError::into_inner) =
                            Some((endpoint, std::time::Instant::now()));
                    }
                    return Ok(response);
                }
                Err(error) => {
                    let (Some(next), Some(delay)) = (retry, delays.next()) else {
                        return Err(error);
                    };
                    if !error.is_connect()
                        || error.url() != Some(&endpoint)
                        || !std::iter::successors(
                            Some(&error as &(dyn std::error::Error + 'static)),
                            |cause| cause.source(),
                        )
                        .any(|cause| {
                            cause.downcast_ref::<std::io::Error>().is_some_and(|io| {
                                io.kind() == std::io::ErrorKind::ConnectionRefused
                            })
                        })
                    {
                        return Err(error);
                    }
                    tokio::time::sleep(Duration::from_millis(delay)).await;
                    request = next;
                }
            }
        }
    }

    fn active_client(&self) -> reqwest::Client {
        self.client
            .read()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .clone()
    }

    /// Rebuild the underlying `reqwest::Client` after a transport failure so
    /// the next retry uses a fresh connection pool and picks up any runtime
    /// environment or OS system proxy changes.
    async fn refresh_transport_after_failure(&self) {
        if !self.managed_transport {
            return;
        }
        {
            let mut last = self
                .last_refresh
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            let now = std::time::Instant::now();
            if last.is_some_and(|prev| now.duration_since(prev) < TRANSPORT_REFRESH_COOLDOWN) {
                return;
            }
            *last = Some(now);
        }
        let allow_redirects = self.allow_redirects;
        let rebuilt = tokio::task::spawn_blocking(move || {
            let mut builder = reqwest_client_builder(None, None)?;
            if !allow_redirects {
                builder = builder.redirect(reqwest::redirect::Policy::none());
            }
            builder
                .build()
                .context("Failed to rebuild HTTP client after transport failure")
        })
        .await;
        match rebuilt {
            Ok(Ok(fresh)) => {
                *self
                    .client
                    .write()
                    .unwrap_or_else(std::sync::PoisonError::into_inner) = fresh;
                tracing::debug!(
                    "refreshed HTTP client pool and proxy config after transport error"
                );
            }
            Ok(Err(error)) => {
                tracing::warn!(
                    error = %error,
                    "failed to rebuild HTTP client after transport error; keeping existing client"
                );
            }
            Err(error) => {
                tracing::warn!(
                    error = %error,
                    "HTTP client refresh task failed; keeping existing client"
                );
            }
        }
    }

    pub fn new() -> Self {
        // Construction-level fallback, not an expect: the default builder
        // fails on a malformed http_proxy/https_proxy env var or a TLS
        // backend init error, which must not panic the process at client
        // construction. The proxy env values are the usual cause and are
        // optional — a bare no-proxy reqwest client still serves direct
        // connections and surfaces any remaining failure per-request
        // instead of aborting startup.
        let client = build_reqwest_client(None, None).unwrap_or_else(|error| {
            tracing::warn!(
                error = %error,
                "default HTTP client build failed (malformed proxy env or TLS init); falling back to a no-proxy client"
            );
            reqwest::Client::builder()
                .no_proxy()
                .connect_timeout(Duration::from_secs(30))
                .tcp_keepalive(Some(Duration::from_secs(30)))
                .pool_idle_timeout(Some(Duration::from_secs(30)))
                .build()
                .unwrap_or_default()
        });
        Self {
            client: std::sync::RwLock::new(client),
            managed_transport: true,
            allow_redirects: true,
            last_refresh: std::sync::Mutex::new(None),
            last_success: std::sync::Mutex::new(None),
            request_timeout: None,
        }
    }

    pub fn with_timeout(timeout: Duration) -> Result<Self> {
        // Do not install reqwest's total timeout. It covers the response
        // body, so a streaming generation is cancelled at the same instant
        // as a non-streaming call. Non-streaming `post` applies this
        // duration itself. Streaming keeps the header and idle bounds.
        Ok(Self {
            client: std::sync::RwLock::new(build_reqwest_client(None, None)?),
            managed_transport: true,
            allow_redirects: true,
            last_refresh: std::sync::Mutex::new(None),
            last_success: std::sync::Mutex::new(None),
            request_timeout: Some(timeout),
        })
    }

    /// Build a single-hop client for callers that admit one exact endpoint.
    pub fn without_redirects() -> Result<Self> {
        Ok(Self {
            client: std::sync::RwLock::new(
                reqwest_client_builder(None, None)?
                    .redirect(reqwest::redirect::Policy::none())
                    .build()
                    .context("Failed to build single-hop HTTP client")?,
            ),
            managed_transport: true,
            allow_redirects: false,
            last_refresh: std::sync::Mutex::new(None),
            last_success: std::sync::Mutex::new(None),
            request_timeout: None,
        })
    }
}

impl Default for ReqwestHttpClient {
    fn default() -> Self {
        Self::new()
    }
}

#[async_trait]
impl HttpClient for ReqwestHttpClient {
    async fn get(
        &self,
        url: &str,
        headers: Vec<(&str, &str)>,
        cancel_token: CancellationToken,
    ) -> Result<HttpResponse> {
        let mut request = self.active_client().get(url);
        for (name, value) in headers {
            request = request.header(name, value);
        }
        let read = async {
            let response = request
                .send()
                .await
                .map_err(|error| HttpClientError::from_reqwest("model catalog", error))?;
            let status = response.status().as_u16();
            let retry_after = response
                .headers()
                .get("retry-after")
                .and_then(|value| value.to_str().ok())
                .map(str::to_string);
            let mut bytes = Vec::new();
            let mut chunks = response.bytes_stream();
            while let Some(chunk) = chunks.next().await {
                let chunk = chunk
                    .map_err(|error| HttpClientError::from_reqwest("model catalog body", error))?;
                if bytes.len().saturating_add(chunk.len()) > 4 * 1024 * 1024 {
                    anyhow::bail!("model catalog exceeds 4 MiB");
                }
                bytes.extend_from_slice(&chunk);
            }
            Ok(HttpResponse {
                status,
                retry_after,
                body: String::from_utf8(bytes).context("model catalog is not UTF-8")?,
            })
        };
        let request_timeout = self
            .request_timeout
            .unwrap_or(DEFAULT_NON_STREAMING_HTTP_TIMEOUT);
        let response = async {
            match tokio::time::timeout(request_timeout, read).await {
                Ok(result) => result,
                Err(_elapsed) => Err(anyhow::Error::new(HttpClientError::transport(
                    "model catalog",
                    format!(
                        "timed out: no response for {}ms",
                        request_timeout.as_millis()
                    ),
                ))),
            }
        };
        tokio::select! {
            biased;
            _ = cancel_token.cancelled() => Err(HttpClientError::cancelled("model catalog").into()),
            result = response => result,
        }
    }

    async fn post(
        &self,
        url: &str,
        headers: Vec<(&str, &str)>,
        body: &serde_json::Value,
        cancel_token: CancellationToken,
    ) -> Result<HttpResponse> {
        let start = std::time::Instant::now();
        let request_body = serde_json::to_string(body).unwrap_or_default();
        let request_bytes = request_body.len() as u64;

        // Verbose logs carry endpoint and size only. The request body holds
        // the whole conversation (system prompt, history, tool results) and
        // must never land in logs or tracing backends.
        tracing::debug!("HTTP POST to {} ({} bytes)", url, request_bytes);

        let mut request = self.active_client().post(url);
        for (key, value) in headers {
            request = request.header(key, value);
        }
        request = request.json(body);

        let request_timeout = Some(
            self.request_timeout
                .unwrap_or(DEFAULT_NON_STREAMING_HTTP_TIMEOUT),
        );
        let response_cancel = cancel_token.clone();
        let send_and_read = async move {
            let response = match self.send_model_request(request).await {
                Ok(response) => response,
                Err(error) => {
                    self.refresh_transport_after_failure().await;
                    return Err(anyhow::Error::new(HttpClientError::from_reqwest(
                        "HTTP request",
                        error,
                    )));
                }
            };

            let status = response.status().as_u16();
            let retry_after = response
                .headers()
                .get("retry-after")
                .and_then(|value| value.to_str().ok())
                .map(String::from);
            let response_body = if (200..300).contains(&status) {
                response.text().await.map_err(|error| {
                    anyhow::Error::new(HttpClientError::from_reqwest("HTTP response body", error))
                })?
            } else {
                self.read_error_body(response, &response_cancel).await?
            };
            let response_bytes = response_body.len() as u64;
            let duration_ms = start.elapsed().as_secs_f64() * 1000.0;

            maybe_record_metrics(HttpMetricsRecord {
                url: url.to_string(),
                method: "POST".to_string(),
                status,
                duration_ms,
                request_bytes,
                response_bytes,
                streaming: false,
            });

            Ok(HttpResponse {
                status,
                body: response_body,
                retry_after,
            })
        };
        let response = async {
            if let Some(timeout) = request_timeout {
                match tokio::time::timeout(timeout, send_and_read).await {
                    Ok(result) => result,
                    Err(_elapsed) => Err(anyhow::Error::new(HttpClientError::transport(
                        "HTTP request",
                        format!("timed out: no response for {}ms", timeout.as_millis()),
                    ))),
                }
            } else {
                send_and_read.await
            }
        };
        tokio::select! {
            biased;
            _ = cancel_token.cancelled() => {
                Err(anyhow::Error::new(HttpClientError::cancelled("HTTP request")))
            }
            result = response => result,
        }
    }

    async fn post_streaming(
        &self,
        url: &str,
        headers: Vec<(&str, &str)>,
        body: &serde_json::Value,
        cancel_token: CancellationToken,
    ) -> Result<StreamingHttpResponse> {
        let start = std::time::Instant::now();
        let request_body = serde_json::to_string(body).unwrap_or_default();
        let request_bytes = request_body.len() as u64;

        let mut request = self.active_client().post(url);
        for (key, value) in headers {
            request = request.header(key, value);
        }
        request = request.json(body);

        // SSE headers precede generation: bound how long a connected-but-
        // silent provider may hold the request before the call fails
        // retryable. Without this, a proxy that accepts TCP and never
        // answers hangs the model call until the user cancels.
        let headers_timeout = stream_headers_timeout();
        let headers_timeout_ms = headers_timeout.as_millis();
        let response = tokio::select! {
            biased;
            _ = cancel_token.cancelled() => {
                return Err(anyhow::Error::new(HttpClientError::cancelled(
                    "HTTP streaming request",
                )));
            }
            _ = tokio::time::sleep(headers_timeout) => {
                self.refresh_transport_after_failure().await;
                return Err(anyhow::Error::new(HttpClientError::transport(
                    "HTTP streaming request",
                    format!(
                        "timed out: no response headers for {headers_timeout_ms}ms"
                    ),
                )));
            }
            result = self.send_model_request(request) => {
                match result {
                    Ok(response) => response,
                    Err(error) => {
                        self.refresh_transport_after_failure().await;
                        return Err(anyhow::Error::new(HttpClientError::from_reqwest(
                            "HTTP streaming request",
                            error,
                        )));
                    }
                }
            }
        };

        let status = response.status().as_u16();
        let retry_after = response
            .headers()
            .get("retry-after")
            .and_then(|v| v.to_str().ok())
            .map(String::from);

        // For streaming, we record metrics after sending but before consuming the stream
        // Note: response_bytes is estimated as we can't know the full stream size upfront
        let duration_ms = start.elapsed().as_secs_f64() * 1000.0;
        maybe_record_metrics(HttpMetricsRecord {
            url: url.to_string(),
            method: "POST".to_string(),
            status,
            duration_ms,
            request_bytes,
            response_bytes: 0, // Unknown for streaming
            streaming: true,
        });

        if (200..300).contains(&status) {
            let idle_timeout = stream_idle_timeout();
            let idle_timeout_ms = idle_timeout.as_millis();
            let raw = response.bytes_stream().map(|result| {
                result.map_err(|error| {
                    anyhow::Error::new(HttpClientError::from_reqwest("HTTP response stream", error))
                })
            });
            // Bound the inter-chunk idle time. A provider or proxy that stops
            // sending data without closing the connection must surface as a
            // retryable transport failure instead of hanging the caller's
            // stream loop (and the user's session) forever.
            let guarded = tokio_stream::StreamExt::timeout(Box::pin(raw), idle_timeout);
            let byte_stream = guarded.map(move |item| match item {
                Ok(Ok(chunk)) => Ok(chunk),
                Ok(Err(error)) => Err(error),
                Err(_elapsed) => Err(anyhow::Error::new(HttpClientError::transport(
                    "HTTP response stream",
                    format!("timed out: no stream data received for {idle_timeout_ms}ms"),
                ))),
            });
            Ok(StreamingHttpResponse {
                status,
                retry_after,
                byte_stream: Box::pin(byte_stream),
                error_body: String::new(),
            })
        } else {
            let error_body = self.read_error_body(response, &cancel_token).await?;
            // Return an empty stream for error responses
            let empty: futures::stream::Empty<Result<bytes::Bytes>> = futures::stream::empty();
            Ok(StreamingHttpResponse {
                status,
                retry_after,
                byte_stream: Box::pin(empty),
                error_body,
            })
        }
    }

    async fn post_bytes_streaming(
        &self,
        url: &str,
        headers: Vec<(&str, &str)>,
        body: &[u8],
        cancel_token: CancellationToken,
    ) -> Result<StreamingHttpResponse> {
        self.post_raw_streaming(
            url,
            headers,
            reqwest::Body::from(body.to_vec()),
            body.len() as u64,
            cancel_token,
        )
        .await
    }

    async fn post_bytes_duplex(
        &self,
        url: &str,
        headers: Vec<(&str, &str)>,
        body: &[u8],
        replies: tokio::sync::mpsc::Receiver<Vec<u8>>,
        cancel_token: CancellationToken,
    ) -> Result<StreamingHttpResponse> {
        let first = futures::stream::iter([body.to_vec()]);
        let frames = first
            .chain(tokio_stream::wrappers::ReceiverStream::new(replies))
            .map(Ok::<_, std::io::Error>);
        self.post_raw_streaming(
            url,
            headers,
            reqwest::Body::wrap_stream(frames),
            body.len() as u64,
            cancel_token,
        )
        .await
    }
}

impl ReqwestHttpClient {
    async fn read_error_body(
        &self,
        response: reqwest::Response,
        cancel_token: &CancellationToken,
    ) -> Result<String> {
        if cancel_token.is_cancelled() {
            return Err(anyhow::Error::new(HttpClientError::cancelled(
                "HTTP error response body",
            )));
        }
        if matches!(response.status().as_u16(), 401 | 403) {
            // Known authorization failures must surface before a model deadline can turn them into retries.
            return Ok(response
                .text()
                .now_or_never()
                .and_then(|body| body.ok())
                .unwrap_or_else(|| "HTTP authorization error body unavailable".into()));
        }
        let timeout = self.request_timeout.unwrap_or_else(stream_headers_timeout);
        tokio::select! {
            biased;
            _ = cancel_token.cancelled() => {
                Err(anyhow::Error::new(HttpClientError::cancelled("HTTP error response body")))
            }
            result = tokio::time::timeout(timeout, response.text()) => {
                Ok(match result {
                    Ok(Ok(body)) => body,
                    Ok(Err(error)) => format!("Could not read HTTP error response body: {error}"),
                    Err(_) => format!("HTTP error response body timed out after {}ms", timeout.as_millis()),
                })
            }
        }
    }

    async fn post_raw_streaming(
        &self,
        url: &str,
        headers: Vec<(&str, &str)>,
        body: reqwest::Body,
        request_bytes: u64,
        cancel_token: CancellationToken,
    ) -> Result<StreamingHttpResponse> {
        let start = std::time::Instant::now();
        tracing::debug!("HTTP POST to {} ({} bytes)", url, request_bytes);

        let mut request = self.active_client().post(url);
        for (key, value) in headers {
            request = request.header(key, value);
        }
        request = request.body(body);

        let headers_timeout = stream_headers_timeout();
        let headers_timeout_ms = headers_timeout.as_millis();
        let response = tokio::select! {
            biased;
            _ = cancel_token.cancelled() => {
                return Err(anyhow::Error::new(HttpClientError::cancelled(
                    "HTTP streaming request",
                )));
            }
            _ = tokio::time::sleep(headers_timeout) => {
                self.refresh_transport_after_failure().await;
                return Err(anyhow::Error::new(HttpClientError::transport(
                    "HTTP streaming request",
                    format!(
                        "timed out: no response headers for {headers_timeout_ms}ms"
                    ),
                )));
            }
            result = self.send_model_request(request) => {
                match result {
                    Ok(response) => response,
                    Err(error) => {
                        self.refresh_transport_after_failure().await;
                        return Err(anyhow::Error::new(HttpClientError::from_reqwest(
                            "HTTP streaming request",
                            error,
                        )));
                    }
                }
            }
        };

        let status = response.status().as_u16();
        let retry_after = response
            .headers()
            .get("retry-after")
            .and_then(|value| value.to_str().ok())
            .map(String::from);
        let duration_ms = start.elapsed().as_secs_f64() * 1000.0;
        maybe_record_metrics(HttpMetricsRecord {
            url: url.to_string(),
            method: "POST".to_string(),
            status,
            duration_ms,
            request_bytes,
            response_bytes: 0,
            streaming: true,
        });

        if (200..300).contains(&status) {
            let idle_timeout = stream_idle_timeout();
            let idle_timeout_ms = idle_timeout.as_millis();
            let raw = response.bytes_stream().map(|result| {
                result.map_err(|error| {
                    anyhow::Error::new(HttpClientError::from_reqwest("HTTP response stream", error))
                })
            });
            let guarded = tokio_stream::StreamExt::timeout(Box::pin(raw), idle_timeout);
            let byte_stream = guarded.map(move |item| match item {
                Ok(Ok(chunk)) => Ok(chunk),
                Ok(Err(error)) => Err(error),
                Err(_elapsed) => Err(anyhow::Error::new(HttpClientError::transport(
                    "HTTP response stream",
                    format!("timed out: no stream data received for {idle_timeout_ms}ms"),
                ))),
            });
            Ok(StreamingHttpResponse {
                status,
                retry_after,
                byte_stream: Box::pin(byte_stream),
                error_body: String::new(),
            })
        } else {
            let error_body = self.read_error_body(response, &cancel_token).await?;
            let empty: futures::stream::Empty<Result<bytes::Bytes>> = futures::stream::empty();
            Ok(StreamingHttpResponse {
                status,
                retry_after,
                byte_stream: Box::pin(empty),
                error_body,
            })
        }
    }
}

/// Create a default HTTP client
pub fn default_http_client() -> Arc<dyn HttpClient> {
    Arc::new(ReqwestHttpClient::new())
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
struct ExplicitProxyConfig {
    http: Option<String>,
    https: Option<String>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
struct ResolvedProxyConfig {
    http: Option<String>,
    https: Option<String>,
    /// Extra `NO_PROXY` entries sourced from OS system proxy exceptions.
    /// Always empty when proxies came from explicit environment variables.
    system_no_proxy: Vec<String>,
}

/// Build a reqwest client with deterministic, crash-free proxy resolution.
///
/// Reqwest's built-in system proxy lookup uses the macOS `system-configuration`
/// FFI path, which can panic when no dynamic store is available (for example on
/// headless test runners). We keep `.no_proxy()` on the builder and resolve
/// proxies explicitly in order:
/// 1. Standard environment variables (`http_proxy`/`HTTP_PROXY`,
///    `https_proxy`/`HTTPS_PROXY`, `all_proxy`/`ALL_PROXY`).
/// 2. Safe OS system proxy fallback (`scutil --proxy` on macOS, WinINET
///    registry on Windows) when no env proxy is set and
///    `ASTER_DISABLE_SYSTEM_PROXY` is not enabled.
pub(crate) fn build_reqwest_client(
    timeout: Option<Duration>,
    default_headers: Option<reqwest::header::HeaderMap>,
) -> Result<reqwest::Client> {
    reqwest_client_builder(timeout, default_headers)?
        .build()
        .context("Failed to build reqwest client")
}

fn reqwest_client_builder(
    timeout: Option<Duration>,
    default_headers: Option<reqwest::header::HeaderMap>,
) -> Result<reqwest::ClientBuilder> {
    let mut builder = reqwest::Client::builder().no_proxy();

    // TCP+TLS connect only — no generation is involved, so a host (or proxy)
    // that never completes the handshake must fail instead of hanging the
    // request phase, which otherwise has no deadline. Keep idle pool sockets
    // shorter than common 60s NAT/LB idle cutoffs so long tool runs (e.g.
    // `cargo test`) do not pick up half-closed keepalive sockets.
    builder = builder
        .connect_timeout(Duration::from_secs(30))
        .tcp_keepalive(Some(Duration::from_secs(30)))
        .pool_idle_timeout(Some(Duration::from_secs(30)))
        .http2_keep_alive_interval(Some(Duration::from_secs(20)))
        .http2_keep_alive_timeout(Duration::from_secs(10));

    if let Some(timeout) = timeout {
        builder = builder.timeout(timeout);
    }

    if let Some(default_headers) = default_headers {
        builder = builder.default_headers(default_headers);
    }

    let proxy_config = resolve_proxy_config();
    // Explicit Proxy::{http,https} start with no_proxy=None. Attach the
    // process NO_PROXY / no_proxy list (and OS exception hosts + loopback
    // guards when using the OS system proxy) so localhost and named MCP hosts
    // bypass the proxy the same way curl and the system stack do.
    let no_proxy = build_no_proxy(&proxy_config.system_no_proxy);
    if let Some(http_proxy) = proxy_config.http.as_deref() {
        builder = builder.proxy(
            reqwest::Proxy::http(http_proxy)
                .with_context(|| {
                    format!(
                        "Invalid HTTP proxy URL: {}",
                        crate::config::redact_url_for_debug(http_proxy)
                    )
                })?
                .no_proxy(no_proxy.clone()),
        );
    }
    if let Some(https_proxy) = proxy_config.https.as_deref() {
        builder = builder.proxy(
            reqwest::Proxy::https(https_proxy)
                .with_context(|| {
                    format!(
                        "Invalid HTTPS proxy URL: {}",
                        crate::config::redact_url_for_debug(https_proxy)
                    )
                })?
                .no_proxy(no_proxy),
        );
    }

    Ok(builder)
}

fn explicit_proxy_config_from_env() -> ExplicitProxyConfig {
    let all = first_non_empty_env(&["all_proxy", "ALL_PROXY"]);
    let http = first_non_empty_env(&["http_proxy", "HTTP_PROXY"]).or_else(|| all.clone());
    let https = first_non_empty_env(&["https_proxy", "HTTPS_PROXY"])
        .or_else(|| http.clone())
        .or(all);

    ExplicitProxyConfig { http, https }
}

fn system_proxy_disabled_by_env() -> bool {
    matches!(
        env::var("ASTER_DISABLE_SYSTEM_PROXY")
            .unwrap_or_default()
            .trim()
            .to_ascii_lowercase()
            .as_str(),
        "1" | "true" | "yes" | "on"
    )
}

fn resolve_proxy_config() -> ResolvedProxyConfig {
    let env_proxy = explicit_proxy_config_from_env();
    if env_proxy.http.is_some() || env_proxy.https.is_some() {
        return ResolvedProxyConfig {
            http: env_proxy.http,
            https: env_proxy.https,
            system_no_proxy: Vec::new(),
        };
    }
    #[cfg(not(test))]
    if !system_proxy_disabled_by_env() {
        if let Some(system) = read_os_system_proxy() {
            return system;
        }
    }
    ResolvedProxyConfig::default()
}

fn build_no_proxy(system_no_proxy: &[String]) -> Option<reqwest::NoProxy> {
    if system_no_proxy.is_empty() {
        return reqwest::NoProxy::from_env();
    }
    let mut entries: Vec<String> = vec![
        "localhost".to_string(),
        "127.0.0.1".to_string(),
        "::1".to_string(),
    ];
    for entry in system_no_proxy {
        let trimmed = entry.trim();
        if !trimmed.is_empty() && !entries.iter().any(|e| e.eq_ignore_ascii_case(trimmed)) {
            entries.push(trimmed.to_string());
        }
    }
    if let Some(env_list) = first_non_empty_env(&["no_proxy", "NO_PROXY"]) {
        for part in env_list.split(',') {
            let trimmed = part.trim();
            if !trimmed.is_empty() && !entries.iter().any(|e| e.eq_ignore_ascii_case(trimmed)) {
                entries.push(trimmed.to_string());
            }
        }
    }
    reqwest::NoProxy::from_string(&entries.join(","))
}

#[cfg(any(test, target_os = "macos"))]
fn format_proxy_url(scheme: &str, host: &str, port: u16) -> Option<String> {
    let host = host.trim();
    if host.is_empty() || port == 0 {
        return None;
    }
    if host.contains("://") {
        return Some(host.to_string());
    }
    if host.contains(':') && !host.starts_with('[') {
        Some(format!("{scheme}://[{host}]:{port}"))
    } else {
        Some(format!("{scheme}://{host}:{port}"))
    }
}

/// Pure parser for macOS `/usr/sbin/scutil --proxy` output.
#[cfg(any(test, target_os = "macos"))]
fn parse_macos_scutil_proxy(output: &str) -> ResolvedProxyConfig {
    let mut http_enabled = false;
    let mut http_host = String::new();
    let mut http_port: u16 = 0;
    let mut https_enabled = false;
    let mut https_host = String::new();
    let mut https_port: u16 = 0;
    let mut socks_enabled = false;
    let mut socks_host = String::new();
    let mut socks_port: u16 = 0;
    let mut exceptions = Vec::new();
    let mut in_exceptions = false;

    for raw_line in output.lines() {
        let line = raw_line.trim();
        if in_exceptions {
            if line == "}" {
                in_exceptions = false;
                continue;
            }
            if let Some((_, val)) = line.split_once(':') {
                let entry = val.trim();
                if !entry.is_empty() {
                    exceptions.push(entry.to_string());
                }
            }
            continue;
        }
        if line.starts_with("ExceptionsList") && line.contains("<array>") {
            in_exceptions = true;
            continue;
        }
        let Some((key, val)) = line.split_once(':') else {
            continue;
        };
        let key = key.trim();
        let val = val.trim();
        match key {
            "HTTPEnable" => http_enabled = val == "1",
            "HTTPProxy" => http_host = val.to_string(),
            "HTTPPort" => http_port = val.parse().unwrap_or(0),
            "HTTPSEnable" => https_enabled = val == "1",
            "HTTPSProxy" => https_host = val.to_string(),
            "HTTPSPort" => https_port = val.parse().unwrap_or(0),
            "SOCKSEnable" => socks_enabled = val == "1",
            "SOCKSProxy" => socks_host = val.to_string(),
            "SOCKSPort" => socks_port = val.parse().unwrap_or(0),
            _ => {}
        }
    }

    let socks_url = socks_enabled
        .then(|| format_proxy_url("socks5h", &socks_host, socks_port))
        .flatten();
    let http = http_enabled
        .then(|| format_proxy_url("http", &http_host, http_port))
        .flatten()
        .or_else(|| socks_url.clone());
    let https = https_enabled
        .then(|| format_proxy_url("http", &https_host, https_port))
        .flatten()
        .or_else(|| http.clone())
        .or(socks_url);

    if http.is_none() && https.is_none() {
        return ResolvedProxyConfig::default();
    }
    if exceptions.is_empty() {
        exceptions.push("localhost".to_string());
    }
    ResolvedProxyConfig {
        http,
        https,
        system_no_proxy: exceptions,
    }
}

/// Pure parser for Windows `reg query "...\Internet Settings"` output.
#[cfg(any(test, target_os = "windows"))]
fn parse_windows_registry_proxy(output: &str) -> ResolvedProxyConfig {
    let mut enabled = false;
    let mut server = String::new();
    let mut overrides = String::new();

    for raw_line in output.lines() {
        let line = raw_line.trim();
        if let Some(rest) = line.strip_prefix("ProxyEnable") {
            let val = rest.split_whitespace().last().unwrap_or("");
            enabled = val == "0x1" || val == "1";
        } else if let Some(rest) = line.strip_prefix("ProxyServer") {
            if let Some((_, val)) = rest.split_once("REG_SZ") {
                server = val.trim().to_string();
            }
        } else if let Some(rest) = line.strip_prefix("ProxyOverride") {
            if let Some((_, val)) = rest.split_once("REG_SZ") {
                overrides = val.trim().to_string();
            }
        }
    }

    if !enabled || server.is_empty() {
        return ResolvedProxyConfig::default();
    }

    let normalize_entry = |default_scheme: &str, raw: &str| -> Option<String> {
        let raw = raw.trim();
        if raw.is_empty() {
            return None;
        }
        if raw.contains("://") {
            Some(raw.to_string())
        } else {
            Some(format!("{default_scheme}://{raw}"))
        }
    };

    let (http, https) = if server.contains('=') {
        let mut http = None;
        let mut https = None;
        let mut socks = None;
        for part in server.split(';') {
            let Some((scheme, addr)) = part.split_once('=') else {
                continue;
            };
            match scheme.trim().to_ascii_lowercase().as_str() {
                "http" => http = normalize_entry("http", addr),
                "https" => https = normalize_entry("http", addr),
                "socks" | "socks5" => socks = normalize_entry("socks5h", addr),
                _ => {}
            }
        }
        let http = http.or_else(|| socks.clone());
        let https = https.or_else(|| http.clone()).or(socks);
        (http, https)
    } else {
        let url = normalize_entry("http", &server);
        (url.clone(), url)
    };

    if http.is_none() && https.is_none() {
        return ResolvedProxyConfig::default();
    }

    let mut exceptions: Vec<String> = overrides
        .split(';')
        .map(str::trim)
        .filter(|s| !s.is_empty() && !s.eq_ignore_ascii_case("<local>"))
        .map(str::to_string)
        .collect();
    if exceptions.is_empty() {
        exceptions.push("localhost".to_string());
    }
    ResolvedProxyConfig {
        http,
        https,
        system_no_proxy: exceptions,
    }
}

#[cfg(all(not(test), target_os = "macos"))]
fn read_os_system_proxy() -> Option<ResolvedProxyConfig> {
    let output = std::process::Command::new("/usr/sbin/scutil")
        .arg("--proxy")
        .stdin(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .output()
        .ok()?;
    if !output.status.success() {
        return None;
    }
    let text = String::from_utf8_lossy(&output.stdout);
    let parsed = parse_macos_scutil_proxy(&text);
    (parsed.http.is_some() || parsed.https.is_some()).then_some(parsed)
}

#[cfg(all(not(test), target_os = "windows"))]
fn read_os_system_proxy() -> Option<ResolvedProxyConfig> {
    let output = std::process::Command::new("reg")
        .args([
            "query",
            r"HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings",
        ])
        .stdin(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .output()
        .ok()?;
    if !output.status.success() {
        return None;
    }
    let text = String::from_utf8_lossy(&output.stdout);
    let parsed = parse_windows_registry_proxy(&text);
    (parsed.http.is_some() || parsed.https.is_some()).then_some(parsed)
}

#[cfg(all(not(test), not(any(target_os = "macos", target_os = "windows"))))]
fn read_os_system_proxy() -> Option<ResolvedProxyConfig> {
    None
}

fn first_non_empty_env(keys: &[&str]) -> Option<String> {
    keys.iter().find_map(|key| {
        env::var(key)
            .ok()
            .map(|value| value.trim().to_string())
            .filter(|value| !value.is_empty())
    })
}

/// Normalize base URL by stripping trailing /v1
pub(crate) fn normalize_base_url(base_url: &str) -> String {
    base_url
        .trim_end_matches('/')
        .trim_end_matches("/v1")
        .trim_end_matches('/')
        .to_string()
}

fn base_has_versioned_api_root(base: &str) -> bool {
    base.contains("/api/")
        || base.ends_with("/v4")
        || base.ends_with("/v3")
        || base.ends_with("/v2")
}

/// Join a normalized provider `base_url` with a chat-completions path.
///
/// Avoids duplicated path segments when the user supplies a base URL that
/// already includes a provider API root (for example Zhipu Coding Plan
/// `https://open.bigmodel.cn/api/coding/paas/v4`).
pub(crate) fn join_chat_completions_url(base_url: &str, chat_path: &str) -> String {
    let base = base_url.trim_end_matches('/');
    if chat_path.is_empty() {
        return base.to_string();
    }
    let mut path = if chat_path.starts_with('/') {
        chat_path.to_string()
    } else {
        format!("/{chat_path}")
    };

    if base.ends_with("/chat/completions") {
        return base.to_string();
    }

    // OpenAI-compatible default path is `/v1/chat/completions`. When the base
    // already ends at a versioned API root (…/paas/v4, …/api/…), append only
    // `/chat/completions` so Coding Plan URLs are not turned into …/v4/v1/….
    if path.starts_with("/v1/") && base_has_versioned_api_root(base) {
        path = path.replacen("/v1", "", 1);
    }

    // Built-in Zhipu uses `/api/paas/v4/chat/completions` against the host-only
    // default base. If the user overrides base_url to a Coding Plan root that
    // already contains `/paas/v4`, keep only the suffix after that marker.
    const PAAS_V4: &str = "/paas/v4";
    if base.contains(PAAS_V4) {
        if let Some(idx) = path.find(PAAS_V4) {
            let suffix = &path[idx + PAAS_V4.len()..];
            return format!("{base}{suffix}");
        }
    }

    format!("{base}{path}")
}

#[cfg(test)]
mod duplex_tests;

#[cfg(test)]
mod invocation_tests;

#[cfg(test)]
mod transport_error_tests;

#[cfg(test)]
mod redirect_tests;

#[cfg(test)]
mod response_lifecycle_tests;

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::{Mutex, OnceLock};
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    #[test]
    fn retryable_http_failure_requires_a_typed_transport_error() {
        let prose = anyhow::anyhow!(
            "Human-readable text says timeout, connection reset, and TLS handshake."
        );
        assert!(!is_retryable_http_failure(&prose));

        let transport = anyhow::Error::new(HttpClientError::transport(
            "stream request",
            "opaque diagnostic",
        ));
        assert!(is_retryable_http_failure(&transport));

        let cancelled = anyhow::Error::new(HttpClientError::cancelled("stream request"));
        assert!(!is_retryable_http_failure(&cancelled));
    }

    #[tokio::test]
    async fn connection_refused_is_not_retryable() {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").expect("bind");
        let port = listener.local_addr().expect("port").port();
        drop(listener);
        let client = {
            let _guard = proxy_env_lock().lock().expect("proxy env lock");
            clear_proxy_env();
            ReqwestHttpClient::new()
        };
        let error = match client
            .post(
                &format!("http://127.0.0.1:{port}/v1/chat/completions"),
                Vec::new(),
                &serde_json::json!({"model": "x"}),
                CancellationToken::new(),
            )
            .await
        {
            Ok(_) => panic!("closed port must fail"),
            Err(error) => error,
        };
        let message = error.to_string();
        let lower = message.to_ascii_lowercase();
        assert!(
            lower.contains("connection refused") || lower.contains("tcp connect error"),
            "{message}"
        );
        assert!(
            !is_retryable_http_failure(&error),
            "a refused connection must not be retried: {message}"
        );
    }

    #[test]
    fn hard_connect_failures_are_not_retryable() {
        let reset = anyhow::Error::new(HttpClientError::transport(
            "API request",
            "error sending request for url (https://api.deepseek.com/v1/chat/completions): connection reset",
        ));
        assert!(!is_retryable_http_failure(&reset));
        assert!(is_hard_connect_failure(
            "error sending request … connection reset by peer"
        ));

        let refused = anyhow::Error::new(HttpClientError::transport(
            "API request",
            "tcp connect error: Connection refused (os error 61)",
        ));
        assert!(!is_retryable_http_failure(&refused));

        let timeout = anyhow::Error::new(HttpClientError::transport(
            "API request",
            "timed out: operation timed out",
        ));
        assert!(is_retryable_http_failure(&timeout));

        let closed = anyhow::Error::new(HttpClientError::transport(
            "HTTP streaming request",
            "connection closed before message completed",
        ));
        assert!(is_retryable_http_failure(&closed));
    }

    #[test]
    fn windows_connect_timeout_is_not_retried_as_unavailable() {
        let message = "timed out: error sending request for url (http://gateway.example/v1/chat/completions): client error (Connect): tcp connect error: 由于连接方在一段时间后没有正确答复或连接的主机没有反应，连接尝试失败。 (os error 10060)";
        let error = anyhow::Error::new(HttpClientError::transport(
            "HTTP streaming request",
            message,
        ));
        assert!(is_hard_connect_failure(message));
        assert!(
            !is_retryable_http_failure(&error),
            "a connect timeout must fail on the first attempt: {message}"
        );
    }

    pub(super) fn proxy_env_lock() -> &'static Mutex<()> {
        static LOCK: OnceLock<Mutex<()>> = OnceLock::new();
        LOCK.get_or_init(|| Mutex::new(()))
    }

    pub(super) fn clear_proxy_env() {
        for key in [
            "http_proxy",
            "HTTP_PROXY",
            "https_proxy",
            "HTTPS_PROXY",
            "all_proxy",
            "ALL_PROXY",
            "no_proxy",
            "NO_PROXY",
        ] {
            unsafe { env::remove_var(key) };
        }
    }

    #[test]
    fn test_normalize_base_url() {
        assert_eq!(
            normalize_base_url("https://api.example.com"),
            "https://api.example.com"
        );
        assert_eq!(
            normalize_base_url("https://api.example.com/"),
            "https://api.example.com"
        );
        assert_eq!(
            normalize_base_url("https://api.example.com/v1"),
            "https://api.example.com"
        );
        assert_eq!(
            normalize_base_url("https://api.example.com/v1/"),
            "https://api.example.com"
        );
    }

    #[test]
    fn test_normalize_base_url_edge_cases() {
        assert_eq!(
            normalize_base_url("http://localhost:8080/v1"),
            "http://localhost:8080"
        );
        assert_eq!(
            normalize_base_url("http://localhost:8080"),
            "http://localhost:8080"
        );
        assert_eq!(
            normalize_base_url("https://api.example.com/v1/"),
            "https://api.example.com"
        );
    }

    #[test]
    fn test_normalize_base_url_multiple_trailing_slashes() {
        assert_eq!(
            normalize_base_url("https://api.example.com//"),
            "https://api.example.com"
        );
    }

    #[test]
    fn test_normalize_base_url_with_port() {
        assert_eq!(
            normalize_base_url("http://localhost:11434/v1/"),
            "http://localhost:11434"
        );
    }

    #[test]
    fn test_normalize_base_url_already_normalized() {
        assert_eq!(
            normalize_base_url("https://api.openai.com"),
            "https://api.openai.com"
        );
    }

    #[test]
    fn test_normalize_base_url_empty_string() {
        assert_eq!(normalize_base_url(""), "");
    }

    #[test]
    fn join_chat_completions_url_openai_default() {
        assert_eq!(
            join_chat_completions_url("https://api.openai.com", "/v1/chat/completions"),
            "https://api.openai.com/v1/chat/completions"
        );
    }

    #[test]
    fn join_chat_completions_url_zhipu_default() {
        assert_eq!(
            join_chat_completions_url("https://open.bigmodel.cn", "/api/paas/v4/chat/completions"),
            "https://open.bigmodel.cn/api/paas/v4/chat/completions"
        );
    }

    #[test]
    fn join_chat_completions_url_coding_plan_openai_compatible() {
        // Issue #136: custom OpenAI-compatible provider with Coding Plan base.
        assert_eq!(
            join_chat_completions_url(
                "https://open.bigmodel.cn/api/coding/paas/v4",
                "/v1/chat/completions"
            ),
            "https://open.bigmodel.cn/api/coding/paas/v4/chat/completions"
        );
    }

    #[test]
    fn join_chat_completions_url_coding_plan_builtin_zhipu() {
        // Issue #136: built-in zhipu with Coding Plan base_url override.
        assert_eq!(
            join_chat_completions_url(
                "https://open.bigmodel.cn/api/coding/paas/v4",
                "/api/paas/v4/chat/completions"
            ),
            "https://open.bigmodel.cn/api/coding/paas/v4/chat/completions"
        );
    }

    #[test]
    fn join_chat_completions_url_full_endpoint_as_base() {
        assert_eq!(
            join_chat_completions_url(
                "https://open.bigmodel.cn/api/coding/paas/v4/chat/completions",
                "/v1/chat/completions"
            ),
            "https://open.bigmodel.cn/api/coding/paas/v4/chat/completions"
        );
    }

    #[test]
    fn test_default_http_client_creation() {
        let _client = default_http_client();
    }

    #[tokio::test]
    async fn test_reqwest_http_client_timeout_applies_to_api_call() {
        let mut last_refused = None;
        for _ in 0..3 {
            let (elapsed, err) = post_to_slow_local_server().await;
            assert!(
                elapsed < Duration::from_secs(1),
                "API timeout should fail quickly, elapsed={elapsed:?}"
            );

            let msg = format!("{err:?}").to_ascii_lowercase();
            if msg.contains("connection refused") {
                last_refused = Some(err);
                continue;
            }

            assert!(
                msg.contains("timed out") || msg.contains("timeout"),
                "expected timeout error, got: {err:?}"
            );
            return;
        }

        panic!(
            "local timeout server was not reachable after retries; last error: {:?}",
            last_refused.expect("at least one connection-refused error")
        );
    }

    async fn post_to_slow_local_server() -> (Duration, anyhow::Error) {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();

        let server = tokio::spawn(async move {
            let (mut stream, _) = listener.accept().await.unwrap();
            let mut buf = [0_u8; 1024];
            let _ = stream.read(&mut buf).await;
            tokio::time::sleep(Duration::from_millis(250)).await;
            let _ = stream
                .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok")
                .await;
        });

        // A localhost timeout must exercise reqwest's request deadline, not a
        // developer/CI HTTP proxy. Build the client while holding the same
        // environment lock as the proxy configuration tests, then release the
        // lock before awaiting the network operation.
        let client = {
            let _guard = proxy_env_lock().lock().unwrap();
            clear_proxy_env();
            ReqwestHttpClient::with_timeout(Duration::from_millis(50)).unwrap()
        };
        let started = std::time::Instant::now();
        let err = match client
            .post(
                &format!("http://{addr}/v1/chat/completions"),
                Vec::new(),
                &serde_json::json!({"model": "test"}),
                CancellationToken::new(),
            )
            .await
        {
            Ok(_) => panic!("expected API timeout error"),
            Err(err) => err,
        };

        server.abort();
        (started.elapsed(), err)
    }

    #[test]
    #[cfg(not(windows))]
    fn test_explicit_proxy_config_from_env_prefers_lowercase_vars() {
        let _guard = proxy_env_lock().lock().unwrap();
        clear_proxy_env();
        unsafe {
            env::set_var("http_proxy", "http://lower-http:3128");
            env::set_var("HTTP_PROXY", "http://upper-http:3128");
            env::set_var("https_proxy", "http://lower-https:3128");
            env::set_var("HTTPS_PROXY", "http://upper-https:3128");
        }

        let proxy_config = explicit_proxy_config_from_env();

        assert_eq!(
            proxy_config,
            ExplicitProxyConfig {
                http: Some("http://lower-http:3128".to_string()),
                https: Some("http://lower-https:3128".to_string()),
            }
        );
        clear_proxy_env();
    }

    #[test]
    fn test_explicit_proxy_config_from_env_falls_back_to_http_for_https() {
        let _guard = proxy_env_lock().lock().unwrap();
        clear_proxy_env();
        unsafe {
            env::set_var("HTTP_PROXY", "http://proxy.example:3128");
        }

        let proxy_config = explicit_proxy_config_from_env();

        assert_eq!(
            proxy_config,
            ExplicitProxyConfig {
                http: Some("http://proxy.example:3128".to_string()),
                https: Some("http://proxy.example:3128".to_string()),
            }
        );
        clear_proxy_env();
    }

    #[test]
    fn test_build_reqwest_client_accepts_proxy_env_urls() {
        let _guard = proxy_env_lock().lock().unwrap();
        clear_proxy_env();
        unsafe {
            env::set_var("http_proxy", "http://127.0.0.1:3128");
            env::set_var("https_proxy", "http://127.0.0.1:3128");
        }

        let client = build_reqwest_client(None, None);
        assert!(client.is_ok());
        clear_proxy_env();
    }

    #[test]
    fn test_explicit_proxy_config_from_env_falls_back_to_all_proxy() {
        let _guard = proxy_env_lock().lock().unwrap();
        clear_proxy_env();
        unsafe {
            env::set_var("ALL_PROXY", "socks5h://127.0.0.1:7890");
        }

        let proxy_config = explicit_proxy_config_from_env();
        assert_eq!(
            proxy_config,
            ExplicitProxyConfig {
                http: Some("socks5h://127.0.0.1:7890".to_string()),
                https: Some("socks5h://127.0.0.1:7890".to_string()),
            }
        );
        let client = build_reqwest_client(None, None);
        assert!(client.is_ok(), "socks5h ALL_PROXY must build cleanly");

        unsafe {
            env::set_var("all_proxy", "http://127.0.0.1:7891");
        }
        assert_eq!(
            explicit_proxy_config_from_env(),
            ExplicitProxyConfig {
                http: Some("http://127.0.0.1:7891".to_string()),
                https: Some("http://127.0.0.1:7891".to_string()),
            }
        );

        unsafe {
            env::set_var("HTTPS_PROXY", "http://127.0.0.1:8080");
        }
        assert_eq!(
            explicit_proxy_config_from_env(),
            ExplicitProxyConfig {
                http: Some("http://127.0.0.1:7891".to_string()),
                https: Some("http://127.0.0.1:8080".to_string()),
            }
        );
        clear_proxy_env();
    }

    #[test]
    fn transient_connection_reset_budget_is_bounded_and_excludes_permanent_connect_errors() {
        let reset = anyhow::Error::new(HttpClientError::transport(
            "HTTP streaming request",
            "error sending request : client error (Connect): Connection reset by peer (os error 54): connection reset",
        ));
        let refused = anyhow::Error::new(HttpClientError::transport(
            "HTTP streaming request",
            "tcp connect error: Connection refused (os error 61): connection refused",
        ));
        let prose = anyhow::anyhow!("connection reset in prose");
        let cancelled = anyhow::Error::new(HttpClientError::cancelled("HTTP streaming request"));

        assert!(is_transient_connection_reset(&reset));
        assert!(!is_transient_connection_reset(&refused));
        assert!(!is_transient_connection_reset(&prose));
        assert!(!is_transient_connection_reset(&cancelled));

        let disabled = crate::retry::RetryConfig::disabled();
        let budget_disabled = TransientResetBudget::new();
        assert!(budget_disabled.try_retry_delay(&reset, &disabled).is_none());

        let config = crate::retry::RetryConfig::default();
        let budget = TransientResetBudget::new();
        assert!(budget.try_retry_delay(&refused, &config).is_none());
        for _ in 0..TransientResetBudget::MAX_RETRIES {
            let delay = budget
                .try_retry_delay(&reset, &config)
                .expect("reset within bounded budget must return a capped delay");
            assert!(delay <= TransientResetBudget::MAX_DELAY, "delay={delay:?}");
        }
        assert!(
            budget.try_retry_delay(&reset, &config).is_none(),
            "reset budget must stop after MAX_RETRIES instead of spinning"
        );
    }

    #[test]
    fn macos_scutil_proxy_parser_handles_http_https_socks_and_exceptions() {
        let disabled =
            "<dictionary> {\n  HTTPEnable : 0\n  HTTPSEnable : 0\n  SOCKSEnable : 0\n}\n";
        assert_eq!(
            parse_macos_scutil_proxy(disabled),
            ResolvedProxyConfig::default()
        );

        let clash = "<dictionary> {\n  ExceptionsList : <array> {\n    0 : 127.0.0.1\n    1 : *.local\n  }\n  HTTPEnable : 1\n  HTTPPort : 7890\n  HTTPProxy : 127.0.0.1\n  HTTPSEnable : 1\n  HTTPSPort : 7890\n  HTTPSProxy : 127.0.0.1\n  SOCKSEnable : 1\n  SOCKSPort : 7891\n  SOCKSProxy : 127.0.0.1\n}\n";
        let parsed = parse_macos_scutil_proxy(clash);
        assert_eq!(parsed.http.as_deref(), Some("http://127.0.0.1:7890"));
        assert_eq!(parsed.https.as_deref(), Some("http://127.0.0.1:7890"));
        assert_eq!(parsed.system_no_proxy, vec!["127.0.0.1", "*.local"]);
        assert!(build_no_proxy(&parsed.system_no_proxy).is_some());

        let socks_only = "<dictionary> {\n  HTTPEnable : 0\n  HTTPSEnable : 0\n  SOCKSEnable : 1\n  SOCKSPort : 1080\n  SOCKSProxy : ::1\n}\n";
        let socks = parse_macos_scutil_proxy(socks_only);
        assert_eq!(socks.http.as_deref(), Some("socks5h://[::1]:1080"));
        assert_eq!(socks.https.as_deref(), Some("socks5h://[::1]:1080"));
    }

    #[test]
    fn windows_registry_proxy_parser_handles_single_per_scheme_and_disabled() {
        let disabled =
            "    ProxyEnable    REG_DWORD    0x0\n    ProxyServer    REG_SZ    127.0.0.1:7890\n";
        assert_eq!(
            parse_windows_registry_proxy(disabled),
            ResolvedProxyConfig::default()
        );

        let single = "    ProxyEnable    REG_DWORD    0x1\n    ProxyServer    REG_SZ    127.0.0.1:7890\n    ProxyOverride    REG_SZ    localhost;*.corp.local;<local>\n";
        let parsed = parse_windows_registry_proxy(single);
        assert_eq!(parsed.http.as_deref(), Some("http://127.0.0.1:7890"));
        assert_eq!(parsed.https.as_deref(), Some("http://127.0.0.1:7890"));
        assert_eq!(parsed.system_no_proxy, vec!["localhost", "*.corp.local"]);

        let per_scheme = "    ProxyEnable    REG_DWORD    0x1\n    ProxyServer    REG_SZ    http=127.0.0.1:8080;https=127.0.0.1:8443;socks=127.0.0.1:1080\n";
        let split = parse_windows_registry_proxy(per_scheme);
        assert_eq!(split.http.as_deref(), Some("http://127.0.0.1:8080"));
        assert_eq!(split.https.as_deref(), Some("http://127.0.0.1:8443"));

        let _guard = proxy_env_lock().lock().unwrap();
        unsafe { env::set_var("ASTER_DISABLE_SYSTEM_PROXY", "1") };
        assert!(system_proxy_disabled_by_env());
        unsafe { env::remove_var("ASTER_DISABLE_SYSTEM_PROXY") };
        assert!(!system_proxy_disabled_by_env());
    }

    #[test]
    fn test_build_reqwest_client_accepts_no_proxy_with_proxies() {
        let _guard = proxy_env_lock().lock().unwrap();
        clear_proxy_env();
        unsafe {
            env::set_var("HTTP_PROXY", "http://proxy.example:3128");
            env::set_var("HTTPS_PROXY", "http://proxy.example:3128");
            env::set_var("NO_PROXY", "playwright-mcp,localhost,127.0.0.1");
        }

        assert!(
            reqwest::NoProxy::from_env().is_some(),
            "NO_PROXY must parse into a reqwest exclusion list"
        );
        let client = build_reqwest_client(None, None);
        assert!(
            client.is_ok(),
            "client must build when proxies and NO_PROXY are both set"
        );
        clear_proxy_env();
    }

    #[test]
    #[cfg(not(windows))]
    fn test_no_proxy_from_env_prefers_lowercase_var() {
        let _guard = proxy_env_lock().lock().unwrap();
        clear_proxy_env();
        unsafe {
            env::set_var("no_proxy", "lower.example");
            env::set_var("NO_PROXY", "upper.example");
        }

        // reqwest reads lowercase first; ensure the env we clear/set matches
        // what build_reqwest_client will attach via NoProxy::from_env().
        assert!(reqwest::NoProxy::from_env().is_some());
        clear_proxy_env();
    }
    #[allow(clippy::await_holding_lock)] // serialized critical section; blocking is the point
    #[tokio::test]
    #[cfg(not(windows))]
    async fn test_post_streaming_surfaces_stalled_stream_as_timeout_error() {
        let _guard = proxy_env_lock().lock().unwrap();
        clear_proxy_env();
        unsafe {
            env::set_var("ASTER_LLM_STREAM_IDLE_TIMEOUT_MS", "150");
        }

        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let server = tokio::spawn(async move {
            let (mut stream, _) = listener.accept().await.unwrap();
            let mut buf = [0_u8; 1024];
            let _ = stream.read(&mut buf).await;
            // Deliver one chunk, then go silent without finishing the
            // chunked response and without closing the connection — the
            // stalled-proxy shape that previously hung callers forever.
            let _ = stream
                .write_all(b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n")
                .await;
            tokio::time::sleep(Duration::from_secs(5)).await;
        });

        let client = ReqwestHttpClient::new();
        let response = client
            .post_streaming(
                &format!("http://{addr}/v1/messages"),
                Vec::new(),
                &serde_json::json!({"model": "test"}),
                CancellationToken::new(),
            )
            .await
            .unwrap();
        assert_eq!(response.status, 200);

        let mut stream = response.byte_stream;
        let first = tokio::time::timeout(Duration::from_secs(2), stream.next())
            .await
            .unwrap()
            .expect("first chunk must arrive before the stall")
            .expect("first chunk must not be an error");
        assert_eq!(&first[..], &b"hello"[..]);

        let second = tokio::time::timeout(Duration::from_secs(2), stream.next())
            .await
            .unwrap()
            .expect("the idle timeout must yield a terminal item");
        let error = second.expect_err("a stalled stream must surface as an error");
        let message = format!("{error:#}");
        assert!(
            message.contains("timed out"),
            "idle timeout must render as a retryable timeout, got: {message}"
        );
        assert!(message.contains("150ms"), "got: {message}");

        server.abort();
        unsafe {
            env::remove_var("ASTER_LLM_STREAM_IDLE_TIMEOUT_MS");
        }
    }

    /// A provider that accepts the connection but never returns response
    /// headers must fail retryable within the headers deadline — the shape
    /// that previously parked the model call until the user cancelled.
    #[allow(clippy::await_holding_lock)] // serialized critical section; blocking is the point
    #[tokio::test]
    #[cfg(not(windows))]
    async fn test_post_streaming_surfaces_silent_headers_as_timeout_error() {
        let _guard = proxy_env_lock().lock().unwrap();
        clear_proxy_env();
        unsafe {
            env::set_var("ASTER_LLM_STREAM_HEADERS_TIMEOUT_MS", "150");
        }

        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let server = tokio::spawn(async move {
            let (mut stream, _) = listener.accept().await.unwrap();
            // Read the request, then hold the connection open without ever
            // sending response headers — the silent-proxy shape.
            let mut buf = [0_u8; 1024];
            let _ = stream.read(&mut buf).await;
            tokio::time::sleep(Duration::from_secs(5)).await;
        });

        let client = ReqwestHttpClient::new();
        let error = match client
            .post_streaming(
                &format!("http://{addr}/v1/messages"),
                Vec::new(),
                &serde_json::json!({"model": "test"}),
                CancellationToken::new(),
            )
            .await
        {
            Ok(_) => panic!("a silent proxy must fail within the headers deadline"),
            Err(error) => error,
        };
        let message = format!("{error:#}");
        assert!(
            message.contains("timed out") && message.contains("150ms"),
            "headers timeout must render as a retryable timeout, got: {message}"
        );

        server.abort();
        unsafe {
            env::remove_var("ASTER_LLM_STREAM_HEADERS_TIMEOUT_MS");
        }
    }

    /// A non-streaming request budget must not cancel a streaming body that
    /// keeps sending bytes past that budget. Silence is a separate bound.
    #[allow(clippy::await_holding_lock)]
    #[tokio::test]
    #[cfg(not(windows))]
    async fn streaming_body_survives_a_short_non_streaming_request_timeout() {
        let _guard = proxy_env_lock().lock().unwrap();
        clear_proxy_env();

        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let server = tokio::spawn(async move {
            let (mut stream, _) = listener.accept().await.unwrap();
            let mut buf = [0_u8; 2048];
            let _ = stream.read(&mut buf).await;
            let _ = stream
                .write_all(b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n")
                .await;
            tokio::time::sleep(Duration::from_millis(200)).await;
            let _ = stream.write_all(b"5\r\nworld\r\n0\r\n\r\n").await;
        });

        let client = ReqwestHttpClient::with_timeout(Duration::from_millis(80)).unwrap();
        let response = client
            .post_streaming(
                &format!("http://{addr}/v1/chat/completions"),
                Vec::new(),
                &serde_json::json!({"model": "test"}),
                CancellationToken::new(),
            )
            .await
            .unwrap();
        assert_eq!(response.status, 200);

        let mut stream = response.byte_stream;
        let mut body = Vec::new();
        while let Some(chunk) = tokio::time::timeout(Duration::from_secs(2), stream.next())
            .await
            .expect("a live stream must not inherit the non-streaming deadline")
            .transpose()
            .expect("chunks stay readable past the non-streaming budget")
        {
            body.extend_from_slice(&chunk);
        }
        let text = String::from_utf8(body).unwrap();
        assert!(text.contains("hello"), "{text}");
        assert!(text.contains("world"), "{text}");
        server.abort();
    }

    /// When a managed `ReqwestHttpClient` encounters a transport error, it
    /// rebuilds its underlying reqwest client off the async executor so the
    /// next attempt drops poisoned pools and picks up runtime proxy changes.
    #[allow(clippy::await_holding_lock)]
    #[tokio::test]
    async fn test_transport_failure_refreshes_client_and_picks_up_runtime_proxy_change() {
        let _guard = proxy_env_lock().lock().unwrap();
        clear_proxy_env();

        // Start client with NO proxy configured.
        let client = ReqwestHttpClient::new();

        // Bind a loopback listener that acts as an HTTP proxy answering 200 OK
        // for any proxied HTTP request.
        let proxy_listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let proxy_addr = proxy_listener.local_addr().unwrap();
        let proxy_hits = std::sync::Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let proxy_hits_bg = std::sync::Arc::clone(&proxy_hits);
        let proxy_server = tokio::spawn(async move {
            while let Ok((mut stream, _)) = proxy_listener.accept().await {
                proxy_hits_bg.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                let mut buf = [0_u8; 2048];
                let _ = stream.read(&mut buf).await;
                let body = r#"{"ok":true}"#;
                let resp = format!(
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                    body.len(),
                    body
                );
                let _ = stream.write_all(resp.as_bytes()).await;
                let _ = stream.shutdown().await;
            }
        });

        // Switch proxy configuration at runtime AFTER the client was constructed.
        unsafe {
            env::set_var("HTTP_PROXY", format!("http://{proxy_addr}"));
        }

        // Trigger a transport error against an immediately closed port so
        // `refresh_transport_after_failure()` runs and picks up the new proxy.
        let closed = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let closed_port = closed.local_addr().unwrap().port();
        drop(closed);
        let first_err = client
            .post(
                &format!("http://127.0.0.1:{closed_port}/v1/chat/completions"),
                Vec::new(),
                &serde_json::json!({"model": "test"}),
                CancellationToken::new(),
            )
            .await
            .err()
            .expect("first request before refresh must fail on closed port");
        assert!(first_err.downcast_ref::<HttpClientError>().is_some());

        // The very next request on the SAME ReqwestHttpClient must now route
        // through the hot-reloaded HTTP proxy and succeed.
        let second = client
            .post(
                "http://runtime-proxy-target.invalid/v1/chat/completions",
                Vec::new(),
                &serde_json::json!({"model": "test"}),
                CancellationToken::new(),
            )
            .await
            .expect("second request must use hot-reloaded proxy after transport refresh");
        assert_eq!(second.status, 200);
        assert_eq!(second.body, r#"{"ok":true}"#);
        assert!(
            proxy_hits.load(std::sync::atomic::Ordering::SeqCst) >= 1,
            "hot-reloaded proxy must have served the request"
        );

        proxy_server.abort();
        clear_proxy_env();
    }
}
