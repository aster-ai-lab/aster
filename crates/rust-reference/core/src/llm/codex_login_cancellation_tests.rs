#![cfg(test)]

use super::tests::{codex_client, ScriptedCodexSse};
use super::*;
use std::time::Duration;

struct RefusedHttp(u16);

#[async_trait]
impl HttpClient for RefusedHttp {
    async fn post(
        &self,
        _: &str,
        _: Vec<(&str, &str)>,
        _: &Value,
        _: CancellationToken,
    ) -> Result<crate::llm::HttpResponse> {
        unreachable!("Codex must use the Responses stream")
    }

    async fn post_streaming(
        &self,
        url: &str,
        headers: Vec<(&str, &str)>,
        body: &Value,
        _: CancellationToken,
    ) -> Result<crate::llm::StreamingHttpResponse> {
        assert_eq!(url, "https://chatgpt.com/backend-api/codex/responses");
        assert!(headers.contains(&("chatgpt-account-id", "acct")));
        assert_eq!(body["stream"], true);
        assert_eq!(body["store"], false);
        Ok(crate::llm::StreamingHttpResponse {
            status: self.0,
            retry_after: None,
            byte_stream: Box::pin(futures::stream::empty()),
            error_body: "synthetic-secret private-account".into(),
        })
    }
}

#[tokio::test]
async fn codex_preserves_http_status_without_turning_rate_limits_into_terminal_errors() {
    for status in [401, 429, 503] {
        let error = codex_client(Arc::new(RefusedHttp(status)))
            .complete(&[Message::user("OK")], None, &[])
            .await
            .unwrap_err();
        if status == 401 {
            assert_eq!(
                error
                    .downcast_ref::<crate::llm::NonRetryableLlmError>()
                    .unwrap()
                    .status(),
                Some(401)
            );
        } else {
            assert_eq!(
                error.downcast_ref::<CodexHttpError>().unwrap().status(),
                status
            );
            assert!(error
                .downcast_ref::<crate::llm::NonRetryableLlmError>()
                .is_none());
        }
    }
}

#[tokio::test]
async fn dropping_complete_closes_the_pending_provider_stream() {
    let (tx, rx) = tokio::sync::mpsc::unbounded_channel();
    let parked = Arc::new(tokio::sync::Notify::new());
    let client = codex_client(Arc::new(ScriptedCodexSse {
        incoming: std::sync::Mutex::new(Some(rx)),
        parked: Arc::clone(&parked),
    }));
    let task =
        tokio::spawn(async move { client.complete(&[Message::user("OK")], None, &[]).await });
    tx.send(Some(bytes::Bytes::from_static(b"data: {}\n\n")))
        .unwrap();
    tokio::time::timeout(Duration::from_secs(1), parked.notified())
        .await
        .unwrap();
    task.abort();
    assert!(task.await.unwrap_err().is_cancelled());
    tokio::time::timeout(Duration::from_secs(1), tx.closed())
        .await
        .expect("a timed-out completion must release its live stream");
}

#[tokio::test]
async fn cancellation_closes_a_silent_codex_stream() {
    let (tx, rx) = tokio::sync::mpsc::unbounded_channel();
    let client = codex_client(Arc::new(ScriptedCodexSse {
        incoming: std::sync::Mutex::new(Some(rx)),
        parked: Arc::new(tokio::sync::Notify::new()),
    }));
    let cancel = CancellationToken::new();
    let mut events = client
        .complete_streaming(&[Message::user("OK")], None, &[], cancel.clone())
        .await
        .unwrap();
    cancel.cancel();
    tokio::time::timeout(Duration::from_secs(1), tx.closed())
        .await
        .expect("cancellation must drop the provider stream even without another chunk");
    assert!(events.recv().await.is_none());
}

#[tokio::test]
async fn generation_deadlines_and_session_forks_preserve_the_owned_http_transport() {
    let client = codex_client(Arc::new(RefusedHttp(401)));
    let forked = client.fork_for_session("child-session").unwrap();
    let scoped = forked
        .with_active_generation_timeout(Duration::from_secs(1))
        .unwrap_or(forked);
    let error = scoped
        .complete(&[Message::user("OK")], None, &[])
        .await
        .unwrap_err();
    assert_eq!(
        error
            .downcast_ref::<crate::llm::NonRetryableLlmError>()
            .unwrap()
            .status(),
        Some(401)
    );
}

#[tokio::test]
async fn responses_decoder_keeps_utf8_split_across_single_byte_transport_chunks() {
    let (tx, rx) = tokio::sync::mpsc::unbounded_channel();
    let client = codex_client(Arc::new(ScriptedCodexSse {
        incoming: std::sync::Mutex::new(Some(rx)),
        parked: Arc::new(tokio::sync::Notify::new()),
    }));
    let input = format!(
        "data: {}\r\n\r\ndata: {}\r\n\r\n",
        json!({"type":"response.output_text.delta","delta":"中文结果"}),
        json!({"type":"response.completed","response":{"id":"response-a","usage":{"input_tokens":1,"output_tokens":2,"total_tokens":3}}})
    );
    for byte in input.bytes() {
        tx.send(Some(bytes::Bytes::from(vec![byte]))).unwrap();
    }
    drop(tx);
    let result = client
        .complete(&[Message::user("synthetic prompt")], None, &[])
        .await
        .unwrap();
    assert_eq!(result.text(), "中文结果");
    assert_eq!(result.usage.total_tokens, 3);
}

#[test]
fn api_responses_keep_their_own_endpoint_parameters_and_leave_account_auth_fixed() {
    let mut config = crate::llm::LlmConfig::new("openai-responses", "model-a", "synthetic-api-key")
        .with_base_url("http://127.0.0.1:9000/v1");
    config.max_tokens = Some(24);
    config.temperature = Some(0.5);
    let client = CodexLoginClient::for_api(config, Default::default(), default_http_client());
    let body = client.build_body(&[Message::user("hello")], None, &[], true);
    assert_eq!(body["max_output_tokens"], 24);
    assert_eq!(body["temperature"], 0.5);
    assert!(body.get("messages").is_none());
    assert!(body.get("max_tokens").is_none());
    assert!(body["input"].is_array());
    assert_eq!(
        client.api.as_ref().unwrap().endpoint,
        "http://127.0.0.1:9000/v1/responses"
    );
    assert!(client.account_id.is_empty());
    assert!(codex_client(Arc::new(RefusedHttp(401))).api.is_none());
}

struct SequenceCodexHttp {
    outcomes:
        std::sync::Mutex<std::collections::VecDeque<Result<u16, crate::llm::HttpClientError>>>,
    calls: std::sync::Arc<std::sync::atomic::AtomicUsize>,
}

#[async_trait]
impl HttpClient for SequenceCodexHttp {
    async fn post(
        &self,
        _: &str,
        _: Vec<(&str, &str)>,
        _: &Value,
        _: CancellationToken,
    ) -> Result<crate::llm::HttpResponse> {
        unreachable!("Codex must use post_streaming")
    }

    async fn post_streaming(
        &self,
        _: &str,
        _: Vec<(&str, &str)>,
        _: &Value,
        _: CancellationToken,
    ) -> Result<crate::llm::StreamingHttpResponse> {
        self.calls.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        let next = self
            .outcomes
            .lock()
            .expect("outcomes lock")
            .pop_front()
            .expect("scripted outcome");
        match next {
            Ok(200) => {
                let wire = format!(
                    "data: {}\n\ndata: {}\n\n",
                    json!({"type":"response.output_text.delta","delta":"recovered"}),
                    json!({"type":"response.completed","response":{"id":"resp-ok","usage":{"input_tokens":1,"output_tokens":1,"total_tokens":2}}})
                );
                Ok(crate::llm::StreamingHttpResponse {
                    status: 200,
                    retry_after: None,
                    byte_stream: Box::pin(futures::stream::iter(vec![Ok(bytes::Bytes::from(
                        wire,
                    ))])),
                    error_body: String::new(),
                })
            }
            Ok(status) => Ok(crate::llm::StreamingHttpResponse {
                status,
                retry_after: None,
                byte_stream: Box::pin(futures::stream::empty()),
                error_body: format!("status {status}"),
            }),
            Err(error) => Err(anyhow::Error::new(error)),
        }
    }
}

fn fast_retry_config(max_retries: u32) -> crate::retry::RetryConfig {
    crate::retry::RetryConfig {
        max_retries,
        base_delay_ms: 1,
        max_delay_ms: 5,
        ..Default::default()
    }
}

#[tokio::test]
async fn codex_retries_transient_connection_reset_and_503_then_succeeds() {
    let calls = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let http = Arc::new(SequenceCodexHttp {
        outcomes: std::sync::Mutex::new(std::collections::VecDeque::from([
            Err(crate::llm::HttpClientError::transport(
                "HTTP streaming request",
                "error sending request : client error (Connect): Connection reset by peer (os error 54): connection reset",
            )),
            Err(crate::llm::HttpClientError::transport(
                "HTTP streaming request",
                "error sending request : client error (Connect): Connection reset by peer (os error 54): connection reset",
            )),
            Ok(503),
            Ok(200),
        ])),
        calls: Arc::clone(&calls),
    });
    let client = codex_client(http).with_retry_config(fast_retry_config(5));
    let forked = client.fork_for_session("child").expect("fork");
    let response = forked
        .complete(&[Message::user("go")], None, &[])
        .await
        .expect("transient resets and 503 must recover");
    assert_eq!(response.text(), "recovered");
    assert_eq!(calls.load(std::sync::atomic::Ordering::SeqCst), 4);
}

#[tokio::test]
async fn codex_caps_permanent_connection_reset_and_does_not_retry_refused_or_401() {
    // Permanent resets stop at 1 initial + MAX_RETRIES (3) = 4 attempts even when max_retries = 10.
    let reset_calls = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let reset_http = Arc::new(SequenceCodexHttp {
        outcomes: std::sync::Mutex::new(
            (0..10)
                .map(|_| {
                    Err(crate::llm::HttpClientError::transport(
                        "HTTP streaming request",
                        "error sending request : client error (Connect): Connection reset by peer (os error 54): connection reset",
                    ))
                })
                .collect(),
        ),
        calls: Arc::clone(&reset_calls),
    });
    let err = codex_client(reset_http)
        .with_retry_config(fast_retry_config(10))
        .complete(&[Message::user("go")], None, &[])
        .await
        .expect_err("permanent reset must fail once bounded budget is exhausted");
    assert!(err.downcast_ref::<crate::llm::HttpClientError>().is_some());
    assert_eq!(
        reset_calls.load(std::sync::atomic::Ordering::SeqCst),
        (crate::llm::http::TransientResetBudget::MAX_RETRIES + 1) as usize
    );

    // Permanent connection refused fails on attempt 1 with 0 retries.
    let refused_calls = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let refused_http = Arc::new(SequenceCodexHttp {
        outcomes: std::sync::Mutex::new(std::collections::VecDeque::from([Err(
            crate::llm::HttpClientError::transport(
                "HTTP streaming request",
                "tcp connect error: Connection refused (os error 61): connection refused",
            ),
        )])),
        calls: Arc::clone(&refused_calls),
    });
    let _ = codex_client(refused_http)
        .with_retry_config(fast_retry_config(10))
        .complete(&[Message::user("go")], None, &[])
        .await
        .expect_err("refused must fail immediately");
    assert_eq!(refused_calls.load(std::sync::atomic::Ordering::SeqCst), 1);

    // 401 fails on attempt 1 as NonRetryableLlmError.
    let auth_calls = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let auth_http = Arc::new(SequenceCodexHttp {
        outcomes: std::sync::Mutex::new(std::collections::VecDeque::from([Ok(401)])),
        calls: Arc::clone(&auth_calls),
    });
    let err = codex_client(auth_http)
        .with_retry_config(fast_retry_config(10))
        .complete(&[Message::user("go")], None, &[])
        .await
        .expect_err("401 must fail immediately");
    assert_eq!(
        err.downcast_ref::<crate::llm::NonRetryableLlmError>()
            .and_then(crate::llm::NonRetryableLlmError::status),
        Some(401)
    );
    assert_eq!(auth_calls.load(std::sync::atomic::Ordering::SeqCst), 1);
}

#[tokio::test]
async fn codex_sse_response_failed_classifies_context_overflow_quota_and_transient_errors() {
    struct SseErrorHttp(&'static str);

    #[async_trait]
    impl HttpClient for SseErrorHttp {
        async fn post(
            &self,
            _: &str,
            _: Vec<(&str, &str)>,
            _: &Value,
            _: CancellationToken,
        ) -> Result<crate::llm::HttpResponse> {
            unreachable!()
        }

        async fn post_streaming(
            &self,
            _: &str,
            _: Vec<(&str, &str)>,
            _: &Value,
            _: CancellationToken,
        ) -> Result<crate::llm::StreamingHttpResponse> {
            Ok(crate::llm::StreamingHttpResponse {
                status: 200,
                retry_after: None,
                byte_stream: Box::pin(futures::stream::iter(vec![Ok(bytes::Bytes::from(
                    self.0.to_string(),
                ))])),
                error_body: String::new(),
            })
        }
    }

    // 1. context_length_exceeded -> NonRetryableLlmError with ContextOverflow recovery kind
    let overflow_wire = "data: {\"type\":\"response.failed\",\"response\":{\"error\":{\"code\":\"context_length_exceeded\",\"message\":\"Your input exceeds the context window\"}}}\n\n";
    let err = codex_client(Arc::new(SseErrorHttp(overflow_wire)))
        .complete(&[Message::user("go")], None, &[])
        .await
        .expect_err("context overflow SSE must fail");
    let non_retryable = err
        .downcast_ref::<crate::llm::NonRetryableLlmError>()
        .expect("context_length_exceeded must surface as typed NonRetryableLlmError");
    assert_eq!(
        non_retryable.recovery_kind(),
        crate::llm::LlmErrorRecoveryKind::ContextOverflow
    );

    // 2. insufficient_quota -> NonRetryableLlmError(402)
    let quota_wire = "data: {\"type\":\"error\",\"error\":{\"code\":\"insufficient_quota\",\"message\":\"You exceeded your current quota\"}}\n\n";
    let err = codex_client(Arc::new(SseErrorHttp(quota_wire)))
        .complete(&[Message::user("go")], None, &[])
        .await
        .expect_err("quota SSE must fail");
    assert_eq!(
        err.downcast_ref::<crate::llm::NonRetryableLlmError>()
            .and_then(crate::llm::NonRetryableLlmError::status),
        Some(402)
    );

    // 3. Transient server_error -> CodexStreamClosedError (retryable!)
    let server_err_wire = "data: {\"type\":\"response.failed\",\"response\":{\"error\":{\"code\":\"server_error\",\"message\":\"temporary backend issue\"}}}\n\n";
    let err = codex_client(Arc::new(SseErrorHttp(server_err_wire)))
        .complete(&[Message::user("go")], None, &[])
        .await
        .expect_err("server_error SSE must fail");
    assert!(err.downcast_ref::<CodexStreamClosedError>().is_some());
    assert!(crate::llm::RetryableProviderFailure::from_error(&err).is_some());
}

#[allow(clippy::await_holding_lock)] // serialized process-global ASTERX_HOME test critical section
#[tokio::test]
async fn codex_reloads_refreshed_local_auth_token_once_on_401_and_shares_with_fork() {
    use base64::Engine as _;

    struct TokenCheckingHttp {
        expected_fresh: String,
        seen_auth: std::sync::Mutex<Vec<String>>,
        always_401: bool,
    }

    #[async_trait]
    impl HttpClient for TokenCheckingHttp {
        async fn post(
            &self,
            _: &str,
            _: Vec<(&str, &str)>,
            _: &Value,
            _: CancellationToken,
        ) -> Result<crate::llm::HttpResponse> {
            unreachable!()
        }

        async fn post_streaming(
            &self,
            _: &str,
            headers: Vec<(&str, &str)>,
            _: &Value,
            _: CancellationToken,
        ) -> Result<crate::llm::StreamingHttpResponse> {
            let auth = headers
                .iter()
                .find(|(k, _)| k.eq_ignore_ascii_case("authorization"))
                .map(|(_, v)| (*v).to_string())
                .unwrap_or_default();
            self.seen_auth.lock().unwrap().push(auth.clone());
            if !self.always_401 && auth == format!("Bearer {}", self.expected_fresh) {
                let wire = format!(
                    "data: {}\n\ndata: {}\n\n",
                    json!({"type":"response.output_text.delta","delta":"refreshed-ok"}),
                    json!({"type":"response.completed","response":{"id":"resp-refreshed","usage":{"input_tokens":1,"output_tokens":1,"total_tokens":2}}})
                );
                return Ok(crate::llm::StreamingHttpResponse {
                    status: 200,
                    retry_after: None,
                    byte_stream: Box::pin(futures::stream::iter(vec![Ok(bytes::Bytes::from(
                        wire,
                    ))])),
                    error_body: String::new(),
                });
            }
            Ok(crate::llm::StreamingHttpResponse {
                status: 401,
                retry_after: None,
                byte_stream: Box::pin(futures::stream::empty()),
                error_body: "token expired".into(),
            })
        }
    }

    let make_jwt = |exp: i64, sub: &str| {
        let header = base64::engine::general_purpose::URL_SAFE_NO_PAD
            .encode(r#"{"alg":"none","typ":"JWT"}"#);
        let payload = base64::engine::general_purpose::URL_SAFE_NO_PAD
            .encode(format!(r#"{{"exp":{exp},"sub":"{sub}"}}"#));
        format!("{header}.{payload}.sig")
    };

    let future_exp = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_secs() as i64
        + 3600;
    let stale_token = make_jwt(1_000, "old");
    let fresh_token = make_jwt(future_exp, "fresh");

    let dir = tempfile::tempdir().unwrap();
    std::fs::write(
        dir.path().join("auth.json"),
        json!({
            "tokens": {
                "access_token": fresh_token,
                "account_id": "acct"
            }
        })
        .to_string(),
    )
    .unwrap();

    // Serialize env mutation using the shared Codex account env lock.
    let _env_guard = super::account::tests::ENV_TEST
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    let prev_asterx_home = std::env::var_os("ASTERX_HOME");
    let prev_disable = std::env::var_os("ASTER_DISABLE_CODEX_ACCOUNT");
    unsafe {
        std::env::set_var("ASTERX_HOME", dir.path());
        std::env::remove_var("ASTER_DISABLE_CODEX_ACCOUNT");
    }

    let http = Arc::new(TokenCheckingHttp {
        expected_fresh: fresh_token.clone(),
        seen_auth: std::sync::Mutex::new(Vec::new()),
        always_401: false,
    });
    let mut configured = crate::llm::LlmConfig::new("codex", "gpt-test", stale_token.clone());
    configured.http_override = Some(http.clone());
    configured.retry_config = Some(fast_retry_config(3));
    let denied = crate::llm::create_client_with_config(configured);
    let result = denied.complete(&[Message::user("go")], None, &[]).await;
    assert!(
        result.is_err(),
        "a configured key must not reload local credentials"
    );
    assert_eq!(http.seen_auth.lock().unwrap().len(), 1);
    http.seen_auth.lock().unwrap().clear();

    let account = crate::CodeConfig::from_acl(&format!(
        r#"
import_accounts = ["codex"]
providers "codex" {{
    api_key = "{stale_token}"
    models "gpt-test" {{}}
}}
"#
    ))
    .unwrap();
    let config = account
        .llm_config("codex", "gpt-test")
        .unwrap()
        .with_http_client(http.clone())
        .with_retry_config(fast_retry_config(3));
    let client = crate::llm::create_client_with_config(config);
    let forked = client.fork_for_session("child").expect("fork");

    let response = client
        .complete(&[Message::user("go")], None, &[])
        .await
        .expect("401 must hot-reload fresh local auth token and succeed");
    assert_eq!(response.text(), "refreshed-ok");
    assert_eq!(http.seen_auth.lock().unwrap().len(), 2);

    // Forked sibling immediately uses the updated token on its first call.
    let child_response = forked
        .complete(&[Message::user("go")], None, &[])
        .await
        .expect("forked client shares refreshed token");
    assert_eq!(child_response.text(), "refreshed-ok");
    assert_eq!(http.seen_auth.lock().unwrap().len(), 3);

    // If the refreshed token ALSO gets 401, single-shot reload stops after 2 attempts.
    let always_fail_http = Arc::new(TokenCheckingHttp {
        expected_fresh: fresh_token,
        seen_auth: std::sync::Mutex::new(Vec::new()),
        always_401: true,
    });
    let err = CodexLoginClient::from_parts(stale_token, "acct".into(), "gpt-test", "sess", None)
        .with_http_client(Arc::clone(&always_fail_http) as Arc<dyn HttpClient>)
        .with_retry_config(fast_retry_config(5))
        .with_local_auth_reload(true)
        .complete(&[Message::user("go")], None, &[])
        .await
        .expect_err("second 401 must fail closed");
    assert_eq!(
        err.downcast_ref::<crate::llm::NonRetryableLlmError>()
            .and_then(crate::llm::NonRetryableLlmError::status),
        Some(401)
    );
    assert_eq!(always_fail_http.seen_auth.lock().unwrap().len(), 2);

    unsafe {
        match prev_asterx_home {
            Some(v) => std::env::set_var("ASTERX_HOME", v),
            None => std::env::remove_var("ASTERX_HOME"),
        }
        match prev_disable {
            Some(v) => std::env::set_var("ASTER_DISABLE_CODEX_ACCOUNT", v),
            None => std::env::remove_var("ASTER_DISABLE_CODEX_ACCOUNT"),
        }
    }
}

#[tokio::test]
async fn codex_concurrent_streams_isolate_terminal_sse_errors_and_disable_redundant_fallback() {
    struct ConcurrentCodexHttp {
        call_index: std::sync::atomic::AtomicUsize,
        overflow_gate: Arc<tokio::sync::Notify>,
    }

    #[async_trait]
    impl HttpClient for ConcurrentCodexHttp {
        async fn post(
            &self,
            _: &str,
            _: Vec<(&str, &str)>,
            _: &Value,
            _: CancellationToken,
        ) -> Result<crate::llm::HttpResponse> {
            unreachable!()
        }

        async fn post_streaming(
            &self,
            _: &str,
            _: Vec<(&str, &str)>,
            _: &Value,
            _: CancellationToken,
        ) -> Result<crate::llm::StreamingHttpResponse> {
            let idx = self
                .call_index
                .fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            if idx == 0 {
                let gate = Arc::clone(&self.overflow_gate);
                let stream = futures::stream::once(async move {
                    gate.notified().await;
                    Ok(bytes::Bytes::from_static(
                        b"data: {\"type\":\"response.failed\",\"response\":{\"error\":{\"code\":\"context_length_exceeded\",\"message\":\"too long\"}}}\n\n",
                    ))
                });
                Ok(crate::llm::StreamingHttpResponse {
                    status: 200,
                    retry_after: None,
                    byte_stream: Box::pin(stream),
                    error_body: String::new(),
                })
            } else {
                let wire = format!(
                    "data: {}\n\ndata: {}\n\n",
                    json!({"type":"response.output_text.delta","delta":"sibling-ok"}),
                    json!({"type":"response.completed","response":{"id":"resp-sibling","usage":{"input_tokens":1,"output_tokens":1,"total_tokens":2}}})
                );
                Ok(crate::llm::StreamingHttpResponse {
                    status: 200,
                    retry_after: None,
                    byte_stream: Box::pin(futures::stream::iter(vec![Ok(bytes::Bytes::from(
                        wire,
                    ))])),
                    error_body: String::new(),
                })
            }
        }
    }

    let gate = Arc::new(tokio::sync::Notify::new());
    let client = Arc::new(codex_client(Arc::new(ConcurrentCodexHttp {
        call_index: std::sync::atomic::AtomicUsize::new(0),
        overflow_gate: Arc::clone(&gate),
    })));
    assert!(
        !client.has_distinct_non_streaming_fallback(),
        "Codex Responses must not trigger redundant Leg-2 same-protocol fallback"
    );

    // Open Stream A (will fail with context_length_exceeded after Stream B opens & completes)
    let mut rx_a = client
        .complete_streaming(
            &[Message::user("stream-a")],
            None,
            &[],
            CancellationToken::new(),
        )
        .await
        .expect("stream A opened");

    // Concurrently run Stream B on the SAME unforked CodexLoginClient instance.
    let res_b = client
        .complete(&[Message::user("stream-b")], None, &[])
        .await
        .expect("stream B must succeed concurrently");
    assert_eq!(res_b.text(), "sibling-ok");

    // Release Stream A's SSE error frame and drain to EOF.
    gate.notify_one();
    while rx_a.recv().await.is_some() {}

    let err_a = client
        .take_last_stream_error()
        .expect("stream B must not clobber stream A's terminal SSE error");
    assert_eq!(
        err_a
            .downcast_ref::<crate::llm::NonRetryableLlmError>()
            .map(crate::llm::NonRetryableLlmError::recovery_kind),
        Some(crate::llm::LlmErrorRecoveryKind::ContextOverflow)
    );
}

#[tokio::test]
async fn codex_complete_cancellable_retries_mid_stream_close_and_flushes_eof_completed_frame() {
    struct ScriptedSseHttp {
        wires: std::sync::Mutex<std::collections::VecDeque<String>>,
        calls: Arc<std::sync::atomic::AtomicUsize>,
    }

    #[async_trait]
    impl HttpClient for ScriptedSseHttp {
        async fn post(
            &self,
            _: &str,
            _: Vec<(&str, &str)>,
            _: &Value,
            _: CancellationToken,
        ) -> Result<crate::llm::HttpResponse> {
            unreachable!()
        }

        async fn post_streaming(
            &self,
            _: &str,
            _: Vec<(&str, &str)>,
            _: &Value,
            _: CancellationToken,
        ) -> Result<crate::llm::StreamingHttpResponse> {
            self.calls.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            let wire = self.wires.lock().unwrap().pop_front().unwrap_or_default();
            Ok(crate::llm::StreamingHttpResponse {
                status: 200,
                retry_after: None,
                byte_stream: Box::pin(futures::stream::iter(vec![Ok(bytes::Bytes::from(wire))])),
                error_body: String::new(),
            })
        }
    }

    // 1. Premature EOF -> transient server_error -> response.completed WITHOUT trailing blank line.
    let calls = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let completed_without_blank_line = format!(
        "data: {}\n\ndata: {}",
        json!({"type":"response.output_text.delta","delta":"eof-recovered"}),
        json!({"type":"response.completed","response":{"id":"resp-eof","usage":{"input_tokens":5,"output_tokens":2,"total_tokens":7}}})
    );
    let http = Arc::new(ScriptedSseHttp {
        wires: std::sync::Mutex::new(std::collections::VecDeque::from([
            "data: {\"type\":\"response.created\",\"response\":{\"id\":\"r1\"}}\n\n".to_string(),
            "data: {\"type\":\"response.failed\",\"response\":{\"error\":{\"code\":\"server_error\",\"message\":\"temporary backend drop\"}}}\n\n".to_string(),
            completed_without_blank_line,
        ])),
        calls: Arc::clone(&calls),
    });
    let client = codex_client(http).with_retry_config(fast_retry_config(10));
    let response = client
        .complete(&[Message::user("summarize")], None, &[])
        .await
        .expect("transient mid-stream closes must recover and flush trailing EOF frame");
    assert_eq!(response.text(), "eof-recovered");
    assert_eq!(calls.load(std::sync::atomic::Ordering::SeqCst), 3);

    // 2. Permanent premature EOF stops at 1 + MAX_CODEX_STREAM_CLOSED_RETRIES and preserves CodexStreamClosedError.
    let perm_calls = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let perm_http = Arc::new(ScriptedSseHttp {
        wires: std::sync::Mutex::new(
            (0..10)
                .map(|_| "data: {\"type\":\"response.created\"}\n\n".to_string())
                .collect(),
        ),
        calls: Arc::clone(&perm_calls),
    });
    let err = codex_client(perm_http)
        .with_retry_config(fast_retry_config(10))
        .complete(&[Message::user("summarize")], None, &[])
        .await
        .expect_err("permanent mid-stream EOF must exhaust bounded retry budget");
    assert!(err.downcast_ref::<CodexStreamClosedError>().is_some());
    assert_eq!(
        perm_calls.load(std::sync::atomic::Ordering::SeqCst),
        (MAX_CODEX_STREAM_CLOSED_RETRIES + 1) as usize
    );

    // 3. Non-retryable SSE context_length_exceeded fails immediately on attempt 1 with 0 retries.
    let fatal_calls = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let fatal_http = Arc::new(ScriptedSseHttp {
        wires: std::sync::Mutex::new(std::collections::VecDeque::from([
            "data: {\"type\":\"response.failed\",\"response\":{\"error\":{\"code\":\"context_length_exceeded\",\"message\":\"too long\"}}}\n\n".to_string(),
        ])),
        calls: Arc::clone(&fatal_calls),
    });
    let err = codex_client(fatal_http)
        .with_retry_config(fast_retry_config(10))
        .complete(&[Message::user("summarize")], None, &[])
        .await
        .expect_err("context_length_exceeded must not retry");
    assert_eq!(
        err.downcast_ref::<crate::llm::NonRetryableLlmError>()
            .map(crate::llm::NonRetryableLlmError::recovery_kind),
        Some(crate::llm::LlmErrorRecoveryKind::ContextOverflow)
    );
    assert_eq!(fatal_calls.load(std::sync::atomic::Ordering::SeqCst), 1);
}

#[tokio::test]
async fn codex_with_minimal_reasoning_drops_to_lowest_supported_effort_and_preserves_retry() {
    struct CapturingCodexHttp {
        bodies: Arc<std::sync::Mutex<Vec<Value>>>,
    }

    #[async_trait]
    impl HttpClient for CapturingCodexHttp {
        async fn post(
            &self,
            _: &str,
            _: Vec<(&str, &str)>,
            _: &Value,
            _: CancellationToken,
        ) -> Result<crate::llm::HttpResponse> {
            unreachable!()
        }

        async fn post_streaming(
            &self,
            _: &str,
            _: Vec<(&str, &str)>,
            body: &Value,
            _: CancellationToken,
        ) -> Result<crate::llm::StreamingHttpResponse> {
            let attempt = {
                let mut guard = self.bodies.lock().unwrap();
                guard.push(body.clone());
                guard.len()
            };
            let wire = if attempt == 1 {
                // First attempt drops mid-stream to prove minimal clone preserves retry_config.
                "data: {\"type\":\"response.created\"}\n\n".to_string()
            } else {
                format!(
                    "data: {}\n\ndata: {}\n\n",
                    json!({"type":"response.output_text.delta","delta":"minimal-ok"}),
                    json!({"type":"response.completed","response":{"id":"resp-min","usage":{"input_tokens":1,"output_tokens":1,"total_tokens":2}}})
                )
            };
            Ok(crate::llm::StreamingHttpResponse {
                status: 200,
                retry_after: None,
                byte_stream: Box::pin(futures::stream::iter(vec![Ok(bytes::Bytes::from(wire))])),
                error_body: String::new(),
            })
        }
    }

    let bodies = Arc::new(std::sync::Mutex::new(Vec::new()));
    let caps = crate::config::ReasoningCapabilities::new(
        crate::config::ReasoningMode::Effort,
        vec![
            crate::config::ReasoningEffort::Low,
            crate::config::ReasoningEffort::Medium,
            crate::config::ReasoningEffort::High,
        ],
    )
    .expect("valid reasoning capabilities");
    let client = CodexLoginClient::from_parts(
        "token".into(),
        "acct".into(),
        "gpt-6.3-astra",
        "sess",
        Some("medium".into()),
    )
    .with_reasoning_capabilities(Some(caps))
    .with_retry_config(fast_retry_config(3))
    .with_http_client(Arc::new(CapturingCodexHttp {
        bodies: Arc::clone(&bodies),
    }));

    let minimal = client
        .with_minimal_reasoning()
        .expect("medium reasoning must step down to lowest supported effort");
    assert!(
        minimal.with_minimal_reasoning().is_none(),
        "already-minimal client should not re-clone"
    );
    let response = minimal
        .complete(&[Message::user("compact")], None, &[])
        .await
        .expect("minimal clone must preserve retry_config and recover from mid-stream drop");
    assert_eq!(response.text(), "minimal-ok");
    let seen = bodies.lock().unwrap();
    assert_eq!(seen.len(), 2);
    assert_eq!(seen[0].pointer("/reasoning/effort"), Some(&json!("low")));
    assert_eq!(seen[1].pointer("/reasoning/effort"), Some(&json!("low")));
}
