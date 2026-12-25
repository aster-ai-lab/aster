namespace dispatch;
import std;
import os;
import json;
import channel;
import aster_packages;
import aster_release;
import aster_sdk;
import aster_core;

struct Evidence {
    delegated: bool = false,
    child_count: i64 = 0,
    child_call_ok: bool = false,
    child_finished: bool = false,
    child_output: bool = false,
    child_success: bool = false,
    ready: bool = false,
    routed: bool = false,
    hybrid: bool = false,
    healthy: bool = false,
    pool_present: bool = false,
    provider_calls: i64 = 0,
    recorded: i64 = 0,
    middleware: workqueue::Middleware = workqueue::Middleware { .. },
}

fn writing(action: const u8[:]) -> bool {
    return action == "worker_write" || action == "worker_edit" || action == "worker_patch";
}

fn children(app: const sdk::Agent&, id: i64, state: Evidence&, agent_name: const u8[:]) -> bool {
    let tasks = sdk::subagent_tasks(app, id);
    var table: json::Node[>..] = [];
    var bytes: u8[>..] = [];
    let list, err = json::parse(tasks, table, bytes);
    guard list else { return false; }
    if err.len > 0 || !value::is_array(list) { return false; }
    var valid = true;
    var parcels = 0;
    state.child_finished = true;
    state.child_success = true;
    json::each(list) { task =>
        state.child_count++;
        let key = value::text(task, "task_id");
        let role = value::text(task, "agent");
        if role == agent_name { parcels++; }
        state.child_finished = state.child_finished && value::text(task, "status") == "completed";
        state.child_success = state.child_success && value::flag(task, "success");
        valid = valid && (role == agent_name || role == "harbor-reader") && sdk::subagent_task(app, id, key).len > 0;
    }
    state.child_finished = state.child_count > 0 && state.child_finished;
    state.child_success = state.child_count > 0 && state.child_success;
    return valid && parcels == 1 && state.child_finished && state.child_success &&
        sdk::pending_subagent_tasks(app, id)[..] == "[]";
}

fn delegate(app: sdk::Agent&, id: i64, action: const u8[:], state: Evidence&) -> bool {
    var code: u8[>..] = [];
    var role: u8[>..] = [];
    var items: u8[>..] = [];
    if !read_file("../fixture.txt", code) || !read_file("../role.txt", role) || !read_file("../tasks.json", items) { return false; }
    let change = writing(action);
    let agent_name = if change { "parcel-writer" } else { "parcel-reader" };
    var spec = workers::Spec { name: "", description: "prior", max_steps: 3, .. };
    spec.name.append(agent_name);
    if !sdk::register_worker_agent(app, id, spec) { return false; }
    spec.description.clear();
    spec.description.append(if change { "write the parcel marker" } else { "read the parcel marker" });
    if change {
        spec.kind = workers::IMPLEMENTER;
        spec.denies.append("bash");
        format(spec.permissions, action[7..], "(data/result.txt)");
    }
    spec.prompt.append(role);
    if !sdk::register_worker_agent(app, id, spec) || sdk::worker_agents(app, id).len != 1 { return false; }
    var output: u8[>..] = [];
    let fanout = action == "worker_fanout";
    if fanout {
        var second = workers::Spec { name: "harbor-reader", description: "read the harbor marker", max_steps: 3, .. };
        var harbor: u8[>..] = [];
        if !read_file("../harbor.txt", harbor) { return false; }
        second.prompt.append(harbor);
        if !sdk::register_worker_agent(app, id, second) { return false; }
    }
    let params = str("{\"tasks\":", items[..], if change { ",\"timeout_ms\":45000}" } else { "}" });
    let ok = if fanout { sdk::tasks(app, id, items, output) } else { sdk::task(app, id, params, output) };
    let count = if fanout { 2 } else { 1 };
    let validated = children(app, id, state, agent_name);
    var bytes: u8[>..] = [];
    let saved = if change { read_file("data/result.txt", bytes) && bytes[..] == str("code=", code[..], "\n")[..] }
        else { write_file("data/result.txt", output) };
    state.child_call_ok = ok;
    state.child_output = find(output[..], code[..]) >= 0;
    return ok && saved && validated && state.child_count == count && state.child_output &&
        (!fanout || find(output[..], "Harbor85") >= 0);
}

fn start(app: sdk::Agent&, id: i64, action: const u8[:], state: Evidence&) {
    if action == "worker" || action == "worker_fanout" || action == "worker_json" || writing(action) {
        state.delegated = delegate(app, id, action, state);
    }
    if action != "external" && action != "hybrid" { return; }
    let stats, ok = sdk::task_scheduler_stats(app, id);
    let health, alive = sdk::task_scheduler_health(app, id);
    let pool, available = sdk::model_generation_pool_health(app, id);
    let mode = if action == "external" { lanes::EXTERNAL } else { lanes::HYBRID };
    let configured = sdk::set_lane_handler(app, id, lanes::QUERY, lanes::Handler { mode: mode, timeout_ms: 5000 });
    let queue, valid = sdk::queue_stats(app, id);
    let again, seen = sdk::model_generation_pool_health(app, id);
    state.pool_present = available && seen;
    state.ready = ok && alive && stats.active == health.active && configured && valid && queue.total_active == 0 &&
        queue.total_pending == 0 && state.pool_present && pool.local_reserved == again.local_reserved &&
        pool.local_max_concurrency == pool.local_available + pool.local_reserved &&
        queue.lanes[lanes::QUERY].handler_mode == mode;
}

fn observe(app: sdk::Agent&, id: i64, state: Evidence&, event: const sdk::Update&) {
    if event.kind != agent::EXTERNAL_TASK && event.kind != agent::HYBRID_TASK { return; }
    var table: json::Node[>..] = [];
    var bytes: u8[>..] = [];
    let task, err = json::parse(event.data, table, bytes);
    if err.len > 0 || value::text(task, "session_id") != app.sessions[id].session[..] ||
       value::text(task, "command_type") != "read" || value::text(task, "lane") != "Query" ||
       value::text(json::member(task, "payload"), "file_path") != "data/info.txt" { return; }
    if event.kind == agent::HYBRID_TASK { state.hybrid = true; return; }
    var code: u8[>..] = [];
    if !read_file("../fixture.txt", code) { return; }
    let response = str("code=", code[..], "\n");
    let stats, alive = sdk::queue_stats(app, id);
    state.routed = alive && stats.external_pending == 1 &&
        sdk::pending_external_tasks(app, id)[..] == str("[", event.data, "]")[..] &&
        sdk::complete_external_task(app, id, event.key, true, response) &&
        !sdk::complete_external_task(app, id, event.key, true, response);
}

fn finish(app: sdk::Agent&, id: i64, action: const u8[:], state: Evidence&) {
    if action != "external" && action != "hybrid" { return; }
    let metrics, valid = sdk::model_middleware_health(app, id);
    state.provider_calls = metrics.provider_calls;
    state.recorded = metrics.usage_recorded;
    state.middleware = metrics;
    let reset = sdk::set_lane_handler(app, id, lanes::QUERY, lanes::Handler { .. });
    let idle, alive = sdk::queue_stats(app, id);
    state.healthy = valid && reset && alive && idle.external_pending == 0 && idle.total_pending == 0 &&
        idle.total_active == 0 && idle.lanes[lanes::QUERY].handler_mode == lanes::INTERNAL;
}

fn artifact(app: const sdk::Agent&, id: i64, uri: const u8[:]) -> bool {
    var content: u8[>..] = [];
    var fixture: u8[>..] = [];
    return uri.len > 0 && read_file("data/source.txt", fixture) &&
        sdk::get_artifact(app, id, uri, content) && content[..] == fixture[..];
}

fn workspace_probe(app: sdk::Agent&, id: i64, case: const u8[:], uri: u8[>..]&) -> i64 {
    if case != "program" && case != "batch" && case != "artifact" && case != "web_budget" && case != "agent_release" { return 0; }
    var code: u8[>..] = [];
    var args: u8[>..] = [];
    if !read_file("../fixture.txt", code) || !read_file("../args.json", args) { return 1; }
    var response: u8[>..] = [];
    if case == "web_budget" || case == "agent_release" {
        var prefix: u8[>..] = [];
        if case == "web_budget" {
            var nodes: json::Node[>..] = [];
            var buf: u8[>..] = [];
            let bounds, err = json::parse(args, nodes, buf);
            if err.len > 0 { return 2; }
            var index = 0;
            while index < 2 {
                let key = if index == 0 { "low" } else { "high" };
                index++;
                let request = value::encode(json::member(bounds, key));
                var rejection: u8[>..] = [];
                if sdk::web_search(app, id, request, rejection) { return 2; }
                if find(rejection[..], "full_text_bytes") < 0 ||
                   find(rejection[..], if key == "low" { "512" } else { "32768" }) < 0 { return 3; }
            }
            prefix.append("rejected=7,32769 field=full_text_bytes lower_limit=512 upper_limit=32768");
        } else {
            if !bind_publication(args, code) { return 4; }
            prefix.append("published_image_changed=true exact_provenance_bound=true verified=true");
        }
        var written: u8[>..] = [];
        if !sdk::write_file(app, id, "data/result.txt", str(prefix[..], "\ncode=", code[..], "\n"), written) { return 6; }
        return 7;
    }
    let ok = if case == "program" { sdk::program(app, id, args, response) }
        else if case == "artifact" { sdk::bash(app, id, "cat data/source.txt", response) }
        else { sdk::tool(app, id, "batch", args, response) };
    if !ok { return 2; }
    if case == "artifact" {
        let prefix = "aster://tool-output/bash/";
        let i = find(response[..], prefix);
        if i < 0 || i + prefix.len + 64 > response.len || find(response[..], code[..]) >= 0 { return 3; }
        uri.append(response[i..i + prefix.len + 64]);
        if !artifact(app, id, uri) { return 4; }
    } else if find(response[..], code[..]) < 0 || (case == "batch" && find(response[..], "Harbor85") < 0) {
        return 5;
    }
    var result: u8[>..] = [];
    if !sdk::write_file(app, id, "data/result.txt", str("code=", code[..], "\n"), result) { return 6; }
    return 7;
}

thread_fn handbook(host: packages::Context) {
    var document: u8[>..] = [];
    if !read_file("../document.json", document) { return; }
    while !channel::is_closed(host.provider.inbox) {
        let request, status = packages::receive(host.provider.inbox);
        if status < 0 { break; }
        if status == 0 { sleep_ms(1); continue; }
        var table: json::Node[>..] = [];
        var bytes: u8[>..] = [];
        let message, err = json::parse(request.payload, table, bytes);
        if request.kind != packages::CONTEXT_QUERY || err.len > 0 ||
            value::text(message, "schema") != packages::REQUEST ||
            value::text(message, "sessionId") != request.session ||
            packages::binding(json::member(message, "binding"))[..] != host.binding[..] { break; }
        let response = str("{\"schema\":\"", packages::RESPONSE, "\",\"requestDigest\":\"",
            value::text(message, "requestDigest"), "\",\"binding\":", host.binding[..],
            ",\"documents\":[", document[..], "],\"truncated\":false}");
        if !packages::reply(request, response) { break; }
    }
}

fn open_handbook(ctx: packages::Context&) -> i64 {
    var raw: u8[>..] = [];
    if !read_file("../binding.json", raw) { exit(90); }
    let port = packages::Endpoint { inbox: packages::open_inbox(4), name: "test-handbook", timeout_ms: 5000 };
    if !packages::context(port, raw, ctx) { exit(91); }
    return thread_spawn(handbook, ctx);
}

fn close_handbook(ctx: const packages::Context&, thread: i64) {
    if ctx.provider.inbox.id == 0 { return; }
    channel::close(ctx.provider.inbox);
    thread_wait(thread);
    channel::release(ctx.provider.inbox);
}

const CONVERT = "use_tool_research_convert_0123456789abcdef";
const CONVERT_ARGS = """{"argv":["--input","parcel.txt"]}""";

struct TaskHost {
    inbox: channel::Channel<packages::Invocation> = channel::Channel<packages::Invocation> { id: 0 },
    count: channel::Channel<i64> = channel::Channel<i64> { id: 0 },
    thread: i64 = -1,
}

thread_fn converter(inbox: channel::Channel<packages::Invocation>, count: channel::Channel<i64>) {
    var output: u8[>..] = [];
    if !read_file("../execution.json", output) { return; }
    var calls: i64 = 0;
    while !channel::is_closed(inbox) {
        let request, status = packages::receive(inbox);
        if status < 0 { break; }
        if status == 0 { sleep_ms(1); continue; }
        var table: json::Node[>..] = [];
        var bytes: u8[>..] = [];
        let message, err = json::parse(request.payload, table, bytes);
        calls += 1;
        if request.kind != packages::RUNTIME_TASK || request.tool != CONVERT || err.len > 0 ||
            value::text(message, "schema") != packages::TASK_REQUEST ||
            value::encode(json::member(message, "argv"))[..] != """["--input","parcel.txt"]""" { break; }
        if !packages::reply(request, output) { break; }
    }
    channel::try_send(count, calls);
}

fn project(app: sdk::Agent&, id: i64, host: TaskHost&) -> bool {
    var raw: u8[>..] = [];
    var digest: u8[>..] = [];
    if !read_file("../projection.json", raw) || !read_file("../catalog.txt", digest) { exit(92); }
    host.inbox = packages::open_inbox(4);
    host.count = channel::open<i64>(1, 256);
    let port = packages::Endpoint { inbox: host.inbox, name: "test-runtime", timeout_ms: 5000 };
    host.thread = thread_spawn(converter, host.inbox, host.count);
    return sdk::set_use_runtime_tasks(app, id, port, digest, str("[", raw[..], "]")) && sdk::offered(app, id, CONVERT);
}

fn stop_task(host: const TaskHost&) -> i64 {
    if host.inbox.id == 0 { return 0; }
    channel::close(host.inbox);
    thread_wait(host.thread);
    let calls, ready = channel::try_recv(host.count);
    channel::release(host.inbox);
    channel::release(host.count);
    return if ready == 1 { calls } else { -1 };
}

fn bind_publication(args: const u8[:], code: const u8[:]) -> bool {
    var template = release::Manifest { .. };
    var published = release::Manifest { .. };
    var source: u8[>..] = [];
    if !read_file("../asset.acl", source) || !release::admit(source, template) || !release::verify(template) { return false; }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let binding, err = json::parse(args, nodes, decoded);
    let digest = str(value::text(binding, "artifact"));
    let uri = value::text(binding, "uri");
    let builder = value::text(binding, "builder");
    let src = value::text(binding, "source");
    if err.len > 0 || builder.len != 71 || src.len != 71 || uri.len > 2048 { return false; }
    let refs = [release::Reference { kind: "builder", uri: uri, digest: builder },
                release::Reference { kind: "source", uri: "https://example.test/code", digest: src }];
    return !release::bind_publication(template, digest, refs[..1], published) &&
        release::bind_publication(template, digest, refs[..], published) && release::verify(published) &&
        template.identity[..] != published.identity[..] && release::artifact_digest(published)[..] == digest[..] &&
        find(published.canonical[..], str("urn:aster:builder:", code)) >= 0;
}
