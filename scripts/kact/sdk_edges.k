import std;
import os;
import sync;
import json;
import aster_json;
import aster_core;
import aster_sdk;
import aster_moli;
import aster_release;
import aster_protocol;
import .sdk_fixture;
import .agent_protocol_test;
import .sdk_queue_test;
import .sdk_runtime_tasks_test;
import .sdk_tool_scope_test;

fn cancel_case() {
    var app = sdk::Agent { .. };
    var dir: u8[>..] = [];
    let owner = local_sdk(app, dir);
    defer os::remove_dir_all(dir);
    var manifest = release::Manifest { .. };
    assert(release::admit(TEST_RELEASE, manifest));
    var host = protocol::Host { .. };
    assert(protocol::from_manifest(app, owner, manifest, host));
    let id = protocol::Identity { artifact: IMAGE_ID, session: host.session[..], run: "synthetic-run" };
    let command = str("{\"action\":\"cancel\",\"request\":{\"schema\":\"", protocol::CANCEL, "\",\"request_id\":\"stop-one\",\"identity\":", protocol::encode(id)[..], ",\"reason\":\"Cancel this test run\"}}");
    var out: u8[>..] = [];
    assert(!protocol::execute(app, host, command, out));
    assert(sdk::begin_invocation(app, owner));
    let epoch = app.sessions[owner].epoch;
    runctl::begin(app.sessions[owner].control, host.session, "p", epoch, id.run);
    runview::begin(app.views, app.blocks, owner, epoch, host.session, id.run, "sample", runview::Limits { runs: 2, events: 12, bytes: 500000 }, 200);
    runview::record(app.views[0], app.blocks, agent::RUN_OPENED, "", id.run, "", agent::Usage { .. }, 201);
    app.sessions[owner].thread = thread_spawn(wait_cancel, owner, app.sessions[owner].cancel);
    assert(protocol::execute(app, host, command, out));
    assert(!app.sessions[owner].active && find(out, "\"state\":\"cancelled\"") >= 0 && find(out, "\"replayed\":false") >= 0);
    out.clear();
    assert(protocol::execute(app, host, command, out));
    assert(find(out, "\"state\":\"cancelled\"") >= 0 && find(out, "\"replayed\":true") >= 0);
    sdk::close(app);
}

fn moli_case(name: const u8[:]) {
    if name == "moli.default" {
        assert(sdk::default_moli_version() == "1.1.1");
        return;
    }
    var file: u8[>..] = [];
    assert(env("PROBE_MOLI_FILE", file));
    if name == "moli.packaged" {
        assert(sdk::packaged_moli()[..] == file[..]);
        return;
    }
    assert(name == "moli.ensure");
    var found: u8[>..] = [];
    let missing = str(file, ".missing");
    let absent = moli::Options { browser_path: missing[..], auto_download_moli: false, .. };
    assert(!sdk::ensure_moli(absent, 1000, sync::cancel_token_none(), found) && found.len == 0);
    let options = moli::Options { browser_path: file[..], auto_download_moli: false, .. };
    let token = sync::cancel_token_new();
    defer sync::cancel_token_release(token);
    sync::cancel_token_cancel(token);
    assert(!sdk::ensure_moli(options, 1000, token, found) && found.len == 0);
    assert(sdk::ensure_moli(options, 1000, sync::cancel_token_none(), found) && found[..] == file[..]);
}

fn tool_case(name: const u8[:]) {
    var app = sdk::Agent { .. };
    var dir: u8[>..] = [];
    let id = local_sdk(app, dir);
    defer os::remove_dir_all(dir);
    var out: u8[>..] = [];
    if name == "session.git" {
        assert(!sdk::git(app, id, """{"command":"status"}""", out));
        assert(find(out, "Expected a Git workspace root") >= 0);
    } else if name == "session.tool:download" {
        assert(!sdk::tool(app, id, "download", """{"url":"file:///invalid","file_path":"refuse.txt"}""", out));
        assert(find(out, "Invalid public download URL") >= 0);
        assert(!file_exists(config::join_path(dir, "refuse.txt")));
    } else if name == "session.tool:web_search" {
        assert(!sdk::tool(app, id, "web_search", """{"query":"sample","full_text_bytes":7}""", out));
        assert(find(out, "full_text_bytes") >= 0 && find(out, "512") >= 0);
        out.clear();
        assert(!sdk::tool(app, id, "web_search", """{"query":"sample","full_text_bytes":32769}""", out));
        assert(find(out, "full_text_bytes") >= 0 && find(out, "32768") >= 0);
    } else if name == "session.tool:web_fetch" {
        assert(!sdk::tool(app, id, "web_fetch", """{"url":"file:///invalid"}""", out));
        assert(find(out, "Invalid web fetch request") >= 0);
    } else if name == "session.tool:code_symbols" {
        assert(write_file(config::join_path(dir, "inspect.k"), "fn citrine_twelve(x: i64) -> i64 { return x + 12; }\nfn main() { print(citrine_twelve(3)); }\n"));
        assert(sdk::tool(app, id, "code_symbols", """{"operation":"outline","path":"inspect.k"}""", out));
        assert(find(out, "citrine_twelve") >= 0);
    } else if name == "session.tool:code_navigation" {
        assert(write_file(config::join_path(dir, "navigate.c"), "int velvet_eleven(void) { return 11; }\nint main(void) { return velvet_eleven(); }\n"));
        assert(sdk::tool(app, id, "code_navigation", """{"operation":"definition","path":"navigate.c","line":1,"character":27}""", out));
        assert(find(out, "velvet_eleven") >= 0);
    } else if name == "session.tool:code_diagnostics" {
        assert(write_file(config::join_path(dir, "missing.c"), "int main(void) { return silver_canyon; }\n"));
        assert(sdk::tool(app, id, "code_diagnostics", """{"path":"missing.c"}""", out));
        assert(find(out, "silver_canyon") >= 0);
    } else {
        assert(name == "session.tool:program");
        assert(write_file(config::join_path(dir, "source.txt"), "code=Cedar47\n"));
        let args = """{"type":"script","source":"export default async function run(ctx, i){const text=await ctx.readFile(i.path);return {summary:text.trim().split('=')[1]}}","inputs":{"path":"source.txt"},"allowed_tools":["read"]}""";
        assert(sdk::tool(app, id, "program", args, out) && find(out, "Cedar47") >= 0);
    }
    var history: u8[>..] = [];
    assert(sdk::history(app, id, history) && history[..] == "[]" && app.sessions[id].totals.calls == 0 && app.active == 0);
    sdk::close(app);
}

fn main() {
    if sdk::program_worker() { return; }
    var action: u8[>..] = [];
    arg(1, action);
    if action[..] == "agent_protocol.cancel" { cancel_case(); }
    else if action[..] == "agent_protocol.start" || action[..] == "agent_protocol.events" {
        test_agent_protocol_binds_image_replays_once_and_pages_by_exact_identity();
    } else if action[..] == "agent_protocol.recover" { test_recovery_identity_is_independent_of_prompt_text(); }
    else if action[..] == "session.cancel" { test_sdk_waiting_turn_priorities_cancel_and_capacity(); }
    else if action[..] == "session.tool_definitions" { test_session_scope_limits_offers_and_direct_execution(); }
    else if action[..] == "session.tool:use_runtime_task" { test_sdk_use_dispatch_is_bounded_authorized_and_lineage_checked(); }
    else if starts_with(action[..], "moli.") { moli_case(action); }
    else { tool_case(action); }
    print("OK ", action[..], "\n");
}
