// A child has a durable session ID and a separate task ID on the parent.
// Replay only a terminal observation, never a phantom running worker.
namespace children;
import std;
import os;
import fs;
import json;
import text.unicode;
import .value;
import .turn;
import .store;
import .config;

root struct Tracker {
    started: i64 = 0,
    monotonic: i64 = 0,
    turns: i64 = 0,
    calls: i64 = 0,
    errors: i64 = 0,
    tokens: i64 = 0,
    parent: u8[..128] = "",
    session: u8[..128] = "",
    task: u8[..128] = "",
    call: u8[>..] = [],
    tools: u8[>..] = [],
    directory: u8[>..] = [],
    spawn: u8[>..] = [],
}

fn init(child: Tracker&, run: const agent::Run&, request: json::Node?, call: const u8[:]) -> bool {
    child.parent.append(run.session[..]);
    child.task.append(store::unique()[..]);
    child.session.append(store::unique()[..]);
    child.started = time_ns() / 1000000;
    child.monotonic = clock_ns();
    if call.len > 0 { format(child.call, ",\"toolCallId\":", value::quoted(call)[..]); }
    let root = config::join_path(run.directory, "children");
    if !store::create(root, run.workspace, child.session, str(run.provider.id[..], "/", run.model.id[..]), child.directory) { return false; }
    let role = value::text(request, "agent");
    let description = unicode::truncate_utf8(value::text(request, "description"), 2048);
    format(child.spawn, "{\"sessionUpdate\":\"subagent_spawned\",\"subagent_id\":\"", child.task[..], "\",\"parent_session_id\":\"", run.session[..],
        "\",\"child_session_id\":\"", child.session[..], "\",\"subagent_type\":", value::quoted(if role.len > 0 { role } else { "general" })[..],
        ",\"description\":", value::quoted(description)[..], ",\"startedAt\":", child.started, child.call[..], "}");
    return true;
}

fn elapsed(child: const Tracker&) -> i64 {
    return max(0, (clock_ns() - child.monotonic) / 1000000);
}

fn record_tool(child: Tracker&, name: const u8[:], ok: bool) {
    child.calls++;
    if !ok { child.errors++; }
    let key = value::quoted(name);
    if find(child.tools[..], key[..]) == -1 && child.tools.len + key.len <= 2048 {
        if child.tools.len > 0 { child.tools.push(','); }
        child.tools.append(key[..]);
    }
}

fn progress(child: const Tracker&, context: i64) -> u8[>..] {
    let pct = if context > 0 { str(min(100, (child.tokens as f64) * 100 / context)) } else { str("null") };
    return str("{\"sessionUpdate\":\"subagent_progress\",\"subagent_id\":\"", child.task[..], "\",\"parent_session_id\":\"", child.parent[..],
        "\",\"child_session_id\":\"", child.session[..], "\",\"duration_ms\":", elapsed(child), ",\"turn_count\":", child.turns,
        ",\"tool_call_count\":", child.calls, ",\"tokens_used\":", child.tokens, ",\"context_window_tokens\":", max(0, context),
        ",\"context_usage_pct\":", pct[..], ",\"tools_used\":[", child.tools[..], "],\"error_count\":", child.errors, child.call[..], "}");
}

fn announce(run: const agent::Run&, child: const Tracker&) {
    let event = progress(child, run.model.context);
    agent::post(agent::Event { kind: agent::CHILD_PROGRESS, owner: run.owner, key: child.task[..], data: event[..], .. });
}

fn finish(run: const agent::Run&, child: const Tracker&, status: const u8[:], output: const u8[:],
    managed: bool = false, totals: agent::Usage = agent::Usage { .. }) -> bool {
    let last = progress(child, run.model.context);
    var done = str("{\"sessionUpdate\":\"subagent_finished\",\"subagent_id\":\"", child.task[..], "\",\"child_session_id\":\"", child.session[..],
        "\",\"status\":\"", status, "\",\"tool_calls\":", child.calls, ",\"turns\":", child.turns, ",\"duration_ms\":", elapsed(child),
        ",\"tokens_used\":", child.tokens, ",\"will_wake\":false,\"completedAt\":", child.started + elapsed(child), child.call[..]);
    if status != "completed" {
        let problem = if output.len == 0 { "Subagent did not complete" } else { unicode::truncate_utf8(output, 2000) };
        format(done, ",\"error\":", value::quoted(problem)[..]);
    }
    if output.len > 0 { format(done, ",\"output\":", value::quoted(unicode::truncate_utf8(output, 4000))[..]); }
    done.push('}');
    let path = config::join_path(child.directory, "lifecycle.k.json");
    let saved = store::write_private(path, str("[", child.spawn[..], ",", last[..], ",", done[..], "]"));
    agent::post(agent::Event { kind: agent::CHILD_PROGRESS, owner: run.owner, key: child.task[..], data: last[..], .. });
    if managed {
        agent::post(agent::Event { kind: agent::TASK_FINISHED, owner: run.owner, key: child.task[..], data: done[..],
            usage: totals, turns: if saved && status == "completed" { 1 } else { 0 },
            metadata: if saved { unicode::truncate_utf8(output, 65536) } else { "Cannot save the child lifecycle" }, .. });
    } else { agent::post(agent::Event { kind: agent::CHILD_END, owner: run.owner, key: child.task[..], data: done[..], .. }); }
    return saved;
}

fn validated(data: const u8[:], parent: const u8[:], session: const u8[:], records: u8[>..]&) -> bool {
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let entries, err = json::parse(data, nodes, strings);
    guard entries else { return false; }
    if err.len != 0 || !value::is_array(entries) { return false; }
    let names = ["subagent_spawned","subagent_progress","subagent_finished"];
    var task: u8[>..] = [];
    var n = 0;
    json::each(entries) { entry =>
        if n == 0 { task.append(value::text(entry, "subagent_id")); }
        if n >= 3 || value::text(entry, "sessionUpdate") != names[n] || !store::valid_id(task) || value::text(entry, "subagent_id") != task[..] ||
            value::text(entry, "child_session_id") != session || (n != 2 && value::text(entry, "parent_session_id") != parent) { return false; }
        if n == 2 {
            let state = value::text(entry, "status");
            if state != "completed" && state != "stopped" && state != "error" { return false; }
        }
        value::write(records, entry);
        records.push('\n');
        n++;
    }
    return n == 3;
}

fn replay(directory: const u8[:], workspace: const u8[:], parent: const u8[:]) -> u8[>..] {
    var result: u8[>..] = [];
    let base = config::join_path(directory, "children");
    let root = config::join_path(base, "sessions");
    var walk = fs::WalkResult { .. };
    if stat_kind(base, false) != 2 || stat_kind(root, false) != 2 || !fs::walk_dir(root, 2, walk) { return result; }
    var ids: i64[>..] = [];
    for entry, i in walk.entries {
        if entry.kind == 2 && contains(fs::walk_rel(walk, i), '/') && store::valid_id(fs::walk_name(walk, i)) { ids.push(i); }
    }
    sort(ids[..]) { a,b => walk.entries[a].mtime < walk.entries[b].mtime }
    for i in ids {
        if result.len > 4194304 { break; }
        let name = fs::walk_name(walk, i);
        let folder = config::join_path(root, fs::walk_rel(walk, i));
        if !store::matches(folder, workspace, name) { continue; }
        var data: u8[>..] = [];
        var rows: u8[>..] = [];
        if store::read_bounded(config::join_path(folder, "lifecycle.k.json"), 65536, data) && validated(data, parent, name, rows) {
            result.append(rows[..]);
        }
    }
    return result;
}
