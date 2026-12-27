// A confirmed deletion covers the fact journal, FileSessionStore components
// and the pager's separately recorded summary. Validate all identities before
// detaching any paths. A failed rename restores the names already moved.
namespace retirement;
import std;
import os;
import path;
import base64;
import json;
import uuid;
import aster_os;
import .config;
import .effect_log;
import .snapshot_wal;
import .store;
import .value;

fn add(paths: u8[][>..]&, candidate: const u8[:]) {
    for old in paths { if old == candidate { return; } }
    paths.push(candidate);
}

fn owned(file: const u8[:], workspace: const u8[:], id: const u8[:], pager: bool) -> bool {
    var data: u8[>..] = [];
    if !store::read_bounded(file, store::MAX_HISTORY, data) { return false; }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let record, err = json::parse(data, nodes, decoded);
    if err.len != 0 { return false; }
    let session = json::member(record, if pager { "info" } else { "session" });
    if value::text(session, "id") != id { return false; }
    let root = if pager { value::text(session, "cwd") } else { value::text(json::member(session, "config"), "workspace") };
    var canonical: u8[>..] = [];
    return config::clean(root) && realpath(root, canonical) && canonical[..] == workspace;
}

fn recorded(home: const u8[:], workspace: const u8[:], id: const u8[:], paths: u8[][>..]&) -> bool {
    if home.len == 0 || stat_kind(home, false) != 2 { return true; }
    let sessions = config::join_path(home, "sessions");
    if stat_kind(sessions, false) != 2 { return true; }
    var entries: dirscan::Entry[>..] = [];
    if !dirscan::read(sessions, entries) { return false; }
    for entry in entries {
        if entry.kind != 2 { continue; }
        let group = config::join_path(sessions, entry.name);
        if stat_kind(group, false) != 2 { continue; }
        let candidate = config::join_path(group, id);
        if stat_kind(candidate, false) != 2 { continue; }
        let summary = config::join_path(candidate, "summary.json");
        if stat_kind(summary, false) == 0 { continue; }
        if !owned(summary, workspace, id, true) { return false; }
        add(paths, candidate);
    }
    return true;
}

fn components(root: const u8[:], workspace: const u8[:], id: const u8[:], paths: u8[][>..]&) -> bool {
    if stat_kind(root, false) == 0 { return true; }
    if stat_kind(root, false) != 2 || stat_kind(config::join_path(root, "v1/writer_lease.json"), false) != 0 { return false; }
    for legacy in [false, true] {
        let base = if legacy { str(root) } else { config::join_path(root, "v1") };
        if stat_kind(base, false) == 0 { continue; }
        if stat_kind(base, false) != 2 { return false; }
        var key: u8[>..] = [];
        if legacy { key.append(id); }
        else { key.append("id_"); base64::encode_url(key, id); }
        let location = if legacy { str(root) } else { config::join_path(base, "sessions") };
        let file = config::join_path(location, str(key[..], ".json"));
        if stat_kind(location, false) == 0 { continue; }
        if stat_kind(location, false) != 2 { return false; }
        if stat_kind(file, false) == 0 { continue; }
        if !owned(file, workspace, id, false) { return false; }
        add(paths, file);
        for name in ["artifacts", "traces", "verification", "runs", "subagent_tasks"] {
            let dir = config::join_path(base, name);
            if stat_kind(dir, false) == 0 { continue; }
            if stat_kind(dir, false) != 2 { return false; }
            let item = config::join_path(dir, str(key[..], if name == "artifacts" { "" } else { ".json" }));
            let kind = stat_kind(item, false);
            if kind == 0 { continue; }
            if kind != (if name == "artifacts" { 2 } else { 1 }) { return false; }
            add(paths, item);
        }
    }
    return true;
}

// Delete descendants first. Keep directory names length-delimited so a
// newline in an attachment name cannot change which sibling is selected.
fn erase(file: const u8[:]) -> bool {
    if stat_kind(file, false) != 2 { return delete_file(file); }
    var pool = str(file);
    var ends: i64[>..] = [];
    ends.push(0);
    ends.push(file.len);
    var i = 1;
    while i < ends.len {
        let parent = str(pool[ends[i - 1]..ends[i]]);
        if stat_kind(parent, false) != 2 { return false; }
        var entries: dirscan::Entry[>..] = [];
        if !dirscan::read(parent, entries) { return false; }
        for entry in entries {
            if entry.name.len == 0 || entry.name[..] == "." || entry.name[..] == ".." || contains(entry.name, '/') { return false; }
            let child = str(parent[..], "/", entry.name[..]);
            if stat_kind(child, false) == 2 {
                if pool.len + child.len > 67108864 { return false; }
                pool.append(child[..]);
                ends.push(pool.len);
            } else if !delete_file(child) { return false; }
        }
        i++;
    }
    while i > 1 {
        i--;
        if !delete_dir(pool[ends[i - 1]..ends[i]]) { return false; }
    }
    return true;
}

fn remove(workspace: const u8[:], id: const u8[:], configured: const u8[:]) -> bool {
    let _, valid = uuid::parse(id);
    if !valid || !store::valid_id(id) || workspace.len == 0 { return false; }
    let root = config::join_path(workspace, ".aster");
    if stat_kind(root, false) != 0 && stat_kind(root, false) != 2 { return false; }
    var paths: u8[][>..] = [];
    var dir: u8[>..] = [];
    var owner: u64 = 0;
    var writer: u64 = 0;
    defer { filelock::release(writer); filelock::release(owner); }
    if !store::find_folder(root, id, dir) { return false; }
    if dir.len > 0 {
        owner = effects::fence(dir, str("run-owner-", id, ".lock"));
        if owner == 0 { return false; }
        writer = effects::fence(dir, "writer.lock");
        if writer == 0 || !store::matches(dir, workspace, id) { return false; }
        add(paths, dir);
    }
    let flat = config::join_path(root, "effect-log");
    if stat_kind(flat, false) == 2 {
        let legacy = config::join_path(flat, str(id, ".jsonl"));
        if stat_kind(legacy, false) == 1 { add(paths, legacy); }
    }
    let service = store::snapshot_root(configured);
    let local = config::join_path(root, "session-store");
    var leases: u64[>..] = [];
    defer { for handle in leases { filelock::release(handle); } }
    for location, index in [service[..], local[..]] {
        if index > 0 && local[..] == service[..] { continue; }
        if stat_kind(location, false) == 0 { continue; }
        let lease = swalog::acquire(location);
        if lease == 0 { return false; }
        leases.push(lease);
        if !components(location, workspace, id, paths) { return false; }
    }
    for key in ["ASTER_HOME", "GROK_HOME"] {
        var home: u8[>..] = [];
        if env(key, home) && !recorded(home, workspace, id, paths) { return false; }
    }
    let user = config::home();
    if user.len > 0 {
        for name in [".aster", ".grok"] {
            if !recorded(config::join_path(user, name), workspace, id, paths) { return false; }
        }
    }
    if paths.len == 0 { return false; }
    let suffix = str(".deleted-", store::unique()[..]);
    var moved = 0;
    for file in paths {
        let target = str(file, suffix[..]);
        if stat_kind(target, false) != 0 || !rename_file(file, target) {
            for old, i in paths {
                if i >= moved { break; }
                if stat_kind(old, false) == 0 { rename_file(str(old, suffix[..]), old); }
            }
            return false;
        }
        moved++;
    }
    var done = true;
    for file in paths {
        if !erase(str(file, suffix[..])) { done = false; }
    }
    if dir.len > 0 { delete_dir(path::dir(dir)); }
    return done;
}
