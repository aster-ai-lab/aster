namespace checklist;
import std;
import os;
import json;
import .turn;
import .store;
import .config;
import .value;
import .permission_rules;

fn status(name: const u8[:]) -> const u8[:] {
    let code = permissions::lowercase(trim(name));
    if code[..] == "pending" { return "pending"; }
    if code[..] == "in_progress" || code[..] == "in-progress" || code[..] == "active" { return "in_progress"; }
    if code[..] == "completed" || code[..] == "complete" || code[..] == "done" { return "completed"; }
    if code[..] == "failed" || code[..] == "error" { return "failed"; }
    if code[..] == "skipped" { return "skipped"; }
    if code[..] == "cancelled" || code[..] == "canceled" { return "cancelled"; }
    return "";
}

fn render(args: json::Node?, event: u8[>..]&, stored: u8[>..]&, out: u8[>..]&) -> bool {
    let plan = json::member(args, "plan");
    if !plan || !value::is_array(plan) { out.append("plan must be a non-empty array"); return false; }
    var count = 0;
    var done = 0;
    var seen_ids = str("\n");
    var seen_tasks = str("\n");
    var live: u8[>..] = [];
    event.append("{\"sessionUpdate\":\"plan\",\"entries\":[");
    stored.append("{\"plan\":[");
    json::each(plan) { row =>
        let step = trim(value::text(row, "step"));
        let state = status(value::text(row, "status"));
        if step.len == 0 || state.len == 0 || count >= 256 { out.append("Invalid plan step, status or plan size"); return false; }
        var content: u8[>..] = [];
        var length = 0;
        each_utf8(step) { cp => if length < 480 { push_utf8(content, cp); } length++; }
        let requested = trim(value::text(row, "id"));
        let id = if requested.len > 0 { str(requested) } else { str("plan-", count + 1) };
        if id.len > 256 || !config::clean(id) { out.append("Invalid plan step id"); return false; }
        let key = value::quoted(id);
        let label = value::quoted(content);
        if find(seen_ids[..], str("\n", key[..], "\n")[..]) >= 0 || find(seen_tasks[..], str("\n", label[..], "\n")[..]) >= 0 {
            out.append("Each plan step needs a distinct id and content"); return false;
        }
        format(seen_ids, key[..], "\n");
        format(seen_tasks, label[..], "\n");
        if state == "completed" { done++; }
        if state == "in_progress" {
            if live.len != 0 { out.append("At most one plan step may be in progress"); return false; }
            live.append(content[..]);
        }
        let special = state == "failed" || state == "skipped" || state == "cancelled";
        if count > 0 { event.push(','); stored.push(','); }
        format(event, "{\"content\":", label[..], ",\"priority\":\"medium\",\"status\":\"", if special { "completed" } else { state },
            "\",\"_meta\":{\"id\":", key[..]);
        if special { format(event, ",\"asterStatus\":\"", state, "\""); }
        event.append("}}");
        format(stored, "{\"id\":", key[..], ",\"step\":", label[..], ",\"status\":\"", state, "\"}");
        count++;
    }
    if count == 0 { out.append("Provide at least one plan step"); return false; }
    event.append("]}");
    stored.append("]}");
    format(out, "Updated plan: ", done, "/", count, " done");
    if live.len != 0 { format(out, " · in progress: ", live[..]); }
    return true;
}

fn path(directory: const u8[:]) -> u8[>..] {
    return config::join_path(directory, "checklist.k.json");
}

fn restore(directory: const u8[:]) -> u8[>..] {
    var raw: u8[>..] = [];
    if !store::read_bounded(path(directory), 1048576, raw) { return str(""); }
    var nodes: json::Node[>..] = [];
    var buf: u8[>..] = [];
    let args, err = json::parse(raw, nodes, buf);
    var event: u8[>..] = [];
    var stored: u8[>..] = [];
    var text: u8[>..] = [];
    if err.len == 0 && render(args, event, stored, text) && stored[..] == raw[..] { return event; }
    return str("");
}

fn replace(run: const agent::Run&, args: json::Node?, out: u8[>..]&) -> bool {
    var event: u8[>..] = [];
    var stored: u8[>..] = [];
    if !render(args, event, stored, out) { return false; }
    let file = path(run.directory);
    var current: u8[>..] = [];
    if store::read_bounded(file, 1048576, current) && current[..] == stored[..] { return true; }
    if !store::write_private(file, stored) { out.clear(); out.append("Could not save plan"); return false; }
    agent::post(agent::Event { kind: agent::UPDATE, owner: run.owner, data: event[..], .. });
    return true;
}
