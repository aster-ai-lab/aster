use super::*;
use std::io::ErrorKind;
use tokio::io::AsyncReadExt;

#[derive(Debug, thiserror::Error)]
#[error("opaque request failure")]
struct Wrapped(#[source] std::io::Error);

#[test]
fn localized_io_failures_retain_the_existing_hard_failure_policy() {
    for kind in [
        ErrorKind::ConnectionReset,
        ErrorKind::ConnectionRefused,
        ErrorKind::NetworkUnreachable,
        ErrorKind::HostUnreachable,
    ] {
        let source = Wrapped(std::io::Error::new(kind, "本地化的操作系统错误"));
        let error = anyhow::Error::new(HttpClientError::transport(
            "HTTP request",
            render_error_chain(&source),
        ));
        assert!(!is_retryable_http_failure(&error), "{kind:?}: {error}");
    }
}

#[test]
fn refused_connection_stops_fallback_and_turn_retries() {
    let source = Wrapped(std::io::Error::new(
        ErrorKind::ConnectionRefused,
        "本地化的操作系统错误",
    ));
    for context in [None, Some("stream setup")] {
        let error = anyhow::Error::new(HttpClientError::transport(
            "HTTP request",
            render_error_chain(&source),
        ));
        let outcome = TransientResetBudget::new().classify_transport_error::<()>(
            error,
            &crate::retry::RetryConfig::default(),
            context,
        );
        let crate::retry::AttemptOutcome::Fatal(error) = outcome else {
            panic!("a refused connection must stop at the transport boundary");
        };
        assert!(error.is::<HttpClientError>());
        assert!(crate::llm::non_retryable_llm_error_message(&error).is_some());
    }
}

#[test]
fn typed_transient_io_failures_remain_retryable() {
    for kind in [ErrorKind::TimedOut, ErrorKind::UnexpectedEof] {
        let source = Wrapped(std::io::Error::new(kind, "本地化的操作系统错误"));
        let error = anyhow::Error::new(HttpClientError::transport(
            "HTTP request",
            render_error_chain(&source),
        ));
        assert!(is_retryable_http_failure(&error), "{kind:?}: {error}");
    }
}

#[tokio::test]
async fn actual_loopback_reset_does_not_enter_provider_backoff() {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
        .await
        .expect("loopback listener");
    let address = listener.local_addr().expect("loopback address");
    let peer = tokio::spawn(async move {
        let (mut stream, _) = listener.accept().await.expect("accept request");
        let mut first = [0_u8; 1];
        stream
            .read_exact(&mut first)
            .await
            .expect("request started");
        #[allow(deprecated)]
        stream
            .set_linger(Some(Duration::ZERO))
            .expect("reset on close");
    });
    let client = ReqwestHttpClient::with_client_and_timeout(
        reqwest::Client::builder()
            .no_proxy()
            .build()
            .expect("local client"),
        Some(Duration::from_secs(2)),
    );
    let error = client
        .post(
            &format!("http://{address}/v1/chat/completions"),
            Vec::new(),
            &serde_json::json!({"model": "synthetic"}),
            CancellationToken::new(),
        )
        .await
        .err()
        .expect("peer must reset the request");
    peer.await.expect("peer completed");
    assert!(!is_retryable_http_failure(&error), "{error:#}");
    assert!(error.to_string().contains("connection reset"), "{error:#}");
}

#[tokio::test]
async fn recently_reachable_gateway_can_restart_between_model_requests() {
    use tokio::io::AsyncWriteExt;
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let url = format!("http://{address}/model");
    let client =
        ReqwestHttpClient::with_client(reqwest::Client::builder().no_proxy().build().unwrap());
    let post = || client.send_model_request(client.active_client().post(&url));
    let respond = |listener: tokio::net::TcpListener| async move {
        let (mut stream, _) = listener.accept().await.unwrap();
        stream.readable().await.unwrap();
        let mut buf = [0; 1024];
        assert!(stream.read(&mut buf).await.unwrap() > 0);
        stream
            .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
            .await
            .unwrap();
    };
    let (first, ()) = tokio::join!(post(), respond(listener));
    assert_eq!(first.unwrap().status(), 200);
    let other = client
        .active_client()
        .post(format!("http://{address}/different"));
    let error = tokio::time::timeout(Duration::from_secs(1), client.send_model_request(other))
        .await
        .unwrap()
        .unwrap_err();
    assert!(error.is_connect());
    let restart = async {
        tokio::time::sleep(Duration::from_millis(100)).await;
        respond(tokio::net::TcpListener::bind(address).await.unwrap()).await;
    };
    let (second, ()) = tokio::time::timeout(Duration::from_secs(5), async {
        tokio::join!(post(), restart)
    })
    .await
    .unwrap();
    assert_eq!(second.unwrap().status(), 200);
}
