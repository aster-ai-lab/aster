namespace store;
import std;
import .store_files;
import os;
import aster_os;
import json;
import time;
import uuid;
import base64;
import crypto;
import .value;
import .config;

fn unique() -> u8[>..] {
    var id: u8[>..] = [];
    uuid::format(uuid::v4(), id);
    return id;
}

fn day() -> u8[>..] {
    let y, m, d, ok = time::local_date();
    var s: u8[10] = [0; 10];
    if !ok { return str(""); }
    time::put_4d(s[..], 0, y);
    s[4] = '-';
    time::put_2d(s[..], 5, m);
    s[7] = '-';
    time::put_2d(s[..], 8, d);
    return str(s[..]);
}

fn valid_id(id: const u8[:]) -> bool {
    if id.len == 0 || id.len > 128 || id[..] == "." || id[..] == ".." { return false; }
    for c in id { if !ascii::is_alnum(c) && c != '-' && c != '_' && c != '.' { return false; } }
    return true;
}

fn save(dir: const u8[:], id: const u8[:], model: const u8[:], history: const u8[:], atomic: bool = true) -> bool {
    if !valid_id(id) || stat_kind(dir, false) != 2 || history.len > MAX_HISTORY - 16384 { return false; }
    var log: u8[>..] = [];
    if !read_bounded(config::join_path(dir, str(id, ".jsonl")), MAX_HISTORY, log) { return false; }
    var hash: u8[>..] = [];
    crypto::sha256_hex(log, hash);
    let snapshot = str("{\"schema\":\"aster.k.history.v1\",\"id\":", value::quoted(id)[..], ",\"model\":", value::quoted(model)[..],
        ",\"facts\":{\"bytes\":", log.len, ",\"sha256\":\"", hash[..], "\"},\"messages\":[", history, "]}");
    let target = config::join_path(dir, "history.k.json");
    if atomic { return write_private(target, snapshot); }
    return write_private_fast(target, snapshot);
}

// New observations may follow the last saved cut. Refuse replacement or
// truncation of a prefix that the context snapshot has already observed.
fn bound(record: json::Node?, raw: const u8[:]) -> bool {
    let binding = json::member(record, "facts");
    if !binding { return true; }
    let end = value::number(binding, "bytes", -1);
    if end < 0 || end > raw.len || (end > 0 && raw[end-1] != '\n') { return false; }
    var hash: u8[>..] = [];
    crypto::sha256_hex(raw[..end], hash);
    return hash[..] == value::text(binding, "sha256");
}

fn verify_source(dir: const u8[:], id: const u8[:], raw: const u8[:]) -> bool {
    let file = config::join_path(dir, "history.k.json");
    if stat_kind(file, false) == 0 { return true; }
    var data: u8[>..] = [];
    if !read_bounded(file, MAX_HISTORY, data) { return false; }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let record, err = json::parse(data, nodes, decoded);
    return err.len == 0 && value::text(record, "id") == id && value::text(record, "schema") == "aster.k.history.v1" && bound(record, raw);
}

fn unused_target(root: const u8[:], id: const u8[:]) -> bool {
    if !valid_id(id) { return false; }
    let kind = stat_kind(root, false);
    if kind == 0 { return true; }
    if kind != 2 { return false; }
    var key = str("session-store/v1/sessions/id_");
    base64::encode_url(key, id);
    key.append(".json");
    if stat_kind(config::join_path(root, key), false) != 0 { return false; }
    let sessions = config::join_path(root, "sessions");
    var dates: dirscan::Entry[>..] = [];
    let folders = stat_kind(sessions, false);
    if folders == 0 { return true; }
    if folders != 2 || !dirscan::read(sessions, dates) { return false; }
    for day in dates {
        if day.name.len != 10 || day.name[4] != '-' || day.name[7] != '-' { continue; }
        if day.kind != 2 || stat_kind(config::join_path(config::join_path(sessions, day.name), id), false) != 0 { return false; }
    }
    return true;
}

fn create(root: const u8[:], workspace: const u8[:], id: const u8[:], model: const u8[:], dir: u8[>..]&, kind: const u8[:] = "",
          facts: const u8[:] = "", history: const u8[:] = "") -> bool {
    if !valid_id(id) || !private_dir(root) { return false; }
    let sessions = config::join_path(root, "sessions");
    let date = day();
    let parent = config::join_path(sessions, date);
    if date.len != 10 || !private_dir(sessions) || !private_dir(parent) { return false; }
    dir.append(config::join_path(parent, id));
    if !os_detail::make_dir_exclusive(dir) || !chmod(dir, 448) { return false; }
    var stamp: u8[>..] = [];
    if !time::format_rfc3339(time::now_unix(), stamp) { return false; }
    let marker = if kind.len > 0 { str(",\"sessionKind\":", value::quoted(kind)[..]) } else { str("") };
    let meta = str("{\"schema\":\"aster.code.session-folder.v1\",\"id\":", value::quoted(id)[..], ",\"created_at\":\"", stamp[..], "\",\"workspace\":", value::quoted(workspace)[..], ",\"effect_log\":\"", id, ".jsonl\"", marker[..], "}\n");
    // Brand-new exclusive directory: write initial files directly; first turn completion syncs durably.
    let journal_path = config::join_path(dir, str(id, ".jsonl"));
    let meta_path = config::join_path(dir, "session.json");
    if !write_file(journal_path, facts) || !chmod(journal_path, 384) || !save(dir, id, model, history, false) { return false; }
    return write_file(meta_path, meta) && chmod(meta_path, 384);
}

fn matches(dir: const u8[:], workspace: const u8[:], id: const u8[:]) -> bool {
    var data: u8[>..] = [];
    if !read_bounded(config::join_path(dir, "session.json"), 65536, data) { return false; }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let meta, err = json::parse(data, nodes, decoded);
    return err.len == 0 && value::text(meta, "id") == id && value::text(meta, "workspace") == workspace && value::text(meta, "schema") == "aster.code.session-folder.v1";
}

fn locate(root: const u8[:], workspace: const u8[:], id: const u8[:], dir: u8[>..]&) -> bool {
    return find_folder(root, id, dir) && dir.len > 0 && matches(dir, workspace, id);
}

// Retirement must distinguish a missing journal from a conflicting record.
fn find_folder(root: const u8[:], id: const u8[:], dir: u8[>..]&) -> bool {
    if !valid_id(id) { return false; }
    if stat_kind(root, false) == 0 { return true; }
    if stat_kind(root, false) != 2 { return false; }
    let sessions = config::join_path(root, "sessions");
    if stat_kind(sessions, false) == 0 { return true; }
    var listing: dirscan::Entry[>..] = [];
    if stat_kind(sessions, false) != 2 || !dirscan::read(sessions, listing) { return false; }
    for entry in listing {
        let date = entry.name[..];
        if date.len != 10 || date[4] != '-' || date[7] != '-' { continue; }
        let parent = config::join_path(sessions, date);
        let candidate = config::join_path(parent, id);
        if stat_kind(parent, false) == 2 && stat_kind(candidate, false) != 0 {
            if dir.len != 0 || stat_kind(candidate, false) != 2 { return false; }
            dir.append(candidate[..]);
        }
    }
    return true;
}

fn text_content(content: json::Node?) -> u8[>..] {
    var s: u8[>..] = [];
    guard content else { return s; }
    let plain, ok = json::as_string(content);
    if ok { s.append(plain); return s; }
    json::each(content) { part =>
        if value::text(part, "type") == "text" { s.append(value::text(part, "text")); }
    }
    return s;
}

fn snapshot_root(configured: const u8[:]) -> u8[>..] {
    if configured.len > 0 { return str(configured); }
    return config::join_path(product_home(), "session-store");
}

fn snapshot_path(root: const u8[:], id: const u8[:]) -> u8[>..] {
    var name = str("v1/sessions/id_");
    base64::encode_url(name, id);
    name.append(".json");
    return config::join_path(root, name);
}

fn snapshot_dir(root: const u8[:]) -> bool {
    return stat_kind(root, false) == 2 && stat_kind(config::join_path(root, "v1"), false) == 2 &&
        stat_kind(config::join_path(root, "v1/sessions"), false) == 2;
}

fn separator(history: u8[>..]&) {
    if history.len != 0 { history.push(','); }
}

// Preserve original tool ids and the order of multi-call replies. A Rust
// user message can carry several tool results and a subsequent instruction.
fn restore(msg: json::Node?, history: u8[>..]&) -> bool {
    let role = value::text(msg, "role");
    if role != "user" && role != "assistant" { return role == "system"; }
    let content = json::member(msg, "content");
    guard content else { return false; }
    let text = text_content(content);
    var calls: u8[>..] = [];
    var native: u8[>..] = [];
    if value::is_array(content) {
        json::each(content) { part =>
            let kind = value::text(part, "type");
            if kind == "tool_use" {
                let id = value::text(part, "id");
                let name = value::text(part, "name");
                let input = json::member(part, "input");
                if role != "assistant" || id.len == 0 || name.len == 0 || !input { return false; }
                separator(calls);
                format(calls, "{\"type\":\"function\",\"id\":", value::quoted(id)[..], ",\"function\":{\"name\":",
                    value::quoted(name)[..], ",\"arguments\":", value::quoted(value::encode(input))[..], "}}");
            } else if kind == "gemini_state" {
                let state = json::member(part, "state");
                if role != "assistant" || native.len > 0 || !value::is_object(state) { return false; }
                value::write(native, state);
            } else if kind == "tool_result" {
                let id = value::text(part, "tool_use_id");
                if role != "user" || id.len == 0 { return false; }
                separator(history);
                format(history, "{\"role\":\"tool\",\"tool_call_id\":", value::quoted(id)[..], ",\"content\":",
                    value::quoted(text_content(json::member(part, "content")))[..], "}");
            }
        }
    }
    if text.len > 0 || calls.len > 0 || native.len > 0 {
        separator(history);
        format(history, "{\"role\":\"", role, "\",\"content\":", value::quoted(text)[..]);
        if calls.len > 0 { format(history, ",\"tool_calls\":[", calls[..], "]"); }
        if native.len > 0 { format(history, ",\"_aster_gemini\":", native[..]); }
        history.push('}');
    }
    return true;
}

fn newer(raw: const u8[:]) -> bool {
    for line in split(raw, '\n') {
        if line.len == 0 { continue; }
        var table: json::Node[>..] = [];
        var buf: u8[>..] = [];
        let fact, issue = json::parse(line, table, buf);
        let kind = value::text(fact, "type");
        if issue.len == 0 && (kind == "turn.complete" || kind == "compaction.done") { return true; }
    }
    return false;
}

// Read migrated snapshots from the host store. Early local versions used
// a workspace store, whose id and workspace still require validation.
fn load_product(root: const u8[:], workspace: const u8[:], id: const u8[:], history: u8[>..]&, model: u8[>..]&, configured: const u8[:]) -> bool {
    let service = snapshot_root(configured);
    let location = if stat_kind(snapshot_path(service, id), false) != 0 { str(service[..]) } else { config::join_path(root, "session-store") };
    var data: u8[>..] = [];
    if !snapshot_dir(location) || !read_bounded(snapshot_path(location, id), MAX_HISTORY, data) { return false; }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let record, error = json::parse(data, nodes, decoded);
    if error.len != 0 || !legacy_schema(record) { return false; }
    let session = json::member(record, "session");
    if value::text(json::member(session, "config"), "workspace") != workspace || value::text(session, "id") != id { return false; }
    model.append(value::text(session, "model_name"));
    let messages = json::member(session, "messages");
    guard messages else { return false; }
    if !value::is_array(messages) { return false; }
    json::each(messages) { m =>
        if !restore(m, history) { return false; }
    }
    return true;
}

fn load(root: const u8[:], dir: const u8[:], workspace: const u8[:], id: const u8[:], history: u8[>..]&, model: u8[>..]&, configured: const u8[:] = "") -> bool {
    var offset = -1;
    return load_bound(root, dir, workspace, id, history, model, configured, offset);
}

fn load_bound(root: const u8[:], dir: const u8[:], workspace: const u8[:], id: const u8[:], history: u8[>..]&, model: u8[>..]&, configured: const u8[:], offset: i64&) -> bool {
    if !valid_id(id) || !matches(dir, workspace, id) { return false; }
    let file = config::join_path(dir, "history.k.json");
    if stat_kind(file, false) == 0 { return load_product(root, workspace, id, history, model, configured); }
    var data: u8[>..] = [];
    if !read_bounded(file, MAX_HISTORY, data) { return false; }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let record, error = json::parse(data, nodes, decoded);
    if error.len != 0 || value::text(record, "schema") != "aster.k.history.v1" || value::text(record, "id") != id { return false; }
    var facts: u8[>..] = [];
    if !read_bounded(config::join_path(dir, str(id, ".jsonl")), MAX_HISTORY, facts) || !bound(record, facts) { return false; }
    let cut = value::number(json::member(record, "facts"), "bytes", facts.len);
    if cut < facts.len && newer(facts[cut..]) && stat_kind(snapshot_path(snapshot_root(configured), id), false) != 0 {
        return load_product(root, workspace, id, history, model, configured);
    }
    offset = cut;
    model.append(value::text(record, "model"));
    let messages = json::member(record, "messages");
    guard messages else { return false; }
    if !value::is_array(messages) { return false; }
    json::each(messages) { m =>
        let role = value::text(m, "role");
        if role == "user" || role == "assistant" || role == "tool" {
            separator(history);
            value::write(history, m);
        }
    }
    return true;
}

fn legacy_schema(record: json::Node?) -> bool {
    let session = json::member(record, "session");
    let durable = json::member(session, "durable_source");
    let revision = value::number(record, "schema_version");
    return (revision == 1 && value::encode(durable)[..] == "null") || (revision == 2 && value::is_object(durable));
}
