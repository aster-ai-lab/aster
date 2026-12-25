namespace memory;
import std;
import os;
import json;
import time;
import text.unicode;
import aster_vec;
import aster_os;
import .config;
import .value;
import .memory_store;
import .memory_record;
import .memory_import;
import .memory_view;
import .memory_rank;

fn error(code: const u8[:], text: const u8[:]) -> u8[>..] {
    return str("{\"Err\":{\"code\":", value::quoted(code)[..], ",\"message\":", value::quoted(text)[..], "}}");
}

fn valid_token(s: const u8[:]) -> bool {
    if s.len != 64 { return false; }
    for ch in s { if !(ch >= '0' && ch <= '9') && !(ch >= 'a' && ch <= 'f') { return false; } }
    return true;
}

fn valid_request(req: json::Node?) -> bool {
    let op = value::text(req, "operation");
    let field = json::member(req, "query");
    let query = value::text(req, "query");
    if op == "list" {
        if !keys_valid(req, " operation query memory_type cursor created_after created_before ") || !string(field) || query.len > 1024 { return false; }
        let cursor = json::member(req, "cursor");
        if !nullish(cursor) && (!string(cursor) || value::text(req, "cursor").len > 512) { return false; }
        if !nullish(json::member(req, "memory_type")) && !kind_valid(value::text(req, "memory_type")) { return false; }
        var seconds = 0;
        for key in ["created_after", "created_before"] {
            let stamp = value::text(req, key);
            if !nullish(json::member(req, key)) && (stamp.len > 64 || !time::parse_rfc3339(stamp, seconds)) { return false; }
        }
        let before = value::text(req, "created_before");
        return before.len == 0 || !newer(value::text(req, "created_after"), before);
    }
    if op == "search" {
        let limit = value::number(req, "limit");
        return keys_valid(req, " operation query limit ") && trim(query).len != 0 && !contains(query, 0) &&
            unicode::rune_count(query) <= 2000 && limit > 0 && limit <= 12;
    }
    if !avec::valid_id(value::text(req, "id")) { return false; }
    if op == "read" { return keys_valid(req, " operation id "); }
    if !valid_token(value::text(req, "revision")) { return false; }
    if op == "delete" { return keys_valid(req, " operation id revision "); }
    return op == "update" && keys_valid(req, " operation id revision content ") &&
        string(json::member(req, "content")) && value::text(req, "content").len <= 65536;
}

fn page_offset(req: json::Node?, filter: const u8[:], revision: i64) -> i64 {
    if nullish(json::member(req, "cursor")) { return 0; }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let cursor, err = json::parse(value::text(req, "cursor"), nodes, decoded);
    let offset = value::number(cursor, "offset", -1);
    let gen = value::number(cursor, "generation", -1);
    if err.len > 0 || !keys_valid(cursor, " generation filter offset ") || offset < 0 || gen < 0 || !string(json::member(cursor, "filter")) { return -1; }
    if gen != revision || value::text(cursor, "filter") != filter { return -2; }
    return offset;
}

struct Hit {
    id: u8[..256],
    index: i64,
    score: i64,
}

fn page(view: View&, root: const u8[:], c: const avec::Collection&, req: json::Node?, search: bool) -> u8[>..] {
    let query = folded(trim(value::text(req, "query")), search);
    let kind = value::text(req, "memory_type");
    let after = value::text(req, "created_after");
    let before = value::text(req, "created_before");
    let filter = if search { str("") } else { digest(str("[", value::quoted(root)[..], ",", value::quoted(query)[..], ",",
        value::encode(json::member(req, "memory_type"))[..], ",", value::encode(json::member(req, "created_after"))[..], ",",
        value::encode(json::member(req, "created_before"))[..], "]")) };
    let offset = page_offset(req, filter, c.revision);
    if offset == -2 { return error("conflict", "Memory catalog changed. Refresh the list."); }
    if offset < 0 { return error("invalid", "Invalid memory cursor."); }
    var hits: Hit[>..] = [];
    let limit = if search { value::number(req, "limit") } else { 50 };
    if search {
        var selected: i64[>..] = [];
        if !collect_ranks(view, c, query, limit, selected) { return error("limit", "Memory ranking exceeded the query budget."); }
        for i in selected { hits.push(Hit { id: c.docs[i].id, index: i, score: 0 }); }
    }
    var scanned = 0;
    let wanted = value::quoted(kind);
    for item, i in c.docs {
        if search { break; }
        if !item.active { continue; }
        let details = project(view, root, c, i);
        if details.len == 0 { return error("failed", "Invalid stored memory record."); }
        scanned += details.len;
        if scanned > 16777216 { return error("limit", "Memory inspection exceeds 16 MiB."); }
        if kind.len > 0 && avec::field(c, item.kind) != wanted[..] { continue; }
        let stamp = avec::field(c, item.stamp);
        if newer(after, stamp) || (before.len > 0 && newer(stamp, before)) { continue; }
        if query.len > 0 && find(folded(avec::field(c, item.content))[..], query[..]) < 0 { continue; }
        hits.push(Hit { id: item.id, index: i, score: 0 });
    }
    if offset > hits.len { return error("invalid", "Cursor is outside the catalog."); }
    if !search { sort(hits[..]) { a, b => compare(a.id, b.id) < 0 } }
    var rows: u8[>..] = [];
    var end = offset;
    while end < hits.len && end - offset < limit {
        let data = project(view, root, c, hits[end].index);
        if data.len == 0 { return error("failed", "Invalid stored memory record."); }
        if !search && rows.len + data.len - (end - offset) + 1 > 262144 && end > offset { break; }
        if end > offset { rows.push(','); }
        rows.append(data[..]);
        end++;
    }
    if search { return str("{\"Ok\":{\"operation\":\"search\",\"items\":[", rows[..], "]}}"); }
    var next: u8[>..] = [];
    if end >= hits.len { next.append("null"); }
    else { json::format_string(next, str("{\"generation\":", c.revision, ",\"filter\":\"", filter[..], "\",\"offset\":", end, "}")); }
    return str("{\"Ok\":{\"operation\":\"list\",\"items\":[", rows[..], "],\"total\":", hits.len, ",\"next_cursor\":", next[..], "}}");
}

fn manage(dir: const u8[:], req: json::Node?) -> u8[>..] {
    var c = avec::Collection { .. };
    var view = View { .. };
    return manage_with(dir, req, view, c);
}

fn manage_with(dir: const u8[:], req: json::Node?, view: View&, c: avec::Collection&) -> u8[>..] {
    if !valid_request(req) { return error("invalid", "Invalid memory operation or arguments."); }
    let root = config::join_path(dir, "durable_memory");
    let lock = acquire(dir, root);
    if lock == 0 { return error("busy", "Memory owner is unavailable."); }
    defer filelock::release(lock);
    let op = value::text(req, "operation");
    let readonly = op == "list" || op == "search" || op == "read";
    let cacheable = readonly && stat_kind(config::join_path(dir, "items"), false) == 0;
    if !cacheable || !unchanged(view, root) {
        invalidate(view, c);
        view.observing = cacheable;
        if !read_view(root, c, view) || !import_items(dir, root, c) {
            invalidate(view, c);
            return error("failed", "Cannot read the durable memory collection safely.");
        }
        if view.observing && view.sources.len > 0 { view.root.append(root); }
        view.observing = false;
    }
    if op == "list" || op == "search" { return page(view, root, c, req, op == "search"); }
    let id = value::text(req, "id");
    let i = avec::find_id(c, id);
    if i < 0 || !c.docs[i].active { return error("missing", "Memory record unavailable."); }
    let original = project(view, root, c, i);
    if original.len == 0 { return error("failed", "Invalid stored memory record."); }
    if op == "read" { return str("{\"Ok\":{\"operation\":\"read\",\"item\":", original[..], "}}"); }
    if value::text(req, "revision") != revision(root, c, c.docs[i])[..] {
        return error("conflict", "Memory record changed. Inspect it again.");
    }
    if op == "delete" {
        c.docs[i].active = false;
        c.docs[i].dirty = true;
        if !publish(root, c) { return error("failed", "Cannot publish the deletion."); }
        return str("{\"Ok\":{\"operation\":\"delete\",\"id\":", value::quoted(id)[..], "}}");
    }
    let content = value::text(req, "content");
    let old = avec::field(c, c.docs[i].content);
    var bytes = content.len - old.len;
    for item, j in c.docs {
        if !item.active { continue; }
        let stored = avec::field(c, item.content);
        if i != j && trim(old) != trim(content) && trim(stored) == trim(content) {
            return error("conflict", "Another memory already contains this text.");
        }
        bytes += inspect(root, c, item).len;
    }
    if bytes > 16777216 { return error("limit", "Memory catalog exceeds 16 MiB."); }
    let location = avec::put(c, content);
    c.docs[i].content = location;
    c.docs[i].dirty = true;
    let updated = inspect(root, c, c.docs[i]);
    if updated.len == 0 { return error("limit", "Memory detail exceeds inspection limits."); }
    if !publish(root, c) { return error("failed", "Cannot publish the update."); }
    return str("{\"Ok\":{\"operation\":\"update\",\"item\":", updated[..], "}}");
}

fn execute(dir: const u8[:], request: const u8[:]) -> u8[>..] {
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let req, err = json::parse(request, nodes, decoded);
    if err.len > 0 { return error("invalid", "Invalid memory request."); }
    return manage(dir, req);
}
