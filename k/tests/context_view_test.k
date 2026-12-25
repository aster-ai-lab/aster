import std;
import json;
import aster_core;

fn test_usage_patch_keeps_other_receipts_byte_exact() {
    let before = """{"session" : { "id":"ABC","nested":{"total_usage":7},"total_usage" """;
    let after = """, "messages":[] }, "run_records":[{"ratio":1.23e-7,"total_usage":{"x":1}}]}""";
    let original = str(before[..before.len-1], " : {\"prompt_tokens\":9}", after);
    var merged = agent::Usage { input: 9, output: 4, .. };
    let delta = agent::Usage { input: 6, output: 3, cached: 5, cache_reports: 1, .. };
    assert(snapshot::merge_counters(merged, delta));
    assert(merged.input == 15 && merged.output == 7 && merged.cached == 5);
    var updated: u8[>..] = [];
    assert(snapshot::replace_usage(original, merged, updated));
    assert(updated[..] == str(before[..before.len-1], ":", snapshot::usage(merged)[..], after)[..]);
    assert(!snapshot::merge_counters(merged, agent::Usage { input: 1, output: 1000000000000000, .. }));
    assert(merged.input == 15 && merged.output == 7 && merged.cached == 5);
    assert(!snapshot::merge_counters(merged, agent::Usage { cached: -1, .. }));
}

fn test_usage_patch_rejects_missing_duplicate_or_corrupt_receipts() {
    for invalid in ["", "{}", """{"total_usage":{}}""", """{"session":{"nested":{"total_usage":{}}}}""",
                 """{"session":{"total_usage":{},"total_usage":{}}}""",
                 """{"session":{"total_usage":{}},"session":{"total_usage":{}}}""",
                 """{"session":{"total_usage":{}}"""] {
        var updated: u8[>..] = [];
        assert(!snapshot::replace_usage(invalid, agent::Usage { .. }, updated));
    }
}

fn test_cost_counts_observations_and_only_marks_identical_full_calls() {
    let call = """{"type":"model.turn","payload":{"kind":"tool","call":{"id":"a","name":"read","args":{"path":"X"}},"also":[{"id":"b","name":"read","args":{"path":"Y"}}]}}""";
    let first = """{"type":"tool.result","payload":{"receipt":{"output":"{\"kind\":\"aster.fact_tool_result\",\"text\":\"你好\"}"}}}""";
    let second = """{"type":"tool.result","payload":{"output":"你好"}}""";
    let repeated = """{"type":"tool.result","payload":{"output":"你好\n\n[aster host: `read` returned byte-identical output for identical arguments]"}}""";
    let note = "\n\n[aster host: `read` returned byte-identical output for identical arguments]";
    let raw = str(call, "\n", first, "\n", second, "\n", call, "\n", repeated, "\n");
    var rows = contextview::Results { .. };
    assert(contextview::collect(rows, raw));
    var view: u8[>..] = [];
    contextview::render(rows, view);
    assert(starts_with(view[..], str("\nResults: 3 tool results, ", 18 + note.len, " bytes; 1 repeated (", 6 + note.len, " bytes)")));
    assert(ends_with(view[..], " B  read (a)\n          6 B  read (a)\n          6 B  read (b)"));
    assert(find(view[..], "你好") < 0);
    var bogus = contextview::Results { .. };
    assert(!contextview::collect(bogus, raw[..raw.len-1]));
}

fn test_cost_heaviest_is_stable_capped_and_bounded() {
    var rows = contextview::Results { .. };
    for i in 8 { assert(contextview::weigh(rows, "12345678"[..i])); }
    var view: u8[>..] = [];
    contextview::render(rows, view);
    assert(view[..] == "\nResults: 8 tool results, 28 bytes; 0 repeated (0 bytes)\n          7 B   ()\n          6 B   ()\n          5 B   ()\n          4 B   ()\n          3 B   ()");
}

fn test_catalog_order_and_local_commands() {
    let items = """[{"name":"mcp__b__alpha"},{"name":"z"},{"name":"mcp__a__c"},{"name":"A"},{"name":"mcp__a__b"}]""";
    assert(commands::listing(items, false)[..] == "Tools: 5 total\n\nBuiltin (2):\n  • A\n  • z\n\nMCP (3):\n  • mcp__a__b\n  • mcp__a__c\n  • mcp__b__alpha");
    assert(commands::listing(items, true)[..] == "MCP: 2 server(s), 3 tool(s)\n\n  a (2 tools)\n    • b\n    • c\n  b (1 tools)\n    • alpha");
    let command, input = commands::parts("  /tools\t /tmp/a  ");
    assert(command == "/tools" && input == "/tmp/a");
    assert(commands::local("/unknown") && !commands::local("/tmp/a") && !commands::local("/"));
}

fn test_cache_zero_is_distinct_from_absent_in_snapshot_and_aggregate() {
    var reply = model::Completion { .. };
    var totals = agent::Usage { .. };
    assert(model::delta(reply, -1, """{"choices":[],"usage":{"prompt_tokens":100,"completion_tokens":1}}"""));
    model::account(reply, totals);
    assert(totals.cache_reports == 0 && find(snapshot::usage(totals)[..], "\"cache_read_tokens\":null") >= 0);
    model::reset_completion(reply);
    assert(model::delta(reply, -1, """{"choices":[],"usage":{"prompt_tokens":10,"completion_tokens":1,"prompt_tokens_details":{"cached_tokens":0}}}"""));
    model::account(reply, totals);
    assert(totals.cache_reports == 1 && find(snapshot::usage(totals)[..], "\"cache_read_tokens\":0") >= 0);
    model::reset_completion(reply);
    assert(model::delta(reply, -1, """{"type":"message_start","message":{"usage":{"input_tokens":20,"cache_read_input_tokens":8,"cache_creation_input_tokens":2,"output_tokens":1}}}"""));
    assert(model::delta(reply, -1, """{"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":7}}"""));
    model::account(reply, totals);
    assert(totals.input == 140 && totals.output == 9 && totals.cached == 8 && totals.cache_written == 2);
    var restored = agent::Usage { .. };
    let raw = str("{\"total_usage\":", snapshot::usage(totals)[..], "}");
    var nodes: json::Node[>..] = [];
    var text: u8[>..] = [];
    let node, err = json::parse(raw, nodes, text);
    assert(err.len == 0 && snapshot::read_usage(node, restored));
    assert(restored.input == 140 && restored.output == 9 && restored.cached == 8 && restored.cache_written == 2);
    assert(restored.cache_reports == 1 && restored.write_reports == 1);
    model::reset_completion(reply);
    assert(!model::delta(reply, -1, """{"choices":[],"usage":{"prompt_tokens":1,"completion_tokens":0,"cached_tokens":20}}"""));
}
