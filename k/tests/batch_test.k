import std;
import json;
import aster_core;

fn plan_batch(raw: const u8[:], plan: batches::Plan&) -> bool {
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let doc, error = json::parse(raw, nodes, strings);
    return error.len == 0 && batches::prepare(doc, plan);
}

fn test_batch_preflight() {
    for raw in [
        """{"invocations":[]}""",
        """{"invocations":{"tool":"read","args":{}}}""",
        """{"invocations":[{"tool":"read","args":{}},{"tool":"BaTCH","args":{}}]}""",
        """{"invocations":[{"tool":"write","args":{},"id":"x"},{"tool":"ls","args":{},"id":"x"}]}""",
        """{"invocations":[{"tool":"write","args":{},"id":" "}]}""",
        """{"invocations":[{"tool":"read","args":{},"step":33}]}""",
        """{"invocations":[{"tool":"read","args":{},"step":1.5}]}""",
        """{"invocations":[{"tool":"read","args":{},"step":0}]}""",
        """{"invocations":[{"tool":"read","args":null}]}""",
        """{"invocations":[{"tool":"read","args":{}}],"max_concurrency":0}""",
        """{"invocations":[{"tool":"read","args":{}}],"max_concurrency":"3"}"""
    ] {
        var bad = batches::Plan { .. };
        assert(!plan_batch(raw, bad));
    }
    var large = str("{\"invocations\":[");
    for i in 33 {
        if i > 0 { large.push(','); }
        large.append("""{"tool":"read","args":{}}""");
    }
    large.append("]}");
    var p = batches::Plan { .. };
    assert(!plan_batch(large, p));
}

fn test_batch_references_are_typed_and_step_scoped() {
    var plan = batches::Plan { .. };
    assert(plan_batch("""{"invocations":[{"tool":"write","step":3,"args":{"data":[{"$ref":"x.output.list.1"},{"$ref":"x.exit_code"},{"$ref":"y.output_lines.0"},{"$ref":"x.tool"}]}},{"id":"x","tool":"read","args":{}},{"tool":"ls","args":{"path":{"$ref":"x.output"}}},{"tool":"read","args":{},"id":"y"}],"max_concurrency":99}""", plan));
    assert(plan.concurrency == 16 && plan.highest == 3);
    assert(batches::resolve_step(plan, 1) == 2);
    assert(plan.entries[2].finished && !plan.entries[2].success);
    batches::complete(plan, 1, true, 0, """{"list":["a",false]}""");
    batches::complete(plan, 3, true, -1, "你好\r\nfoo\n");
    batches::bind_step(plan, 1);
    assert(batches::resolve_step(plan, 2) == 0);
    assert(batches::resolve_step(plan, 3) == 1);
    assert(batches::get(plan.arguments, plan.entries[0].args) == """{"data":[false,0,"你好","read"]}""");
    batches::complete(plan, 0, true, 0, "ok");
    batches::complete(plan, 0, false, 1, "duplicate");
    assert(plan.successes == 3);
    var report: u8[>..] = [];
    assert(batches::render(plan, report));
    assert(find(report, "Retry only failed indices [2]") >= 0 && find(report, "duplicate") < 0);
}

fn test_batch_bad_references_and_failures() {
    var p = batches::Plan { .. };
    assert(plan_batch("""{"invocations":[{"tool":"read","args":{},"id":"x"},{"tool":"write","step":2,"args":{"a":{"$ref":"x.output"}}},{"tool":"read","step":2,"args":{"b":{"$ref":"x.tool","extra":1}}},{"tool":"ls","step":2,"args":{"path":{"$ref":123}}}]}""", p));
    assert(batches::resolve_step(p, 1) == 1);
    batches::complete(p, 0, false, 23, "failed");
    batches::bind_step(p, 1);
    assert(p.bindings.len == 0);
    assert(batches::resolve_step(p, 2) == 0);
    var report: u8[>..] = [];
    assert(!batches::render(p, report) && find(report, "Retry only") < 0);
    assert(policy::parallel_batch(true, 32, 16, false));
    assert(!policy::parallel_batch(false, 7, 2, false));
    assert(!policy::parallel_batch(true, 7, 1, false));
    assert(!policy::parallel_batch(true, 2, 2, true));
}
