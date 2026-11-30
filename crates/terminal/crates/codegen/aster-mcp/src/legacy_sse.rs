//! Legacy MCP HTTP+SSE transport: a long-lived GET receives JSON-RPC messages,
//! while the server's `endpoint` event selects the URL for client POSTs.

use std::future::Future;
use std::time::Duration;

use futures::StreamExt;
use rmcp::model::ServerJsonRpcMessage;
use rmcp::service::{RoleClient, RxJsonRpcMessage, TxJsonRpcMessage};
use rmcp::transport::Transport;
use sse_stream::{Sse, SseStream};
use tokio::sync::{mpsc, watch};
use tokio_util::sync::CancellationToken;

const MAX_SSE_EVENT_BYTES: usize = 8 * 1024 * 1024;
const INCOMING_CAPACITY: usize = 128;
const INITIAL_RECONNECT_DELAY: Duration = Duration::from_millis(500);
const MAX_RECONNECT_DELAY: Duration = Duration::from_secs(30);

#[derive(Debug, thiserror::Error)]
pub(crate) enum LegacySseError {
    #[error("invalid MCP SSE URL: {0}")]
    InvalidUrl(#[from] url::ParseError),
    #[error("MCP SSE URL must use HTTP or HTTPS")]
    InvalidScheme,
    #[error("MCP SSE HTTP request failed: {0}")]
    Http(#[source] reqwest::Error),
    #[error("MCP SSE stream failed: {0}")]
    Stream(#[from] sse_stream::Error),
    #[error("invalid MCP SSE JSON-RPC message: {0}")]
    Json(#[from] serde_json::Error),
    #[error("MCP SSE endpoint did not return an event stream")]
    NotEventStream,
    #[error("MCP SSE endpoint event did not contain a message endpoint")]
    MissingEndpoint,
    #[error("MCP message endpoint must have the SSE endpoint's origin")]
    CrossOriginEndpoint,
    #[error("MCP SSE transport closed")]
    Closed,
    #[error("MCP SSE request timed out after {}s", .0.as_secs())]
    Timeout(Duration),
    #[error("{0}")]
    Reader(String),
}

fn http_error(error: reqwest::Error) -> LegacySseError {
    LegacySseError::Http(error.without_url())
}

#[derive(Clone, Debug)]
enum EndpointState {
    Connecting,
    Ready(reqwest::Url),
    Failed(String),
}

/// One owned SSE reader and concurrent, correlated rmcp POSTs. Closing or
/// dropping the transport cancels the reader and all in-flight sends.
pub(crate) struct LegacySseTransport {
    client: reqwest::Client,
    endpoint: watch::Receiver<EndpointState>,
    incoming: mpsc::Receiver<RxJsonRpcMessage<RoleClient>>,
    request_timeout: Duration,
    closed: CancellationToken,
    reader: tokio::task::JoinHandle<()>,
}

impl LegacySseTransport {
    pub(crate) fn new(
        client: reqwest::Client,
        url: &str,
        request_timeout: Duration,
    ) -> Result<Self, LegacySseError> {
        let url = reqwest::Url::parse(url)?;
        if !matches!(url.scheme(), "http" | "https") || url.host_str().is_none() {
            return Err(LegacySseError::InvalidScheme);
        }
        let (endpoint_tx, endpoint) = watch::channel(EndpointState::Connecting);
        let (incoming_tx, incoming) = mpsc::channel(INCOMING_CAPACITY);
        let closed = CancellationToken::new();
        let reader = tokio::spawn(run_reader(
            client.clone(),
            url,
            endpoint_tx,
            incoming_tx,
            closed.clone(),
        ));
        Ok(Self {
            client,
            endpoint,
            incoming,
            request_timeout,
            closed,
            reader,
        })
    }

    async fn post(
        client: reqwest::Client,
        mut endpoint: watch::Receiver<EndpointState>,
        item: TxJsonRpcMessage<RoleClient>,
    ) -> Result<(), LegacySseError> {
        let endpoint = endpoint
            .wait_for(|state| !matches!(state, EndpointState::Connecting))
            .await
            .map_err(|_| LegacySseError::Closed)?
            .clone();
        let endpoint = match endpoint {
            EndpointState::Ready(endpoint) => endpoint,
            EndpointState::Failed(error) => return Err(LegacySseError::Reader(error)),
            EndpointState::Connecting => return Err(LegacySseError::Closed),
        };
        client
            .post(endpoint)
            .json(&item)
            .send()
            .await
            .map_err(http_error)?
            .error_for_status()
            .map_err(http_error)?;
        Ok(())
    }
}

impl Transport<RoleClient> for LegacySseTransport {
    type Error = LegacySseError;

    fn send(
        &mut self,
        item: TxJsonRpcMessage<RoleClient>,
    ) -> impl Future<Output = Result<(), Self::Error>> + Send + 'static {
        let client = self.client.clone();
        let endpoint = self.endpoint.clone();
        let closed = self.closed.clone();
        let timeout = self.request_timeout;
        async move {
            tokio::select! {
                _ = closed.cancelled() => Err(LegacySseError::Closed),
                result = tokio::time::timeout(timeout, Self::post(client, endpoint, item)) => {
                    result.map_err(|_| LegacySseError::Timeout(timeout))?
                }
            }
        }
    }

    async fn receive(&mut self) -> Option<RxJsonRpcMessage<RoleClient>> {
        tokio::select! {
            _ = self.closed.cancelled() => None,
            message = self.incoming.recv() => message,
        }
    }

    fn close(&mut self) -> impl Future<Output = Result<(), Self::Error>> + Send {
        self.closed.cancel();
        self.reader.abort();
        std::future::ready(Ok(()))
    }
}

impl Drop for LegacySseTransport {
    fn drop(&mut self) {
        self.closed.cancel();
        self.reader.abort();
    }
}

async fn run_reader(
    client: reqwest::Client,
    url: reqwest::Url,
    endpoint: watch::Sender<EndpointState>,
    incoming: mpsc::Sender<RxJsonRpcMessage<RoleClient>>,
    closed: CancellationToken,
) {
    let mut connected = false;
    let mut reconnect_delay = INITIAL_RECONNECT_DELAY;
    loop {
        let result = tokio::select! {
            _ = closed.cancelled() => return,
            result = read_stream(&client, &url, &endpoint, &incoming) => result,
        };
        if matches!(&*endpoint.borrow(), EndpointState::Ready(_)) {
            connected = true;
            reconnect_delay = INITIAL_RECONNECT_DELAY;
        }
        if !connected {
            let error = result.err().unwrap_or(LegacySseError::MissingEndpoint);
            endpoint.send_replace(EndpointState::Failed(error.to_string()));
            return;
        }
        if let Err(error) = result {
            tracing::warn!(%error, "MCP SSE connection interrupted");
        }
        endpoint.send_replace(EndpointState::Connecting);
        tokio::select! {
            _ = closed.cancelled() => return,
            _ = tokio::time::sleep(reconnect_delay) => {}
        }
        reconnect_delay = (reconnect_delay * 2).min(MAX_RECONNECT_DELAY);
    }
}

async fn read_stream(
    client: &reqwest::Client,
    url: &reqwest::Url,
    endpoint: &watch::Sender<EndpointState>,
    incoming: &mpsc::Sender<RxJsonRpcMessage<RoleClient>>,
) -> Result<(), LegacySseError> {
    let response = client
        .get(url.clone())
        .header(reqwest::header::ACCEPT, "text/event-stream")
        .send()
        .await
        .map_err(http_error)?
        .error_for_status()
        .map_err(http_error)?;
    let content_type = response
        .headers()
        .get(reqwest::header::CONTENT_TYPE)
        .and_then(|value| value.to_str().ok())
        .unwrap_or("");
    if !content_type
        .split(';')
        .next()
        .is_some_and(|value| value.trim().eq_ignore_ascii_case("text/event-stream"))
    {
        return Err(LegacySseError::NotEventStream);
    }

    let mut limiter = SseEventSizeLimiter::new(MAX_SSE_EVENT_BYTES);
    let bytes = response.bytes_stream().map(move |chunk| {
        let chunk = chunk.map_err(|error| BoundedStreamError::Http(error.without_url()))?;
        limiter.observe(&chunk)?;
        Ok::<_, BoundedStreamError>(chunk)
    });
    let mut events = SseStream::from_bytes_stream(bytes);
    while let Some(event) = events.next().await {
        receive_event(event?, url, endpoint, incoming).await?;
    }
    Ok(())
}

async fn receive_event(
    event: Sse,
    url: &reqwest::Url,
    endpoint: &watch::Sender<EndpointState>,
    incoming: &mpsc::Sender<RxJsonRpcMessage<RoleClient>>,
) -> Result<(), LegacySseError> {
    match event.event.as_deref() {
        Some("endpoint") => {
            let data = event
                .data
                .as_deref()
                .filter(|data| !data.is_empty())
                .ok_or(LegacySseError::MissingEndpoint)?;
            let message_endpoint = url.join(data)?;
            if message_endpoint.origin() != url.origin() {
                return Err(LegacySseError::CrossOriginEndpoint);
            }
            endpoint.send_replace(EndpointState::Ready(message_endpoint));
        }
        None | Some("") | Some("message") => {
            if let Some(data) = event.data {
                let message: ServerJsonRpcMessage = serde_json::from_str(&data)?;
                incoming
                    .send(message)
                    .await
                    .map_err(|_| LegacySseError::Closed)?;
            }
        }
        _ => {}
    }
    Ok(())
}

#[derive(Debug, thiserror::Error)]
enum BoundedStreamError {
    #[error("MCP SSE HTTP request failed: {0}")]
    Http(#[source] reqwest::Error),
    #[error("MCP SSE event exceeds the size limit")]
    EventTooLarge,
}

#[derive(Debug)]
struct SseEventSizeLimiter {
    max_size: usize,
    retained_size: usize,
    line_size: usize,
    line_is_comment: bool,
    previous_was_cr: bool,
}

impl SseEventSizeLimiter {
    fn new(max_size: usize) -> Self {
        Self {
            max_size,
            retained_size: 0,
            line_size: 0,
            line_is_comment: false,
            previous_was_cr: false,
        }
    }

    fn observe(&mut self, chunk: &[u8]) -> Result<(), BoundedStreamError> {
        for &byte in chunk {
            if self.previous_was_cr {
                self.previous_was_cr = false;
                if byte == b'\n' {
                    continue;
                }
            }
            match byte {
                b'\r' => {
                    self.finish_line()?;
                    self.previous_was_cr = true;
                }
                b'\n' => self.finish_line()?,
                _ => {
                    if self.line_size == 0 {
                        self.line_is_comment = byte == b':';
                    }
                    self.line_size = self.line_size.saturating_add(1);
                    self.check_limit()?;
                }
            }
        }
        Ok(())
    }

    fn finish_line(&mut self) -> Result<(), BoundedStreamError> {
        if self.line_size == 0 {
            self.retained_size = 0;
        } else if !self.line_is_comment {
            self.retained_size = self
                .retained_size
                .saturating_add(self.line_size)
                .saturating_add(1);
        }
        self.line_size = 0;
        self.line_is_comment = false;
        self.check_limit()
    }

    fn check_limit(&self) -> Result<(), BoundedStreamError> {
        if self.retained_size.saturating_add(self.line_size) > self.max_size {
            Err(BoundedStreamError::EventTooLarge)
        } else {
            Ok(())
        }
    }
}

#[cfg(test)]
#[path = "legacy_sse_tests.rs"]
mod tests;
