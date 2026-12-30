// Deterministic Desktop session grouping shared by the K host and tests.
// The input is the existing threads.list result. The output adds a stable
// Harness -> project -> session projection without changing thread records.
namespace session_groups;

import std;
import json;
import text.unicode;
import .value;

const MAX_THREADS = 400;
const MAX_GROUPS = 64;
const MAX_PROJECTS = 256;
const MAX_STATE = 65536;

struct Thread {
    harness: u8[..128] = "",
    project: u8[..4096] = "",
    encoded: u8[..1048576] = "",
}

struct Project {
    path: u8[..4096] = "",
    threads: i64[..400] = [],
}

struct Harness {
    id: u8[..128] = "",
    threads: i64[..400] = [],
    projects: Project[..256] = [],
}

fn valid_state_key(key: const u8[:]) -> bool {
    let known = starts_with(key, "harness:") || starts_with(key, "project:");
    return known && key.len > 0 && key.len <= 4096 && unicode::valid_utf8(key) && find(key, "\n") < 0 && find(key, "\r") < 0;
}

fn state_flag(state: const u8[:], key: const u8[:], field: const u8[:]) -> bool {
    var result = false;
    if !valid_state_key(key) || state.len > MAX_STATE { return false; }
    for line in split(state, '\n') {
        if line.len == 0 { continue; }
        var nodes: json::Node[>..] = [];
        var decoded: u8[>..] = [];
        let row, err = json::parse(line, nodes, decoded);
        if err.len == 0 && value::text(row, "key") == key { result = value::flag(row, field); }
    }
    return result;
}

fn state_hidden(state: const u8[:], key: const u8[:]) -> bool {
    return state_flag(state, key, "hidden");
}

fn state_collapsed(state: const u8[:], key: const u8[:]) -> bool {
    return state_flag(state, key, "collapsed");
}

fn harness_name(id: const u8[:], out: u8[>..]&) {
    out.clear();
    if id == "aster" { out.append("Aster"); }
    else if id == "claude" { out.append("Claude"); }
    else if id == "codex" { out.append("Codex"); }
    else { out.append(id); }
}

fn project_name(project: const u8[:], out: u8[>..]&) {
    out.clear();
    if project.len == 0 { out.append("Unassigned"); return; }
    var slash = -1;
    for i in project.len { if project[i] == '/' { slash = i; } }
    if slash >= 0 && slash + 1 < project.len { out.append(project[slash + 1..]); }
    else { out.append(project); }
}

fn find_harness(groups: const Harness[:], id: const u8[:]) -> i64 {
    for group, i in groups { if group.id[..] == id { return i; } }
    return -1;
}

fn find_project(projects: const Project[:], path: const u8[:]) -> i64 {
    for project, i in projects { if project.path[..] == path { return i; } }
    return -1;
}

fn append_thread_list(out: u8[>..]&, rows: const Thread[:], indexes: const i64[:]) {
    out.push('[');
    var first = true;
    for index in indexes {
        if index < 0 || index >= rows.len { continue; }
        if !first { out.push(','); }
        first = false;
        out.append(rows[index].encoded[..]);
    }
    out.push(']');
}

fn grouped_result(rows: const Thread[:], groups: const Harness[:], state: const u8[:], out: u8[>..]&) {
    out.clear();
    out.append("{\"groups\":[");
    var first_group = true;
    for group in groups {
        let harness_key = str("harness:", group.id[..]);
        if state_hidden(state, harness_key[..]) { continue; }
        if !first_group { out.push(','); }
        first_group = false;
        var name: u8[>..] = [];
        harness_name(group.id[..], name);
        format(out, "{\"id\":", value::quoted(harness_key)[..], ",\"harnessId\":",
            value::quoted(group.id[..]), ",\"name\":", value::quoted(name[..]),
            ",\"collapsed\":", state_collapsed(state, harness_key[..]),
            ",\"hidden\":false,\"projects\":[");
        var first_project = true;
        for project in group.projects {
            let project_key = str("project:", group.id[..], ":", project.path[..]);
            if state_hidden(state, project_key[..]) { continue; }
            if !first_project { out.push(','); }
            first_project = false;
            var project_label: u8[>..] = [];
            project_name(project.path[..], project_label);
            format(out, "{\"id\":", value::quoted(project_key)[..], ",\"path\":",
                if project.path.len > 0 { value::quoted(project.path[..]) } else { str("null") },
                ",\"name\":", value::quoted(project_label[..]), ",\"collapsed\":",
                state_collapsed(state, project_key[..]), ",\"hidden\":false,\"threads\":");
            append_thread_list(out, rows, project.threads[..]);
            out.push('}');
        }
        out.append("]}");
    }
    format(out, "],\"threadCount\":", rows.len, "}");
}

// Group an existing threads.list response. The optional state is a JSONL
// append log with one record per key, where the newest record wins.
fn grouped_json(threads_json: const u8[:], state: const u8[:], out: u8[>..]&) -> bool {
    out.clear();
    if threads_json.len > 16777216 || state.len > MAX_STATE { return false; }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root, err = json::parse(threads_json, nodes, decoded);
    if err.len != 0 { return false; }
    let entries = if value::is_array(root) { root } else { json::member(root, "threads") };
    if !entries || !value::is_array(entries) { return false; }
    var rows: Thread[>..] = [];
    json::each(entries) { item =>
        if rows.len < MAX_THREADS {
            let id = value::text(item, "agentId");
            let harness = if id.len > 0 { id } else { "aster" };
            let cwd = value::text(item, "cwd");
            rows.push(Thread { harness: str(harness), project: str(cwd), encoded: str(value::encode(item)) });
        }
    }
    var groups: Harness[>..] = [];
    for row, row_index in rows {
        var gi = find_harness(groups[..], row.harness[..]);
        if gi < 0 {
            if groups.len >= MAX_GROUPS { continue; }
            groups.push(Harness { id: str(row.harness[..]), threads: [], projects: [] });
            gi = groups.len - 1;
        }
        groups[gi].threads.push(row_index);
        var pi = find_project(groups[gi].projects[..], row.project[..]);
        if pi < 0 {
            if groups[gi].projects.len >= MAX_PROJECTS { continue; }
            groups[gi].projects.push(Project { path: str(row.project[..]), threads: [] });
            pi = groups[gi].projects.len - 1;
        }
        groups[gi].projects[pi].threads.push(row_index);
    }
    grouped_result(rows[..], groups[..], state, out);
    return true;
}

fn append_state(current: const u8[:], key: const u8[:], collapsed: bool, hidden: bool, out: u8[>..]&) -> bool {
    out.clear();
    if current.len > MAX_STATE || !valid_state_key(key) { return false; }
    out.append(current);
    if out.len > 0 && out[out.len - 1] != '\n' { out.push('\n'); }
    format(out, "{\"key\":", value::quoted(key)[..], ",\"collapsed\":", collapsed, ",\"hidden\":", hidden, "}\n");
    return out.len <= MAX_STATE;
}
