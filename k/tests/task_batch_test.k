import std;
import json;
import sync;
import channel;
import crypto;
import aster_core;

fn task_admitted(input: const u8[:]) -> bool {
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let root, error = json::parse(input, nodes, strings);
    var batch = agent::Batch { .. };
    return error.len == 0 && agent::valid_batch(root, json::member(root, "tasks"), batch);
}

fn test_task_prefix_selection_is_per_branch() {
    let messages = """{"role":"user","content":"本轮内容"}""";
    var digest = str("sha256:");
    crypto::sha256_hex(messages, digest);
    let source = agent::TaskPrefix { messages: messages, digest: digest[..], scope: "s_2" };
    for mode in ["", ",\"context_mode\":\"isolated\"", ",\"context_mode\":\"prefix_fork\""] {
        var nodes: json::Node[>..] = [];
        var text: u8[>..] = [];
        let raw = str("{\"prompt\":\"check\"", mode, "}");
        let task, issue = json::parse(raw, nodes, text);
        assert(issue.len == 0);
        let selected = agent::inherited(task, source);
        let prompt = agent::child_prompt(task, selected);
        if value::text(task, "context_mode") == "prefix_fork" {
            assert(selected.messages == messages && selected.digest == digest[..]);
            assert(prompt[..] == str("[Forked subtask from parent scope s_2; parent prefix ", digest[..], "]\ncheck")[..]);
        } else {
            assert(selected.messages.len == 0 && selected.digest.len == 0 && selected.scope.len == 0);
            assert(prompt[..] == "check");
        }
    }
    assert(!task_admitted("""{"tasks":[{"agent":"explore","description":"A","prompt":"q","context_mode":"other"}]}"""));
}

fn test_task_batch_validates_every_branch_before_start() {
    let task = """{"agent":"explore","description":"Alpha","prompt":"one"}""";
    let detached = """{"agent":"review","description":"Bravo","prompt":"two","background":true}""";
    let other = """{"agent":"plan","description":"Bravo","prompt":"three","output_schema":{"type":"object"}}""";
    assert(task_admitted(str("{\"tasks\":[", detached, "]}")));
    assert(task_admitted(str("{\"tasks\":[", task, ",", other, "],\"min_success_count\":2,\"allow_partial_failure\":true}")));
    assert(!task_admitted(str("{\"tasks\":[", task, ",", detached, "]}")));
    assert(!task_admitted(str("{\"tasks\":[", other, ",", other, "]}")));
    assert(!task_admitted(str("{\"tasks\":[", detached, "],\"timeout_ms\":7}")));
    for option in ["\"min_success_count\":1","\"allow_partial_failure\":1","\"timeout_ms\":0","\"timeout_ms\":0.1",
            "\"min_success_count\":2,\"allow_partial_failure\":true","\"min_success_count\":0,\"allow_partial_failure\":true"] {
        assert(!task_admitted(str("{\"tasks\":[", task, "],", option, "}")));
    }
    for extension in ["\"max_steps\":0", "\"output_schema\":{\"type\":\"typo\"}", "\"background\":\"false\""] {
        assert(!task_admitted(str("{\"tasks\":[{\"agent\":\"explore\",\"description\":\"A\",\"prompt\":\"q\",", extension, "}]}")));
    }
    var list = str("{\"tasks\":[");
    for i in 33 {
        if i > 0 { list.push(','); }
        format(list, "{\"agent\":\"general\",\"description\":\"X\",\"prompt\":\"job ", i, "\"}");
        assert(task_admitted(str(list[..], "]}")) == (i < 32));
    }
}

fn add_child(rows: taskview::State[>..]&, parent: const u8[:], uid: const u8[:], name: const u8[:]) {
    taskview::observe(rows, parent, str("{\"sessionUpdate\":\"subagent_spawned\",\"subagent_type\":\"explore\",\"subagent_id\":\"",
        uid, "\",\"child_session_id\":\"child-", uid, "\",\"description\":\"", name, "\",\"startedAt\":100}"));
}

fn test_task_query_scoped_exact_then_unique_live_then_unique_closed() {
    var rows: taskview::State[>..] = [];
    add_child(rows, "one", "a", "same");
    add_child(rows, "two", "b", "same");
    taskview::observe(rows, "one", """{"sessionUpdate":"subagent_spawned","subagent_type":"local_bash","subagent_id":"shell","description":"same"}""");
    assert(taskview::resolve(rows, "one", "same") == 0);
    assert(taskview::resolve(rows, "one", "b") == -1);
    assert(taskview::resolve(rows, "one", "shell") == -1);
    assert(taskview::resolve(rows, "two", "same") == 1);
    add_child(rows, "one", "c", "same");
    assert(taskview::resolve(rows, "one", "same") == -2);
    taskview::observe(rows, "one", """{"sessionUpdate":"subagent_finished","subagent_id":"a","status":"completed","duration_ms":55,"output":"ok"}""");
    assert(taskview::resolve(rows, "one", "same") == 3);
    assert(taskview::resolve(rows, "one", "a") == 0);
    rows[3].cancelled = true;
    assert(taskview::resolve(rows, "one", "same") == -2);
    assert(find(taskview::snapshot(rows[3]), "\"status\":\"cancelled\"") > 0);
    assert(find(taskview::snapshot(rows[0]), "\"output\":\"ok\"") > 0);
    add_child(rows, "one", "same", "different");
    assert(taskview::resolve(rows, "one", "same") == 4);
}

fn test_task_settlement_keeps_failed_branch_usage() {
    let ch = channel::open_bytes(1);
    defer channel::release(ch);
    var usage = agent::Usage { calls: 3, input: 450, .. };
    agent::settle(ch, false, "timeout", agent::Usage { calls: 2, input: 87, output: 22, cached: 40, incomplete: true, .. });
    var encoded: u8[>..] = [];
    var out: u8[>..] = [];
    assert(channel::try_recv(ch, encoded) == 1 && channel::len(ch) == 0);
    assert(!agent::consume(encoded, usage, out));
    assert(out[..] == "timeout" && usage.input == 537 && usage.output == 22 && usage.calls == 5);
    assert(usage.cached == 40 && usage.incomplete);
    assert(policy::child_batch_ok(2, 1, true, 1, false));
    assert(!policy::child_batch_ok(2, 1, false, 0, false));
    assert(!policy::child_batch_ok(2, 2, true, 1, true));
}
