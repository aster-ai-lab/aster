import std;
import os;
import json;
import aster_core;
import aster_sdk;

import .sdk_fixture;

fn test_sdk_local_tools_do_not_create_messages() {
    var app = sdk::Agent { .. };
    var dir: u8[>..] = [];
    let id = local_sdk(app, dir);
    defer os::remove_dir_all(dir);
    var result: u8[>..] = [];
    let sid = app.sessions[id].session;
    assert(sdk::offered(app, id, "read") && sdk::offered(app, id, "write"));
    assert(!sdk::offered(app, id, "not_registered"));
    assert(sdk::write_file(app, id, "sample.txt", "blue\nsky\n", result));
    assert(sdk::edit_file(app, id, "sample.txt", "blue", "green", false, result));
    result.clear();
    assert(sdk::read_file(app, id, "sample.txt", result, 0, 1));
    assert(find(result[..], "green") >= 0 && find(result[..], "sky") < 0);
    result.clear();
    assert(sdk::grep(app, id, "green", result) && find(result[..], "sample.txt") >= 0);
    result.clear();
    assert(sdk::glob(app, id, "*.txt", result) && find(result[..], "sample.txt") >= 0);
    result.clear();
    assert(sdk::ls(app, id, ".", result) && find(result[..], "sample.txt") >= 0);
    assert(!sdk::read_file(app, id, "../outside.txt", result));
    assert(!sdk::tool_with_events(app, id, "read", "[]"));
    assert(!sdk::tool_with_events(app, id, "background", "{}"));
    assert(!sdk::send_with_attachments(app, id, "null"));
    assert(!sdk::send(app, id, "ignored", "1"));
    assert(app.sessions[id].totals.calls == 0 && app.active == 0);
    var messages: u8[>..] = [];
    assert(sdk::history(app, id, messages) && messages[..] == "[]");
    assert(sdk::save(app, id));
    assert(sdk::resume_session(app, sid) < 0);
    assert(sdk::close_session(app, id));
    let second = sdk::resume_session(app, sid);
    assert(second > id && !sdk::valid(app, id));
    messages.clear();
    assert(sdk::history(app, second, messages) && messages[..] == "[]");
    assert(sdk::read_file(app, second, "sample.txt", result));
    sdk::close(app);
    assert(!sdk::valid(app, second) && sdk::session(app) < 0);
}

fn test_sdk_permissions_are_bound_to_request_session_and_epoch() {
    var app = sdk::Agent { .. };
    var dir: u8[>..] = [];
    let id = local_sdk(app, dir);
    defer os::remove_dir_all(dir);
    let other = sdk::session(app);
    let plan = sdk::session(app, 1);
    assert(other > id && plan > other);
    let args = """{"file_path":"gate.txt","content":"authorized"}""";
    var result: u8[>..] = [];
    assert(!sdk::tool(app, plan, "write", args, result));
    let file = config::join_path(dir, "gate.txt");
    assert(!file_exists(file));
    for step in 3 {
        assert(sdk::governed_tool(app, id, "write", args));
        let epoch = app.sessions[id].epoch;
        assert(!sdk::governed_tool(app, id, "write", args));
        assert(!sdk::cancel(app, id, epoch + 1));
        assert(!sdk::tool(app, other, "read", args, result));
        assert(!sdk::run(app, other, "ignored", result));
        assert(!sdk::close_session(app, id));
        var requests = 0;
        var executing = 0;
        var done = false;
        while app.sessions[id].active {
            let item, ready = sdk::stream(app);
            if !ready { continue; }
            assert(item.owner == id && item.epoch == epoch);
            if item.kind == agent::REQUEST {
                requests++;
                assert(sdk::active_tools(app, id)[..] == "[]");
                assert(find(sdk::pending_confirmations(app, id)[..], item.key) >= 0);
                assert(sdk::active_tools(app, other)[..] == "[]" && sdk::pending_confirmations(app, other)[..] == "[]");
                assert(!sdk::confirm_tool_use(app, other, item.key, true));
                assert(!sdk::confirm_tool_use(app, id, "incorrect", true));
                assert(!sdk::respond(app, id, item.key, "[]"));
                if step == 1 { assert(sdk::cancel(app, id, epoch)); }
                else { assert(sdk::confirm_tool_use(app, id, item.key, step == 2)); }
                assert(!sdk::confirm_tool_use(app, id, item.key, true));
            } else if item.kind == agent::EXECUTION_STARTED {
                executing++;
                assert(sdk::pending_confirmations(app, id)[..] == "[]");
                assert(find(sdk::active_tools(app, id)[..], "\"name\":\"write\"") >= 0);
                assert(find(sdk::active_tools(app, id)[..], item.key) >= 0);
            } else if item.kind == agent::HOST_TOOL_RESULT {
                assert((item.key == "completed") == (step == 2));
                if step == 1 { assert(item.key == "cancelled"); }
                done = true;
            }
        }
        assert(requests == 1 && done && file_exists(file) == (step == 2));
        let starts = if step == 2 { 1 } else { 0 };
        assert(executing == starts);
        assert(sdk::pending_confirmations(app, id)[..] == "[]" && sdk::active_tools(app, id)[..] == "[]");
        assert(app.sessions[id].grants == 0);
    }
    sdk::close(app);
}

fn test_sdk_top_level_approval_cannot_grant_a_nested_write() {
    var app = sdk::Agent { .. };
    var dir: u8[>..] = [];
    let id = local_sdk(app, dir);
    defer os::remove_dir_all(dir);
    let args = """{"invocations":[{"id":"n","tool":"write","args":{"file_path":"child.txt","content":"forbidden"}}]}""";
    assert(sdk::tool_with_events(app, id, "batch", args));
    var asks = 0;
    var finished = false;
    while app.sessions[id].active {
        let item, ready = sdk::stream(app);
        if !ready { continue; }
        if item.kind == agent::REQUEST {
            asks++;
            assert(find(item.data, "child.txt") >= 0);
            assert(sdk::confirm_tool_use(app, id, item.key, false));
        }
        if item.kind == agent::HOST_TOOL_RESULT { finished = true; }
    }
    assert(asks == 1 && finished && !file_exists(config::join_path(dir, "child.txt")));
    sdk::close(app);
}

fn test_auxiliary_snapshots_replace_exactly_the_requested_fields() {
    let prior = """{"artifacts":[],"session":{"extra":1.2300,"total_usage":{},"title":"same"},"other":{"artifacts":[2]}}""";
    let reverse = """{"session":{"total_usage":{},"title":"same"},"artifacts":[],"other":{"artifacts":[2]}}""";
    var delta = agent::Usage { input: 3, output: 4, .. };
    for raw in [prior, reverse] {
        var out: u8[>..] = [];
        assert(snapshot::replace_usage(raw, delta, out, "[1]"));
        assert(find(out[..], """{"artifacts":[2]}""") >= 0);
        assert(find(out[..], "\"artifacts\":[1]") >= 0);
        assert(find(out[..], "\"prompt_tokens\":3") >= 0);
        if raw == prior { assert(find(out[..], "1.2300") >= 0); }
        var table: json::Node[>..] = [];
        var bytes: u8[>..] = [];
        let node, err = json::parse(out, table, bytes);
        assert(err.len == 0 && value::is_object(node));
    }
    var ignored: u8[>..] = [];
    assert(!snapshot::replace_usage("""{"session":{"total_usage":{},"total_usage":{}}}""", delta, ignored));
    assert(!snapshot::replace_usage("""{"session":{"total_usage":{}},"artifacts":[],"artifacts":[]}""", delta, ignored, "[1]"));
}
