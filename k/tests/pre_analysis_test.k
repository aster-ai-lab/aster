import std;
import json;
import aster_core;

fn proposed(steps: const u8[:], event: u8[>..]&) -> bool {
    let model = str("""{"intent":"Chat","requires_planning":true,"goal":{"description":"Read the specification","success_criteria":["Cite the version"]},"execution_plan":{"complexity":"Simple","steps":[""", steps, "]}}");
    return pre_analysis::entries(model, event);
}

fn test_advisory_schema_and_projection() {
    var nodes: json::Node[>..] = [];
    var content: u8[>..] = [];
    let schema, err = json::parse(pre_analysis::FORMAT, nodes, content);
    assert(err.len == 0 && value::text(schema, "type") == "object");
    var result: u8[>..] = [];
    assert(proposed("""
        {"id":"s1","description":"Read \"spec\"","success_criteria":"Spec is open","status":"completed","tool":"bash"},
        {"id":"s2","description":"Check version","success_criteria":"Version known","dependencies":["s1"]}
        """, result));
    assert(result[..] == """{"sessionUpdate":"plan","entries":[{"content":"Read \"spec\"","priority":"medium","status":"pending","_meta":{"id":"s1"}},{"content":"Check version","priority":"medium","status":"pending","_meta":{"id":"s2"}}]}""");
}

fn test_invalid_analysis_never_publishes_a_partial_checklist() {
    var event: u8[>..] = [];
    assert(!pre_analysis::entries("", event));
    assert(!pre_analysis::entries("{}", event));
    assert(!proposed("", event));
    assert(!proposed("""{"id":"first","description":"no success condition"}""", event));
    assert(!proposed("""{"id":"first","content":"hidden","description":" ","success_criteria":"ok"}""", event));
    assert(!proposed("""{"id":"x","description":"X","success_criteria":"X","dependencies":["missing"]}""", event));
    assert(!proposed("""
        {"id":"x","description":"X","success_criteria":"X"},
        {"id":"x","description":"Y","success_criteria":"Y"}
        """, event));
    assert(!proposed("""
        {"id":"x","description":"X","success_criteria":"X","dependencies":["y"]},
        {"id":"y","description":"Y","success_criteria":"Y","dependencies":["x"]}
        """, event));
    var too_many: u8[>..] = [];
    for i in 6 {
        if i > 0 { too_many.push(','); }
        format(too_many, "{\"id\":\"s", i, "\",\"description\":\"Step ", i, "\",\"success_criteria\":\"OK\"}");
    }
    assert(!proposed(too_many, event));
    assert(event.len == 0);
}
