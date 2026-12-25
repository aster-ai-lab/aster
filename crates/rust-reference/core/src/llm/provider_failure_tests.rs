use super::*;

#[test]
fn only_typed_transient_exhaustion_is_retryable() {
    for status in [408, 429, 500, 503, 529, 400, 401, 403] {
        let error = anyhow::Error::new(crate::retry::RetryExhaustedError::from_status(
            2, status, "fixture",
        ))
        .context("provider call");
        let failure = RetryableProviderFailure::from_error(&error);
        if matches!(status, 408 | 429 | 500..=599) {
            let failure = failure.unwrap();
            assert_eq!(failure.status_code(), status);
            assert_eq!(failure.attempts(), 2);
        } else {
            assert!(failure.is_none());
        }
    }
    let quota = anyhow::Error::new(NonRetryableLlmError::from_status(
        "fixture",
        429,
        "quota exhausted",
    ));
    assert!(RetryableProviderFailure::from_error(&quota).is_none());
    assert!(
        RetryableProviderFailure::from_error(&anyhow::anyhow!("HTTP 503 in task text")).is_none()
    );
}

#[test]
fn typed_transient_transport_and_stream_drop_errors_are_retryable_provider_failures() {
    let reset = anyhow::Error::new(crate::llm::HttpClientError::transport(
        "HTTP streaming request",
        "error sending request : client error (Connect): Connection reset by peer (os error 54): connection reset",
    ));
    assert_eq!(
        RetryableProviderFailure::from_error(&reset)
            .expect("transient connection reset must be retryable")
            .status_code(),
        503
    );

    let timeout = anyhow::Error::new(crate::llm::HttpClientError::transport(
        "HTTP streaming request",
        "timed out: no response headers for 30000ms",
    ));
    assert!(RetryableProviderFailure::from_error(&timeout).is_some());

    let stream_drop = anyhow::Error::new(StreamEndedBeforeResponse);
    assert!(RetryableProviderFailure::from_error(&stream_drop).is_some());

    let codex_drop = anyhow::Error::new(crate::llm::codex_login::CodexStreamClosedError);
    assert!(RetryableProviderFailure::from_error(&codex_drop).is_some());

    let refused = anyhow::Error::new(crate::llm::HttpClientError::transport(
        "HTTP streaming request",
        "tcp connect error: Connection refused (os error 61): connection refused",
    ));
    assert!(RetryableProviderFailure::from_error(&refused).is_none());
    assert!(non_retryable_llm_error_message(&refused).is_some());

    let cancelled = anyhow::Error::new(crate::llm::HttpClientError::cancelled("codex request"));
    assert!(RetryableProviderFailure::from_error(&cancelled).is_none());
}

#[test]
fn fallback_policy_preserves_transient_errors_and_redacts_hard_failures() {
    for (message, terminal) in [
        ("connection reset", false),
        ("timed out: upstream stalled", false),
        ("connection refused", true),
        ("dns error", true),
    ] {
        let error = anyhow::Error::new(crate::llm::HttpClientError::transport(
            "provider request",
            format!("{message} https://example.test/?key=synthetic-secret"),
        ))
        .context("stream setup");
        let reason = non_retryable_llm_error_message(&error);
        assert_eq!(reason.is_some(), terminal);
        if let Some(reason) = reason {
            assert!(!reason.contains("synthetic-secret"));
        }
    }
}

#[test]
fn explicit_quota_rejections_skip_backoff_without_matching_free_text() {
    for body in [
        r#"{"error":{"code":"insufficient_quota"}}"#,
        r#"{"error":{"type":"billing_hard_limit_reached"}}"#,
    ] {
        assert!(NonRetryableLlmError::is_non_retryable_body(429, body));
        assert!(!NonRetryableLlmError::is_non_retryable_body(503, body));
    }
    for body in [
        r#"{"error":{"code":"rate_limit_exceeded","message":"insufficient_quota"}}"#,
        "insufficient_quota",
        "{}",
    ] {
        assert!(!NonRetryableLlmError::is_non_retryable_body(429, body));
    }
}
