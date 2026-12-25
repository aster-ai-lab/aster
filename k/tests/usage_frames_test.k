import std;
import aster_core;

fn test_messages_late_input_and_cache() {
    var reply = model::Completion { .. };
    assert(model::delta(reply, -1, """{"type":"message_start","message":{"usage":{"input_tokens":0,"output_tokens":0}}}"""));
    assert(model::delta(reply, -1, """{"type":"message_delta","usage":{"input_tokens":20,"cache_read_input_tokens":70,"cache_creation_input_tokens":10,"output_tokens":4}}"""));
    assert(reply.has_usage && reply.input == 100 && reply.output == 4 && reply.has_cache && reply.has_write);
    assert(model::delta(reply, -1, """{"type":"message_delta","usage":{"output_tokens":8}}"""));
    assert(model::delta(reply, -1, """{"type":"message_delta","usage":{"cache_read_input_tokens":71,"output_tokens":8}}"""));
    assert(reply.input == 101 && reply.output == 8 && reply.cached == 71 && reply.cache_written == 10);
    var totals = agent::Usage { .. };
    model::account(reply, totals);
    assert(totals.input == 101 && totals.output == 8 && totals.calls == 1 && totals.cached == 71 && totals.cache_written == 10);
}

fn test_chat_partial_updates_and_reset() {
    var reply = model::Completion { .. };
    assert(model::delta(reply, -1, """{"choices":[],"usage":{"prompt_tokens":20,"prompt_tokens_details":{"cached_tokens":10,"cache_write_tokens":5}}}"""));
    assert(!reply.has_usage);
    assert(model::delta(reply, -1, """{"choices":[],"usage":{"completion_tokens":2}}"""));
    assert(reply.has_usage && reply.input == 20 && reply.output == 2 && reply.cache_written == 5 && reply.cached == 10);
    assert(model::delta(reply, -1, """{"choices":[],"usage":{"prompt_tokens_details":{"cached_tokens":null}}}"""));
    assert(!reply.has_cache && reply.has_write && reply.cached == 0 && reply.input == 20);
    assert(model::delta(reply, -1, """{"choices":[],"usage":{"cached_tokens":0}}"""));
    assert(reply.has_cache && reply.cached == 0);
    model::reset_completion(reply);
    assert(model::delta(reply, -1, """{"usage":{"completion_tokens":1}}"""));
    assert(!reply.has_usage && !reply.has_cache && !reply.has_write && reply.input == 0);
}

fn test_responses_nested_cache_counts() {
    var reply = model::Completion { .. };
    assert(model::delta(reply, -1, """{"type":"response.completed","response":{"usage":{"input_tokens":80,"output_tokens":7,"input_tokens_details":{"cached_tokens":45,"cache_write_tokens":15}}}}"""));
    assert(reply.input == 80 && reply.output == 7 && reply.cached == 45 && reply.cache_written == 15);
}

fn test_usage_rejects_partial_corruption_atomically() {
    var reply = model::Completion { .. };
    assert(model::delta(reply, -1, """{"usage":{"prompt_tokens":20,"completion_tokens":4,"cached_tokens":10}}"""));
    for packet in [
        """{"usage":{"prompt_tokens":21,"completion_tokens":3}}""",
        """{"usage":{"prompt_tokens":19,"completion_tokens":7}}""",
        """{"usage":{"completion_tokens":5,"cached_tokens":9}}""",
        """{"usage":{"completion_tokens":6,"prompt_tokens_details":{"cached_tokens":12,"cache_write_tokens":9}}}""",
        """{"usage":{"completion_tokens":6,"prompt_tokens_details":"invalid"}}""",
        """{"usage":{"completion_tokens":-1}}""",
        """{"usage":{"completion_tokens":true}}""",
        """{"usage":{"completion_tokens":1000000001}}"""
    ] {
        assert(!model::delta(reply, -1, packet));
        assert(reply.input == 20 && reply.output == 4 && reply.cached == 10 && !reply.has_write && reply.has_usage);
    }
}

fn test_usage_limits_include_separate_cache() {
    assert(policy::usage_total_separate(999999998, 1, 1) == 1000000000);
    assert(policy::usage_total_separate(999999999, 1, 1) == -1);
    assert(policy::usage_total_inclusive(3, 1, 2) == 3);
    assert(policy::usage_total_inclusive(2, 1, 2) == -1);
    assert(!policy::cumulative_valid(8, 7) && policy::cumulative_valid(8, -1));
}
