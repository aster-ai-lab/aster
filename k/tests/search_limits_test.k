import std;
import json;
import aster_core;

fn limits_check(input: const u8[:], expected: const u8[:]) {
    var nodes: json::Node[>..] = [];
    var bytes: u8[>..] = [];
    let args, error = json::parse(input, nodes, bytes);
    assert(error.len == 0);
    var out: u8[>..] = [];
    assert(webtool::search_budget(args, out) == (expected.len == 0));
    if expected.len == 0 { assert(out.len == 0); return; }
    let want = str("Invalid arguments for tool 'web_search': ", expected, " [permanent - change the arguments before retrying]");
    assert(out[..] == want[..]);
}

fn test_search_limits_are_inclusive_and_optional() {
    limits_check("""{"query":"test"}""", "");
    limits_check("""{"query":"test","timeout":1,"limit":1,"full_text_bytes":512}""", "");
    limits_check("""{"query":"test","timeout":60,"limit":50,"full_text_bytes":32768}""", "");
    limits_check("""{"query":"test","limit":51}""", "/limit: 51 is greater than the maximum of 50");
    limits_check("""{"query":"test","timeout":61}""", "/timeout: 61 is greater than the maximum of 60");
}

fn test_search_limits_order_does_not_depend_on_json_order() {
    limits_check("""{"full_text_bytes":7,"timeout":61,"query":"test","limit":51}""",
        "/limit: 51 is greater than the maximum of 50; /timeout: 61 is greater than the maximum of 60; /full_text_bytes: 7 is less than the minimum of 512");
    limits_check("""{"timeout":false,"limit":"private"}""",
        """/limit: <string> is not of type "integer"; /timeout: false is not of type "integer" """.trim());
}
