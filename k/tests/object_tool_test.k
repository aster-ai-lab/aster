import std;
import json;
import sync;
import aster_core;

fn accepts_generation(raw: const u8[:]) -> bool {
    var nodes: json::Node[>..] = [];
    var data: u8[>..] = [];
    let args, issue = json::parse(raw, nodes, data);
    return issue.len == 0 && object_tool::valid(args, value::encode(json::member(args, "schema")));
}

fn test_generate_object_closed_input_and_bounded_options() {
    for mode in ["auto","prompt","tool","strict","json"] {
        let input = str("{\"schema\":{\"type\":\"array\"},\"prompt\":\"n\",\"schema_name\":\"R-a_7\",\"mode\":\"", mode, "\",\"max_repair_attempts\":5,\"timeout_ms\":600000}");
        assert(accepts_generation(input));
    }
    for request in ["""{"schema":{},"prompt":" "}""", """{"schema":{"type":"invalid"},"prompt":"ok"}""",
        """{"schema":{},"prompt":"x","schema_name":"x*"}""", """{"schema":[],"prompt":"x"}""",
        """{"schema":{},"prompt":"x","max_repair_attempts":6}""", """{"schema":{},"prompt":"x","timeout_ms":999}""",
        """{"schema":{},"prompt":"x","timeout_ms":null}""", """{"schema":{},"prompt":"x","mode":"direct"}""",
        """{"schema":{},"prompt":"x","include_raw_text":1}""", """{"schema":{},"prompt":"x","model":"other"}"""] {
        assert(!accepts_generation(request));
    }
    assert(object_tool::depth_ok("""{"description":"[\\\"]}"}"""));
    var deep: u8[>..] = [];
    deep.resize(33, '[');
    assert(!object_tool::depth_ok(deep));
}

fn test_generation_cancellation_never_cancels_a_parent() {
    for stop in [false,true] {
        let parent = sync::cancel_token_new();
        let child = sync::cancel_token_new();
        let watcher = thread_spawn(object_tool::limit, parent, child, if stop { 5000 } else { 5 });
        if stop { sync::cancel_token_cancel(parent); }
        thread_wait(watcher);
        assert(sync::cancel_token_is_canceled(child));
        assert(sync::cancel_token_is_canceled(parent) == stop);
        sync::cancel_token_release(parent);
        sync::cancel_token_release(child);
    }
}
