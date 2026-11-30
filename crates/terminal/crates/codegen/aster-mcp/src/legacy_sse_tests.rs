use super::*;

#[tokio::test]
async fn endpoint_event_preserves_query_and_rejects_cross_origin() {
    let url =
        reqwest::Url::parse("https://example.test/configured/sse?token=synthetic-secret").unwrap();
    let (endpoint_tx, endpoint) = watch::channel(EndpointState::Connecting);
    let (incoming, _messages) = mpsc::channel(1);

    receive_event(
        Sse::default()
            .event("endpoint")
            .data("/messages?sessionId=owned"),
        &url,
        &endpoint_tx,
        &incoming,
    )
    .await
    .unwrap();
    let advertised = match &*endpoint.borrow() {
        EndpointState::Ready(endpoint) => endpoint.as_str().to_owned(),
        state => panic!("endpoint event must ready the POST URL: {state:?}"),
    };
    assert_eq!(advertised, "https://example.test/messages?sessionId=owned");

    let error = receive_event(
        Sse::default()
            .event("endpoint")
            .data("https://other.test/messages"),
        &url,
        &endpoint_tx,
        &incoming,
    )
    .await
    .unwrap_err();
    assert!(matches!(error, LegacySseError::CrossOriginEndpoint));
    assert!(!error.to_string().contains("synthetic-secret"));
    assert!(matches!(&*endpoint.borrow(), EndpointState::Ready(_)));
}

#[test]
fn event_size_limiter_handles_split_crlf_and_ignores_comments() {
    let mut limiter = SseEventSizeLimiter::new(32);
    limiter.observe(b": keepalive\r").unwrap();
    limiter.observe(b"\ndata: first\r\n\r").unwrap();
    limiter.observe(b"\n").unwrap();
    limiter.observe(b"data: second\n\n").unwrap();
    assert!(
        limiter
            .observe(b"data: this event is much too large\n\n")
            .is_err()
    );
}
