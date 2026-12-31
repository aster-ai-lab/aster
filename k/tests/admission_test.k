import aster_core;

fn test_fresh_review_validation_rejects_non_summary_replies() {
    var reply = model::Completion { text: "summary", .. };
    assert(admission::fresh_review_valid(reply));
    assert(admission::fresh_review_status(reply, true, false) == "valid_summary");

    reply.text.clear();
    assert(!admission::fresh_review_valid(reply));
    assert(admission::fresh_review_status(reply, true, false) == "empty_summary");

    reply.text.append("summary");
    reply.calls.push(model::Call { name: "bash", .. });
    assert(!admission::fresh_review_valid(reply));
    assert(admission::fresh_review_status(reply, true, false) == "tool_call");

    reply.calls.clear();
    reply.invalid_name = true;
    assert(!admission::fresh_review_valid(reply));
    assert(admission::fresh_review_status(reply, true, false) == "invalid_tool_name");
    reply.invalid_name = false;
    for _ in 65537 { reply.text.push('x'); }
    assert(admission::fresh_review_status(reply, true, false) == "oversized_summary");
    assert(admission::fresh_review_status(reply, false, false) == "provider_failure");
    assert(admission::fresh_review_status(reply, false, true) == "cancelled");
}
