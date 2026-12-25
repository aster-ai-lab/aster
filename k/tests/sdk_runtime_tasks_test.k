import std;
import os;
import sync;
import channel;
import json;
import aster_core;
import aster_sdk;
import aster_packages;
import .sdk_fixture;

const TOOL = "use_tool_research_convert_0123456789abcdef";
const SNAPSHOT = "sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc";
const PROJECTION = """{"toolName":"use_tool_research_convert_0123456789abcdef","surfaceId":"convert","command":"acme-convert","jsonOutput":true,"timeoutMs":5000,"scope":{"kind":"workspace","id":"workspace:fixture"},"lifecycleIdentity":{"packageId":"acme/research","packageDigest":"sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","manifestDigest":"sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","generation":7},"providerId":"test-runtime"}""";
const SUCCESS = """{"schema":"aster.code.use-runtime-task-result.v1","packageId":"acme/research","surfaceId":"convert","lifecycleGeneration":7,"providerId":"test-runtime","exitCode":0,"stdout":"{\"answer\":7}","stderr":"","truncated":false}""";

thread_fn dispatch(inbox: channel::Channel<packages::Invocation>) {
    loop {
        let event, status = packages::receive(inbox);
        if status < 0 { return; }
        if status == 0 { sleep_ms(1); continue; }
        assert(event.kind == packages::RUNTIME_TASK && event.tool == TOOL);
        var table: json::Node[>..] = [];
        var bytes: u8[>..] = [];
        let request, issue = json::parse(event.payload, table, bytes);
        assert(issue.len == 0 && value::text(request, "schema") == packages::TASK_REQUEST);
        assert(value::encode(json::member(request, "projection"))[..] == PROJECTION);
        assert(value::encode(json::member(request, "argv"))[..] == """["--input","two words","$HOME"]""");
        assert(value::number(request, "deadlineAtMs") > time_ns() / 1000000);
        assert(ends_with(value::text(request, "invocationId"), "-invocation"));
        assert(ends_with(value::text(request, "requestId"), "-request"));
        assert(packages::reply(event, SUCCESS));
        return;
    }
}

fn test_sdk_use_dispatch_is_bounded_authorized_and_lineage_checked() {
    var app = sdk::Agent { .. };
    var dir: u8[>..] = [];
    let id = local_sdk(app, dir);
    defer os::remove_dir_all(dir);
    let inbox = packages::open_inbox(2);
    defer channel::release(inbox);
    let port = packages::Endpoint { inbox: inbox, name: "test-runtime", timeout_ms: 3000 };
    assert(!sdk::offered(app, id, TOOL));
    let list = str("[", PROJECTION, "]");
    assert(sdk::set_use_runtime_tasks(app, id, port, SNAPSHOT, list));
    assert(sdk::offered(app, id, TOOL) && sdk::offered(app, id, "read"));
    assert(!sdk::set_use_runtime_tasks(app, id, port, SNAPSHOT, str("[", PROJECTION, ",", PROJECTION, "]")));
    assert(!sdk::set_use_runtime_tasks(app, id, port, "bad", list));
    assert(sdk::offered(app, id, TOOL));
    let other = sdk::session(app);
    assert(!sdk::offered(app, other, TOOL));
    for i in 4 {
        let bad = ["""{"args":[]}""", """{"argv":[""]}""", """{"argv":["bad\u0000value"]}""", """{"argv":null}"""][i];
        var ignored: u8[>..] = [];
        assert(!sdk::tool(app, id, TOOL, bad, ignored));
    }
    let _, none = packages::receive(inbox);
    assert(none == 0);
    assert(sdk::governed_tool(app, id, TOOL, "{}"));
    var refused = false;
    while app.sessions[id].active {
        let event, ready = sdk::stream(app);
        if ready && event.kind == agent::REQUEST { refused = sdk::confirm_tool_use(app, id, event.key, false); }
    }
    let _, skipped = packages::receive(inbox);
    assert(refused && skipped == 0);
    let worker = thread_spawn(dispatch, inbox);
    var output: u8[>..] = [];
    let ok = sdk::tool(app, id, TOOL, """{"argv":["--input","two words","$HOME"]}""", output);
    channel::close(inbox);
    thread_wait(worker);
    assert(ok && find(output[..], "\"answer\":7") >= 0);
    assert(sdk::set_use_runtime_tasks(app, id, port, "", "[]"));
    assert(!sdk::offered(app, id, TOOL));
    sdk::close(app);
}

fn test_sdk_use_result_rejects_generation_provider_exit_and_invalid_json() {
    let inbox = packages::open_inbox(2);
    defer channel::release(inbox);
    let port = packages::Endpoint { inbox: inbox, name: "test-runtime", .. };
    var list: packages::Projection[>..] = [];
    assert(packages::project(port, SNAPSHOT, PROJECTION, list));
    for projection in list {
        for field in ["\"lifecycleGeneration\":7", "test-runtime", "\"exitCode\":0", "convert", "answer"] {
            let at = find(SUCCESS, field);
            assert(at >= 0);
            let replacement = if field == "\"lifecycleGeneration\":7" { "\"lifecycleGeneration\":8" }
                else if field == "\"exitCode\":0" { "\"exitCode\":1" } else if field == "answer" { "\\\\uZZZZ" } else { "other" };
            let drift = str(SUCCESS[..at], replacement, SUCCESS[at + field.len..]);
            var output: u8[>..] = [];
            var receipt: u8[>..] = [];
            assert(!packages::task_output(projection, drift, output, receipt) && receipt.len == 0 && output.len == 0);
        }
    }
}
