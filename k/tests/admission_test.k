import aster_core;

fn test_fresh_review_validation_rejects_non_summary_replies() {
    var reply = model::Completion { text: "summary", .. };
    assert(admission::fresh_review_valid(reply));

    reply.text.clear();
    assert(!admission::fresh_review_valid(reply));

    reply.text.append("summary");
    reply.calls.push(model::Call { name: "bash", .. });
    assert(!admission::fresh_review_valid(reply));

    reply.calls.clear();
    reply.invalid_name = true;
    assert(!admission::fresh_review_valid(reply));
}
