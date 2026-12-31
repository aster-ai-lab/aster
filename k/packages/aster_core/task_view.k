// The ACP dispatcher is the only writer of the session-scoped task view.
// A replay restores closed snapshots only. Cancellation handles are live
// process resources and are never reconstituted from a saved task ID.
namespace taskview;
import std;
import json;
import text.unicode;
import .value;
import .store;
import .policy;

const SCHEMA = "aster.acp.session-background-tasks.v1";
const RETAIN = 256;

struct State {
    sid: u8[..128] = "",
    task: u8[..128] = "",
    child: u8[..128] = "",
    cancelled: bool = false,
    progress: u8[..4096] = "",
    role: u8[..256] = "",
    name: u8[..2048] = "",
    command: u8[..65536] = "",
    summary: u8[..4096] = "",
    status: u8[..32] = "in_progress",
    disposition: u8[..32] = "in_progress",
    exit_code: i64 = -1,
    started: i64 = 0,
    updated: i64 = 0,
    finished: i64 = 0,
}

fn index(items: const State[:], sid: const u8[:], task: const u8[:]) -> i64 {
    for row, i in items {
        if row.sid[..] == sid && row.task[..] == task { return i; }
    }
    return -1;
}

fn observe(items: State[>..]&, sid: const u8[:], data: const u8[:]) {
    var nodes: json::Node[>..] = [];
    var bytes: u8[>..] = [];
    let node, error = json::parse(data, nodes, bytes);
    if error.len > 0 || !store::valid_id(sid) { return; }
    let kind = value::text(node, "sessionUpdate");
    let task = value::text(node, "subagent_id");
    if !store::valid_id(task) { return; }
    let position = index(items, sid, task);
    if kind == "subagent_spawned" {
        if position >= 0 { return; }
        var row = State { started: value::number(node, "startedAt", time_ns() / 1000000), .. };
        row.updated = row.started;
        row.sid.append(sid);
        row.task.append(task);
        let child = value::text(node, "child_session_id");
        if store::valid_id(child) { row.child.append(child); }
        row.role.append(unicode::truncate_utf8(value::text(node, "subagent_type"), row.role.cap));
        row.name.append(unicode::truncate_utf8(value::text(node, "description"), row.name.cap));
        row.command.append(unicode::truncate_utf8(value::text(node, "command"), row.command.cap));
        var removed = -1;
        var completed = 0;
        for last, i in items {
            if last.sid.len == 0 { removed = i; completed = RETAIN; break; }
            if last.finished <= 0 { continue; }
            if removed < 0 || last.finished < items[removed].finished { removed = i; }
            completed++;
        }
        if completed >= RETAIN { items[removed] = row; }
        else { items.push(row); }
        return;
    }
    if position < 0 || items[position].finished > 0 { return; }
    let state: State& = items[position];
    let duration = clamp(value::number(node, "duration_ms", 0), 0, 604800000);
    if state.started < 0 || state.started > 99999999999999 { state.started = time_ns() / 1000000; }
    state.updated = max(state.updated, state.started + duration);
    if kind == "subagent_progress" && state.child.len > 0 && data.len <= state.progress.cap {
        let entry = str("{\"timestamp_ms\":", state.updated, ",\"status\":\"progress\",\"metadata\":", data, "}");
        if state.progress.len + 1 + entry.len > state.progress.cap { state.progress.clear(); }
        if entry.len <= state.progress.cap {
            if state.progress.len > 0 { state.progress.push(','); }
            state.progress.append(entry[..]);
        }
    }
    if kind != "subagent_finished" { return; }
    let status = value::text(node, "status");
    if status != "completed" && status != "stopped" && status != "error" && status != "unresolved" { return; }
    let disposition = value::text(node, "disposition");
    state.finished = max(1, state.updated);
    state.status.clear();
    state.status.append(status);
    state.disposition.clear();
    if disposition.len > 0 && disposition.len <= state.disposition.cap { state.disposition.append(disposition); }
    else { state.disposition.append(terminal_status(status)); }
    state.exit_code = value::number(node, "exitCode", -1);
    let result = value::text(node, "output");
    state.summary.append(unicode::truncate_utf8(if result.len > 0 { result } else { value::text(node, "error") }, state.summary.cap));
}

fn terminal_status(status: const u8[:]) -> const u8[:] {
    return if status == "stopped" { "cancelled" } else if status == "completed" { "completed" }
        else if status == "unresolved" { "unresolved" } else { "failed" };
}

fn resolve(items: const State[:], sid: const u8[:], key: const u8[:]) -> i64 {
    var live = 0;
    var done = 0;
    var identity = -1;
    var running = -1;
    var finished = -1;
    if trim(key).len == 0 { return -1; }
    for row, i in items {
        if row.sid[..] != sid || row.child.len == 0 { continue; }
        if row.task[..] == key { identity = i; break; }
        if row.name[..] != key { continue; }
        if row.finished == 0 && !row.cancelled { live++; running = i; }
        else { done++; finished = i; }
    }
    let choice = policy::child_lookup(identity >= 0, live, done);
    if choice == 1 { return identity; }
    if choice == 2 { return running; }
    if choice == 3 { return finished; }
    return if choice == 0 { -1 } else { -2 };
}

fn snapshot(row: const State&) -> u8[>..] {
    let status = if row.cancelled { "cancelled" } else if row.finished == 0 { "running" } else { terminal_status(row.status) };
    var out = str("{\"task_id\":", value::quoted(row.task)[..], ",\"parent_session_id\":", value::quoted(row.sid)[..],
        ",\"child_session_id\":", value::quoted(row.child)[..], ",\"agent\":", value::quoted(row.role)[..],
        ",\"description\":", value::quoted(row.name)[..], ",\"status\":\"", status,
        "\",\"started_ms\":", row.started, ",\"updated_ms\":", row.updated, ",\"progress\":[", row.progress[..], "]");
    if row.finished > 0 {
        format(out, ",\"finished_ms\":", row.finished, ",\"output\":", value::quoted(row.summary)[..], ",\"success\":", status == "completed");
    }
    out.push('}');
    return out;
}

fn optional(data: const u8[:]) -> u8[>..] {
    return if data.len == 0 { str("null") } else { value::quoted(data) };
}

fn chronological(items: const State[:], sid: const u8[:]) -> i64[>..] {
    var order: i64[>..] = [];
    for item, i in items { if item.sid[..] == sid { order.push(i); } }
    sort(order[..]) { a, b => items[a].started < items[b].started || (items[a].started == items[b].started && a < b) }
    return order;
}

fn listing(items: const State[:], sid: const u8[:]) -> u8[>..] {
    let order = chronological(items, sid);
    if order.len == 0 { return str("No background tasks."); }
    var out = str("Background tasks\n\n");
    for i in order {
        let row: const State& = items[i];
        format(out, "- ", value::quoted(row.task)[..], " · ", value::quoted(row.status)[..], " · ", value::quoted(row.name)[..], "\n");
    }
    return out;
}

fn render(items: const State[:], sid: const u8[:]) -> u8[>..] {
    var out = str("{\"schema\":\"", SCHEMA, "\",\"sessionId\":", value::quoted(sid)[..], ",\"tasks\":[");
    let order = chronological(items, sid);
    for i, n in order {
        let row = items[i];
        if n > 0 { out.push(','); }
        let summary = optional(row.summary);
        let error = if row.status[..] == "error" || row.status[..] == "stopped" || row.status[..] == "unresolved" { summary[..] } else { "null" };
        let finished = if row.finished > 0 { str(row.finished) } else { str("null") };
        let code = if row.exit_code >= 0 { str(row.exit_code) } else { str("null") };
        format(out, "{\"id\":", value::quoted(row.task)[..], ",\"type\":", value::quoted(row.role)[..],
            ",\"description\":", value::quoted(row.name)[..], ",\"status\":", value::quoted(row.status)[..],
            ",\"startedAt\":", row.started, ",\"updatedAt\":", row.updated, ",\"completedAt\":", finished[..]);
        let memory = row.role[..] == "memory_extraction";
        if !memory {
            format(out, ",\"command\":", optional(row.command)[..], ",\"disposition\":", value::quoted(row.disposition)[..],
                ",\"exitCode\":", code[..]);
        }
        format(out, ",\"summary\":", summary[..], ",\"error\":", if memory && row.status[..] != "error" { "null" } else { error },
            ",\"durationMs\":", max(0, row.updated - row.started), "}");
    }
    out.append("]}");
    return out;
}
