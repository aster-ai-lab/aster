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
