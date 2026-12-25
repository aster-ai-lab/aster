namespace sdk;
import std;
import aster_core;
import os;
import channel;
import json;
import .sdk;
import .extensions;

// Invoke before initializing the host. Programs run in a new instance
// with only the worker protocol on stdin and stdout.
fn program_worker() -> bool {
    if arg_count() != 2 { return false; }
    var mode: u8[>..] = [];
    arg(1, mode);
    if mode[..] != "--internal-program-worker" { return false; }
    programs::worker();
    return true;
}

fn offered(app: const Agent&, id: i64, name: const u8[:]) -> bool {
    if !valid(app, id) || name.len == 0 || name.len > 128 { return false; }
    let state = app.sessions[id];
    let registry = hostext::at(app.registries, id);
    let definitions = str("[", tools::schemas(true, false, state.mode, hostext::surfaces(registry), state.host)[..], "]");
    var table: json::Node[>..] = [];
    var bytes: u8[>..] = [];
    let list, err = json::parse(definitions, table, bytes);
    guard list else { return false; }
    if err.len > 0 { return false; }
    json::each(list) { item =>
        if value::text(item, "name") == name { return true; }
    }
    return false;
}

fn dispatch_tool(app: Agent&, id: i64, name: const u8[:], args: const u8[:], approved: bool) -> bool {
    if args.len > 8388608 || name == "background" || !offered(app, id, name) { return false; }
    var table: json::Node[>..] = [];
    var bytes: u8[>..] = [];
    let input, err = json::parse(args, table, bytes);
    if err.len > 0 || !value::is_object(input) { return false; }
    if !begin_invocation(app, id) { return false; }
    var run = make_run(app, id, "");
    run.direct = true;
    var call = model::Call { .. };
    format(call.id, "sdk_", app.sessions[id].prompt[..]);
    call.name.append(name);
    if approved { run.host_approval.append(call.id[..]); }
    app.sessions[id].thread = thread_spawn(agent::direct_worker, copy(run), call, args);
    return true;
}

// Both async entry points deliver one terminal HOST_TOOL_RESULT. Only
// the outer call of tool_with_events carries a prior host approval.
fn governed_tool(app: Agent&, id: i64, name: const u8[:], args: const u8[:]) -> bool {
    return dispatch_tool(app, id, name, args, false);
}

fn tool_with_events(app: Agent&, id: i64, name: const u8[:], args: const u8[:]) -> bool {
    return dispatch_tool(app, id, name, args, true);
}

fn tool<Output>(app: Agent&, id: i64, name: const u8[:], args: const u8[:], result: Output&) -> bool {
    if !valid(app, id) || !settle_memory(app) || !tool_with_events(app, id, name, args) { return false; }
    while app.sessions[id].active {
        let item, received = stream(app);
        if !received { continue; }
        decline_external(app, item);
        if item.kind == agent::REQUEST { confirm_tool_use(app, id, item.key, false); }
        if item.kind == agent::HOST_TOOL_RESULT {
            result.append(item.data);
            return item.key == "completed";
        }
    }
    return false;
}

fn read_file<Output>(app: Agent&, id: i64, path: const u8[:], out: Output&, offset: i64 = 0, limit: i64 = 0) -> bool {
    if offset < 0 || limit < 0 || limit > 2000 { return false; }
    var body = str("{\"file_path\":", value::quoted(path)[..]);
    if offset > 0 { format(body, ",\"offset\":", offset); }
    if limit > 0 { format(body, ",\"limit\":", limit); }
    body.push('}');
    return tool(app, id, "read", body, out);
}

fn write_file<Output>(app: Agent&, id: i64, path: const u8[:], content: const u8[:], out: Output&) -> bool {
    return tool(app, id, "write", str("{\"file_path\":", value::quoted(path)[..],
        ",\"content\":", value::quoted(content)[..], "}"), out);
}

fn ls<Output>(app: Agent&, id: i64, path: const u8[:], out: Output&) -> bool {
    return tool(app, id, "ls", str("{\"path\":", value::quoted(if path.len > 0 { path } else { "." })[..], "}"), out);
}

fn edit_file<Output>(app: Agent&, id: i64, path: const u8[:], old_string: const u8[:], new_string: const u8[:],
             replace_all: bool, out: Output&) -> bool {
    return tool(app, id, "edit", str("{\"file_path\":", value::quoted(path)[..],
        ",\"old_string\":", value::quoted(old_string)[..], ",\"new_string\":", value::quoted(new_string)[..],
        ",\"replace_all\":", replace_all, "}"), out);
}

fn patch_file<Output>(app: Agent&, id: i64, path: const u8[:], diff: const u8[:], out: Output&) -> bool {
    return tool(app, id, "patch", str("{\"file_path\":", value::quoted(path)[..], ",\"diff\":", value::quoted(diff)[..], "}"), out);
}

fn bash<Output>(app: Agent&, id: i64, command: const u8[:], out: Output&) -> bool {
    return tool(app, id, "bash", str("{\"command\":", value::quoted(command)[..], "}"), out);
}

fn search<Output>(app: Agent&, id: i64, mode: const u8[:], query: const u8[:], out: Output&) -> bool {
    return tool(app, id, "search", str("{\"mode\":", value::quoted(mode)[..], ",\"query\":", value::quoted(query)[..], "}"), out);
}

fn glob<Output>(app: Agent&, id: i64, pattern: const u8[:], out: Output&) -> bool {
    return search(app, id, "glob", pattern, out);
}

fn grep<Output>(app: Agent&, id: i64, pattern: const u8[:], out: Output&) -> bool {
    return search(app, id, "grep", pattern, out);
}

fn workspace_retrieval_status(app: const Agent&, id: i64, out: u8[>..]&) -> bool {
    if !valid(app, id) || app.search.id == 0 { return false; }
    if !app.semantic {
        var empty = retrieval::Index { .. };
        out.append(retrieval::catalog_status(empty, false, false)[..]);
        return true;
    }
    let replies = channel::open_bytes(1);
    if replies.id == 0 { return false; }
    defer channel::release(replies);
    defer channel::close(replies);
    let job = agent::SearchJob { queued: clock_ns(), workspace: app.workspace, session: app.sessions[id].session, replies: replies, .. };
    if channel::try_send(app.search, job) != 1 { return false; }
    let start = clock_ns();
    while clock_ns() - start < 60000000000 {
        let status = channel::try_recv(replies, out);
        if status != 0 { return status > 0; }
        sleep_ms(5);
    }
    return false;
}

fn hybrid_search<Output>(app: Agent&, id: i64, query: const u8[:], out: Output&) -> bool {
    return search(app, id, "hybrid", query, out);
}

fn semantic_search<Output>(app: Agent&, id: i64, query: const u8[:], out: Output&) -> bool {
    return search(app, id, "semantic", query, out);
}

fn git<Output>(app: Agent&, id: i64, args: const u8[:], out: Output&) -> bool { return tool(app, id, "git", args, out); }
fn web_search<Output>(app: Agent&, id: i64, args: const u8[:], out: Output&) -> bool { return tool(app, id, "web_search", args, out); }
fn program<Output>(app: Agent&, id: i64, args: const u8[:], out: Output&) -> bool { return tool(app, id, "program", args, out); }
fn task<Output>(app: Agent&, id: i64, args: const u8[:], out: Output&) -> bool { return tool(app, id, "task", args, out); }
fn tasks<Output>(app: Agent&, id: i64, items: const u8[:], out: Output&) -> bool {
    var table: json::Node[>..] = [];
    var bytes: u8[>..] = [];
    let input, err = json::parse(items, table, bytes);
    if err.len > 0 || !value::is_array(input) { return false; }
    return task(app, id, str("{\"tasks\":", items, "}"), out);
}
