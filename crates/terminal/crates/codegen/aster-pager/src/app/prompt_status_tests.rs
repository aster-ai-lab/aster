use super::{PromptCompletionProbeError, PromptStatusRequest};
use agent_client_protocol as acp;

#[test]
fn prompt_status_retries_timeouts_with_a_per_prompt_limit() {
    let session = acp::SessionId::new("session");
    let mut request = PromptStatusRequest::new(&session, "prompt");

    for result in [
        Err(PromptCompletionProbeError::TimedOut),
        Ok(()),
        Err(PromptCompletionProbeError::TimedOut),
    ] {
        assert!(request.can_poll(&session, "prompt"));
        request.pending = true;
        assert!(!request.can_poll(&session, "prompt"));
        assert!(!request.finish(result));
    }

    assert!(request.can_poll(&session, "prompt"));
    request.pending = true;
    assert!(request.finish(Err(PromptCompletionProbeError::TimedOut)));
    assert!(!request.can_poll(&session, "prompt"));
    assert!(request.can_poll(&session, "next-prompt"));
    assert!(request.can_poll(&acp::SessionId::new("another-session"), "prompt"));
}

#[test]
fn prompt_status_stops_probing_an_unavailable_method() {
    let session = acp::SessionId::new("session");
    let mut request = PromptStatusRequest::new(&session, "prompt");
    request.pending = true;

    assert!(!request.finish(Err(PromptCompletionProbeError::Unavailable)));
    assert!(!request.can_poll(&session, "prompt"));
}

#[tokio::test]
async fn probe_treats_transient_errors_as_retryable_and_synthesizes_idle_recovery() {
    use aster_acp_lib::{AcpAgentMessage, acp_channels};

    let (client, mut backend) = acp_channels();
    let session = acp::SessionId::new("session-1");

    // 1. Transient internal/channel error must map to TimedOut (retryable), not Unavailable.
    let probe = tokio::spawn({
        let tx = client.tx.clone();
        let session = session.clone();
        async move { crate::app::effects::probe_prompt_completion(&tx, &session, "p1").await }
    });
    let Some(AcpAgentMessage::ExtMethod(req)) = backend.rx.recv().await else {
        panic!("expected ext method");
    };
    let _ = req.response_tx.send(Err(acp::Error::internal_error()));
    assert!(matches!(
        probe.await.unwrap(),
        Err(PromptCompletionProbeError::TimedOut)
    ));

    // 2. MethodNotFound must map to Unavailable.
    let probe = tokio::spawn({
        let tx = client.tx.clone();
        let session = session.clone();
        async move { crate::app::effects::probe_prompt_completion(&tx, &session, "p1").await }
    });
    let Some(AcpAgentMessage::ExtMethod(req)) = backend.rx.recv().await else {
        panic!("expected ext method");
    };
    let _ = req.response_tx.send(Err(acp::Error::method_not_found()));
    assert!(matches!(
        probe.await.unwrap(),
        Err(PromptCompletionProbeError::Unavailable)
    ));

    // 3. Authoritative idle + no completion synthesizes a completion payload for recovery.
    let probe = tokio::spawn({
        let tx = client.tx.clone();
        let session = session.clone();
        async move { crate::app::effects::probe_prompt_completion(&tx, &session, "p1").await }
    });
    let Some(AcpAgentMessage::ExtMethod(req)) = backend.rx.recv().await else {
        panic!("expected ext method");
    };
    let raw = serde_json::value::to_raw_value(&serde_json::json!({
        "completion": null,
        "sessionState": "idle",
        "activePromptId": null,
        "durableState": "resumable"
    }))
    .unwrap();
    let _ = req.response_tx.send(Ok(acp::ExtResponse::new(raw.into())));
    let synthesized = probe
        .await
        .unwrap()
        .expect("probe must succeed")
        .expect("idle session must synthesize completion");
    let value: serde_json::Value = serde_json::from_str(synthesized.get()).unwrap();
    assert_eq!(value["promptId"], "p1");
    assert_eq!(value["stopReason"], "error");
    assert!(
        value["agentResult"]
            .as_str()
            .is_some_and(|s| s.contains("interrupted")),
        "synthesized idle recovery must populate PromptCompletePayload's agentResult field, got {value}"
    );
}

#[test]
fn completion_probe_candidate_skips_unacked_and_brand_new_prompts_but_allows_cancelling_viewer() {
    let mut agent = crate::test_util::make_agent_view(Some("s1"), "/work");
    agent.session.state = crate::app::agent::AgentState::TurnRunning;
    agent.session.current_prompt_id = Some("p1".to_owned());

    // Brand-new unacknowledged prompt must not race prompt_status/v1 before ack.
    agent.arm_prompt_ack("p1", std::time::Instant::now());
    agent.turn_started_at = Some(std::time::Instant::now() - std::time::Duration::from_secs(10));
    assert!(super::completion_probe_candidate(&agent).is_none());

    // Once acknowledged, a freshly started prompt still waits for the first poll interval.
    agent.prompt_ack = None;
    agent.turn_started_at = Some(std::time::Instant::now());
    assert!(super::completion_probe_candidate(&agent).is_none());

    // Past the poll interval, the active driver prompt becomes eligible.
    agent.turn_started_at = Some(std::time::Instant::now() - std::time::Duration::from_secs(10));
    assert_eq!(
        super::completion_probe_candidate(&agent),
        Some((&acp::SessionId::new("s1"), "p1"))
    );

    // A passive viewer skips running probes, but a cancelling viewer must still probe recovery.
    agent.attached_as_viewer = true;
    assert!(super::completion_probe_candidate(&agent).is_none());
    agent.session.state = crate::app::agent::AgentState::TurnCancelling;
    assert_eq!(
        super::completion_probe_candidate(&agent),
        Some((&acp::SessionId::new("s1"), "p1"))
    );
}
