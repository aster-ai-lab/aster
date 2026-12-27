namespace feedback;
import std;
import os;
import time;
import uuid;
import json;
import text.unicode;
import aster_json;
import aster_os;
import aster_core.config_paths;
import aster_core.store_files;
import aster_acp_client.session_selection;
import .host_service;

const MAX_TEXT = 65536;
const MAX_FILE = 8388608;
const MAX_COUNT = 1000;

struct Reference {
    id: u8[..128] = "",
    revision: i64 = 0,
}

fn category(index: i64) -> const u8[:] {
    return if index == 1 { "idea" } else if index == 2 { "missing_capability" } else { "bug" };
}

fn valid(text: const u8[:]) -> bool {
    if text.len > MAX_TEXT || trim(text).len == 0 { return false; }
    var pos = 0;
    var cp: u32 = 0;
    var width = 0;
    while pos < text.len {
        if !unicode::decode_rune(text, pos, cp, width) || (cp < 32 && cp != 9 && cp != 10 && cp != 13) ||
           (cp >= 127 && cp <= 159) { return false; }
        pos += width;
    }
    return true;
}

fn submit(sid: const u8[:], message: const u8[:], index: i64, draft: bool) -> bool {
    if !valid(message) { return false; }
    let data = str("{\"sessionId\":", value::quoted(sid), ",\"clientType\":\"tui\",\"feedbackType\":\"text\",\"feedbackText\":",
                   value::quoted(message), ",\"metadata\":{\"structured_feedback\":{\"schema_version\":1,\"source\":\"",
                   if draft { "draft" } else { "write" }, "\",\"type\":\"", category(index), "\"}}}");
    var body: u8[>..] = [];
    let status = host_service::exchange("POST", "/feedback", data, body);
    if status < 200 || status >= 300 { return false; }
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let response, err = json::parse(body, nodes, strings);
    return err.len == 0 && trim(value::text(response, "feedbackId")).len > 0;
}

fn directory(workspace: const u8[:], sid: const u8[:]) -> u8[>..] {
    let _, ok = uuid::parse(sid);
    var work: u8[>..] = [];
    if !ok || !realpath(workspace, work) { return []; }
    let name, hashed = projection::folder(work);
    let home = store::product_home();
    let root = config::join_path(home, "sessions");
    let project = config::join_path(root, name);
    let dir = config::join_path(project, sid);
    for part in [home[..], root[..], project[..], dir[..]] {
        if stat_kind(part, false) != 2 { return []; }
    }
    if hashed {
        var cwd: u8[>..] = [];
        let marker = config::join_path(project, ".cwd");
        if !store::read_bounded(marker, 4096, cwd) || cwd[..] != work[..] { return []; }
    }
    return dir;
}

fn read(dir: const u8[:], data: u8[>..]&) -> bool {
    if dir.len == 0 { return false; }
    let file = config::join_path(dir, "feedback_drafts.json");
    if stat_kind(file, false) == 0 {
        data.append("""{"schema_version":1,"drafts":[]}""");
        return true;
    }
    return store::read_bounded(file, MAX_FILE, data);
}

fn details(item: json::Node?) -> const u8[:] {
    let text, ok = json::as_string(json::member(item, "details"));
    return if ok { text } else { value::text(item, "text") };
}

fn title(item: json::Node?) -> const u8[:] {
    let label, ok = json::as_string(json::member(item, "title"));
    return if ok { label } else { value::text(item, "text") };
}

// Do not overwrite unfamiliar or damaged draft documents.
fn count(document: json::Node?) -> i64 {
    if !value::fields(document, " schema_version drafts ") || value::number(document, "schema_version") != 1 { return -1; }
    let rows = json::member(document, "drafts");
    guard rows else { return -1; }
    if !value::is_array(rows) { return -1; }
    var ids: u8[>..] = [];
    var total = 0;
    json::each(rows) { item =>
        let id = value::text(item, "id");
        let kind = value::text(item, "type");
        let key = str("\n", id, "\n");
        if id.len > 128 || !valid(id) || contains(id, '\n') || find(ids, key) >= 0 ||
           value::number(item, "revision") <= 0 || value::number(item, "created_at", -1) < 0 ||
           !valid(title(item)) || !valid(details(item)) || total >= MAX_COUNT ||
           (kind.len > 0 && kind != "bug" && kind != "idea" && kind != "missing_capability") { return -1; }
        ids.append(key[..]);
        total++;
    }
    return total;
}

fn load(data: const u8[:], choice: i64, reference: Reference&, index: i64&, message: u8[>..]&) -> bool {
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let doc, err = json::parse(data, nodes, strings);
    if err.len != 0 || choice < 0 || choice >= count(doc) { return false; }
    let rows = json::member(doc, "drafts");
    guard rows else { return false; }
    var pos = 0;
    json::each(rows) { item =>
        if pos == choice {
            let kind = value::text(item, "type");
            index = if kind == "idea" { 1 } else if kind == "missing_capability" { 2 } else { 0 };
            reference.id.clear();
            reference.id.append(value::text(item, "id"));
            reference.revision = value::number(item, "revision");
            message.append(details(item));
            return true;
        }
        pos++;
    }
    return false;
}

// Re-read under the session draft lock. Only replace the exact revision
// reviewed in Write. A newer draft remains available after a successful send.
fn save(dir: const u8[:], reference: const Reference&, index: i64, message: const u8[:], sent: bool) -> bool {
    if dir.len == 0 || !valid(message) { return false; }
    let lock = config::join_path(dir, ".feedback_drafts.lock");
    if stat_kind(lock, false) == 0 { store::publish_new(lock, ""); }
    let handle = filelock::acquire(lock, true);
    if handle == 0 { return false; }
    defer filelock::release(handle);
    var data: u8[>..] = [];
    if !read(dir, data) { return false; }
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let doc, err = json::parse(data, nodes, strings);
    let total = count(doc);
    if err.len != 0 || total < 0 || (reference.id.len == 0 && (sent || total >= MAX_COUNT)) { return false; }
    var result = str("{\"schema_version\":1,\"drafts\":[");
    var kept = 0;
    var matched = false;
    let rows = json::member(doc, "drafts");
    guard rows else { return false; }
    json::each(rows) { item =>
        if value::text(item, "id") == reference.id[..] {
            if value::number(item, "revision") != reference.revision { return false; }
            matched = true;
            if !sent {
                if reference.revision == 9223372036854775807 { return false; }
                if kept > 0 { result.push(','); }
                format(result, "{\"title\":", value::quoted(title(item)), ",\"details\":", value::quoted(message),
                       ",\"type\":\"", category(index), "\",\"revision\":", reference.revision + 1);
                json::each(item) { field =>
                    if field.key != "title" && field.key != "details" && field.key != "text" &&
                       field.key != "type" && field.key != "revision" {
                        result.push(',');
                        json::format_key(result, field.key);
                        value::write(result, field);
                    }
                }
                result.push('}');
                kept++;
            }
        } else {
            if kept > 0 { result.push(','); }
            value::write(result, item);
            kept++;
        }
    }
    if reference.id.len != 0 && !matched { return false; }
    if !sent && !matched {
        var id: u8[>..] = [];
        uuid::format(uuid::v4(), id);
        let created = time::wall_ns() / 1000000000;
        if kept > 0 { result.push(','); }
        let first, _, _ = split_once(trim(message), '\n');
        format(result, "{\"id\":", value::quoted(id), ",\"title\":", value::quoted(trim(first)),
               ",\"details\":", value::quoted(message), ",\"type\":\"", category(index),
               "\",\"created_at\":", created, ",\"revision\":1}");
    }
    result.append("]}\n");
    return result.len <= MAX_FILE && store::write_private(config::join_path(dir, "feedback_drafts.json"), result);
}
