import aster_core;
import std;

fn test_truncated_tool_is_never_executed() {
    var reply = model::Completion { .. };
    assert(model::delta(reply, -1, """{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"first","function":{"name":"read","arguments":"{\"file_path\":\"file\"}"}}]}}]}"""));
    assert(!model::complete(reply));
    assert(!model::delta(reply, -1, "[DONE]"));
    assert(!model::complete(reply));
}

fn test_interleaved_tools() {
    var reply = model::Completion { .. };
    assert(model::delta(reply, -1, """{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"a","function":{"name":"read","arguments":"{\"file_path\":"}},{"index":1,"id":"b","function":{"name":"ls","arguments":"{"}}]}}]}"""));
    assert(model::delta(reply, -1, """{"choices":[{"delta":{"tool_calls":[{"index":1,"function":{"arguments":"}"}},{"index":0,"function":{"arguments":"\"f\"}"}}]},"finish_reason":"tool_calls"}]}"""));
    assert(model::complete(reply));
    assert(model::arguments(reply, 0)[..] == """{"file_path":"f"}""");
    assert(model::arguments(reply, 1)[..] == "{}");
}

fn test_duplicate_id() {
    var reply = model::Completion { .. };
    assert(model::fragment(reply, 0, "dup", "read", "{}", ""));
    assert(model::fragment(reply, 1, "dup", "ls", "{}", ""));
    reply.terminal = true;
    assert(!model::complete(reply));
}

fn test_untrusted_index() {
    var reply = model::Completion { .. };
    assert(!model::fragment(reply, -1, "a", "bash", "", ""));
    assert(!model::fragment(reply, 9223372036854775807, "b", "bash", "", ""));
}

fn test_responses_api() {
    var reply = model::Completion { .. };
    assert(model::delta(reply, -1, """{"type":"response.output_item.added","item":{"type":"function_call","id":"i","call_id":"c","name":"read","arguments":""}}"""));
    assert(model::delta(reply, -1, """{"type":"response.function_call_arguments.delta","item_id":"i","delta":"{\"file_path\":\"f\"}"}"""));
    assert(model::delta(reply, -1, """{"type":"response.completed","response":{"usage":{"input_tokens":12,"output_tokens":8}}}"""));
    assert(model::complete(reply));
    assert(reply.calls[0].id[..] == "c");
    assert(reply.input == 12 && reply.output == 8);
}
