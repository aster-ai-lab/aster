import std;
import json;
import aster_core;

fn test_store_roundtrip_calls() {
    let source = """
{"role":"user","content":"query"},{"role":"assistant","content":"checking","tool_calls":[{"type":"function","id":"a","function":{"name":"read","arguments":"{\"file_path\":\"α\"}"}},{"type":"function","id":"b","function":{"name":"ls","arguments":"{}"}}]},{"role":"tool","tool_call_id":"a","content":"one"},{"role":"tool","tool_call_id":"b","content":"two"},{"role":"assistant","content":"done"}
""";
    var shared: u8[>..] = [];
    var answer: u8[>..] = [];
    assert(snapshot::messages(trim(source), shared, answer));
    assert(answer[..] == "done");
    var fields: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let list, err = json::parse(shared, fields, strings);
    assert(err.len == 0);
    guard list else { assert(false); return; }
    var reloaded: u8[>..] = [];
    json::each(list) { msg => assert(store::restore(msg, reloaded)); }
    assert(reloaded[..] == trim(source));
}

fn test_restore_mixed_tool_results() {
    var table: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let doc, err = json::parse("""{"role":"user","content":[{"type":"tool_result","tool_use_id":"x","content":[{"type":"text","text":"r"}]},{"type":"tool_result","tool_use_id":"y","content":"s"},{"type":"text","text":"next"}]}""", table, strings);
    var out: u8[>..] = [];
    assert(err.len == 0 && store::restore(doc, out));
    assert(out[..] == """{"role":"tool","tool_call_id":"x","content":"r"},{"role":"tool","tool_call_id":"y","content":"s"},{"role":"user","content":"next"}""");
    assert(!store::newer("{\"type\":\"model.turn\",\"payload\":{\"text\":\"turn.complete\"}}\n"));
    assert(store::newer("{\"type\":\"turn.complete\"}\n"));
    assert(store::newer("{\"type\":\"compaction.done\"}\n"));
}

fn test_interrupted_prompt_requires_empty_text() {
    for input, i in ["""[{"type":"text","text":""}]""", """[{"type":"text","text":"new"}]""", """[{"type":"image","mimeType":"image/png","data":"YQ=="}]"""] {
        var nodes: json::Node[>..] = [];
        var buf: u8[>..] = [];
        var text: u8[>..] = [];
        var msg: u8[>..] = [];
        let prompt, err = json::parse(input, nodes, buf);
        assert(err.len == 0);
        assert(agent::convert_prompt(prompt, text, msg, true) == (i == 0));
    }
}
