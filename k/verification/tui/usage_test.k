import std;
import os;
import json;
import aster_json;
import aster_core.config_paths;
import aster_cli.usage;

fn project_usage(dir: const u8[:], raw: const u8[:]) -> bool {
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let result, problem = json::parse(raw, nodes, strings);
    assert(problem.len == 0);
    return usage::persist(dir, "session-x", result);
}

fn test_headless_usage_appends_one_turn_per_prompt() {
    var dir: u8[>..] = [];
    assert(os::create_temp_dir("aster usage 会话-", dir));
    defer { os::remove_dir_all(dir); }
    let file = config::join_path(dir, "usage.json");
    assert(project_usage(dir, "{}") && stat_kind(file, false) == 0);
    let reply = """{"_meta":{"usage":{"inputTokens":17,"outputTokens":5,"totalTokens":22,"cachedReadTokens":7,"modelCalls":2,"numTurns":2,"costIsPartial":true,"usageIsIncomplete":true}}}""";
    assert(project_usage(dir, reply) && project_usage(dir, reply));
    var raw: u8[>..] = [];
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    assert(read_file(file, raw));
    let doc, problem = json::parse(raw, nodes, strings);
    assert(problem.len == 0 && value::text(doc, "sessionId") == "session-x");
    let total = json::member(doc, "session");
    assert(value::number(total, "inputTokens") == 34 && value::number(total, "cachedReadTokens") == 14);
    assert(value::number(total, "totalTokens") == 44 && value::number(total, "modelCalls") == 4);
    assert(value::number(total, "turnCount") == 2 && !json::member(total, "costUsdTicks"));
    assert(value::flag(total, "costIsPartial") && value::flag(total, "usageIsIncomplete"));
    let turns = json::member(doc, "turns");
    assert(value::is_array(turns));
    var count = 0;
    if turns {
        json::each(turns) { entry =>
            count++;
            assert(value::number(entry, "turnNumber") == count && value::number(entry, "totalTokens") == 22);
            assert(value::number(entry, "turnCount") == 1 && value::text(entry, "endedAt").len > 0);
        }
    }
    assert(count == 2);
}

fn test_headless_usage_merges_models_and_costs() {
    var dir: u8[>..] = [];
    assert(os::create_temp_dir("aster-usage-", dir));
    defer { os::remove_dir_all(dir); }
    let file = config::join_path(dir, "usage.json");
    assert(project_usage(dir, """{"_meta":{"usage":{"modelCalls":2,"costUsdTicks":12,"modelUsage":{"first":{"modelCalls":1,"totalTokens":8},"second":{"modelCalls":1,"totalTokens":8}}}}}"""));
    assert(project_usage(dir, """{"_meta":{"usage":{"modelCalls":1,"costUsdTicks":15,"modelUsage":{"first":{"modelCalls":1,"totalTokens":2}}}}}"""));
    var raw: u8[>..] = [];
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    assert(read_file(file, raw));
    let doc, problem = json::parse(raw, nodes, strings);
    let total = json::member(doc, "session");
    assert(problem.len == 0 && value::number(total, "costUsdTicks") == 27 && value::text(total, "primaryModelId") == "first");
    let models = json::member(total, "modelUsage");
    assert(value::number(json::member(models, "first"), "totalTokens") == 10);
    assert(value::number(json::member(models, "second"), "totalTokens") == 8);
    let turns = json::member(doc, "turns");
    if turns { assert(value::text(turns.first, "primaryModelId") == "second"); }
}

fn test_headless_usage_preserves_unreadable_or_foreign_records() {
    var dir: u8[>..] = [];
    assert(os::create_temp_dir("aster-usage-", dir));
    defer { os::remove_dir_all(dir); }
    let file = config::join_path(dir, "usage.json");
    for original in ["{", """{"sessionId":"other"}""", """{"session":{"inputTokens":-1}}"""] {
        assert(write_file(file, original));
        assert(!project_usage(dir, """{"_meta":{"usage":{"inputTokens":1}}}"""));
        var after: u8[>..] = [];
        assert(read_file(file, after) && after[..] == original);
    }
    assert(write_file(file, "{}"));
    assert(!project_usage(dir, """{"_meta":{"usage":{"inputTokens":"5"}}}"""));
    var after: u8[>..] = [];
    assert(read_file(file, after) && after[..] == "{}");
}
