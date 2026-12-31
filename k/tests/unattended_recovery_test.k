import aster_core;

fn test_unattended_recovery_preserves_the_stronger_terminal_reason() {
    assert(policy::recovery_stop("end_turn", true) == "unresolved");
    assert(policy::recovery_stop("max_turn_requests", true) == "unresolved");
    assert(policy::recovery_stop("error", true) == "error");
    assert(policy::recovery_stop("cancelled", true) == "cancelled");
    assert(policy::recovery_stop("end_turn", false) == "end_turn");
}

fn test_unattended_recovery_contracts_are_structured_and_fail_closed() {
    let gap = jobs::Chunk { settled: true, incomplete: true, attempts: 3, .. };
    assert(jobs::observation_status(gap) == "unresolved");
    assert(jobs::observation_reason(gap) == "background_observation_incomplete");
    var reply = model::Completion { text: "summary", .. };
    assert(admission::fresh_review_status(reply, true, false) == "valid_summary");
    reply.text.clear();
    assert(admission::fresh_review_status(reply, true, false) == "empty_summary");
    assert(admission::fresh_review_status(reply, false, false) == "provider_failure");
    assert(admission::fresh_review_status(reply, false, true) == "cancelled");
}
