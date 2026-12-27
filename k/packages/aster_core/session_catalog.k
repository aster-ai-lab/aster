// The pager is a bounded, read-only projection of the original JSONL facts.
// Opening a writer or repairing a broken session during discovery is forbidden.
namespace inventory;
import std;
import os;
import aster_os;
import json;
import crypto;
import time;
import text.unicode;
import .value;
import .store_files;
import .config_paths;

const SCHEMA = "aster.code.session-catalog.v1";
const MAX_LOG = 16777216;

struct Query {
    shell: bool = false,
    limit: i64 = 30,
    headless: u8[..8] = "include",
    needle: u8[..4096] = "",
    facets: u8[..64] = "null",
    build: bool = true,
}

struct Row {
    component: u8[..128] = "",
    updated: i64 = 0,
    nanos: u64 = 0,
    offset: i64 = 0,
    length: i64 = 0,
    kind: i64 = 0,
    valid: bool = false,
}

root struct Scan {
    rows: Row[>..] = [],
    payload: u8[>..] = [],
    remaining: i64 = 67108864,
    entries: i64 = 4096,
    incomplete: bool = false,
    skipped: i64 = 0,
}

struct Summary {
    prompt: u8[..4096] = "",
    first: bool = false,
    truncated: bool = false,
    facts: i64 = 0,
    messages: i64 = 0,
}

fn present(node: json::Node?) -> bool {
    guard node else { return false; }
    match node.val { Null => { return false; }, _ => { return true; }, }
}

fn parse(params: json::Node?, query: Query&) -> bool {
    if !value::fields(params, " cwd limit query headless allowRelax _meta ") { return false; }
    for key in ["cwd", "query", "headless"] {
        let node = json::member(params, key);
        let _, string = json::as_string(node);
        if present(node) && !string { return false; }
    }
    let needle = value::text(params, "query");
    if needle.len > 4096 { return false; }
    query.needle.append(needle);
    if present(json::member(params,"limit")) {
        query.limit = value::number(params,"limit");
        if query.limit < 1 || query.limit > 100 { return false; }
    }
    let _, flag = json::as_bool(json::member(params,"allowRelax"));
    if present(json::member(params,"allowRelax")) && !flag { return false; }
    if present(json::member(params,"headless")) {
        let headless = value::text(params,"headless");
        if headless != "include" && headless != "exclude" && headless != "only" { return false; }
        query.headless.clear(); query.headless.append(headless);
    }
    let meta = json::member(params,"_meta");
    if !present(meta) { return true; }
    if !value::fields(meta, " aster/facetFilters ") { return false; }
    let filter = json::member(meta,"aster/facetFilters");
    if !present(filter) { return true; }
    let list = json::member(filter,"kind");
    guard list else { return false; }
    if !value::fields(filter, " kind ") || !value::is_array(list) { return false; }
    var count = 0;
    query.build = false;
    json::each(list) { item =>
        let facet, valid = json::as_string(item);
        count++;
        if !valid || count > 2 || (facet != "build" && facet != "chat") { return false; }
        if facet == "build" { query.build = true; }
    }
    query.facets.clear();
    query.facets.append(value::encode(list)[..]);
    return true;
}

fn valid_name(name: const u8[:]) -> bool {
    if name.len < 1 || name.len > 128 || name == "." || name == ".." { return false; }
    for c in name { if !ascii::is_alnum(c) && !contains("_.:-", c) { return false; } }
    return true;
}

fn component(id: const u8[:]) -> u8[>..] {
    if valid_name(id) { return str(id); }
    if id.len == 0 || id.len > 4096 || id == "." || id == ".." { return str(""); }
    let alphabet = "0123456789abcdef";
    var encoded = str("s-");
    for c in id[..min(id.len,63)] {
        encoded.push(alphabet[c >> 4]);
        encoded.push(alphabet[c & 15]);
    }
    return encoded;
}

fn visit(scan: Scan&) -> bool {
    if scan.entries == 0 { scan.incomplete = true; return false; }
    scan.entries--;
    return true;
}

fn skip(scan: Scan&) {
    scan.incomplete = true;
    scan.skipped++;
}

fn read(scan: Scan&, file: const u8[:], cap: i64, out: u8[>..]&, timestamp: i64&) -> bool {
    let size = stat_size(file, false);
    if size < 0 || size > min(scan.remaining, cap) || stat_kind(file, false) != 1 { return false; }
    scan.remaining -= size;
    timestamp = stat_mtime(file, false);
    return timestamp >= 0 && store::read_bounded(file, size, out) && out.len == size &&
        stat_mtime(file, false) == timestamp && stat_size(file, false) == size && unicode::valid_utf8(out);
}

fn model_decision(payload: json::Node?) -> bool {
    let kind = value::text(payload,"kind");
    if kind == "text" {
        let _, valid = json::as_string(json::member(payload,"text"));
        return valid;
    }
    if kind == "tool" {
        let call = json::member(payload,"call");
        return value::text(call,"name").len > 0 && value::text(call,"id").len > 0 && present(json::member(call,"args"));
    }
    return false;
}

struct UniqueKey { hash: u8[32] }

fn project_line(summary: Summary&, line: const u8[:], keys: UniqueKey[>..]&) -> bool {
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let fact, problem = json::parse(line, nodes, strings);
    let key = value::text(fact, "key");
    let kind = value::text(fact, "type");
    let payload = json::member(fact, "payload");
    if problem.len > 0 || key.len == 0 || kind.len == 0 || !payload ||
        value::number(fact, "seq") != summary.facts + 1 || summary.facts >= 100000 { return false; }
    keys.push(UniqueKey { hash: crypto::sha256(key) });
    summary.facts++;
    if kind == "user.message" {
        let content, ok = json::as_string(json::member(payload, "text"));
        if !ok { return false; }
        summary.messages++;
        if !summary.first {
            summary.first = true;
            summary.truncated = content.len > 4096;
            summary.prompt.append(unicode::truncate_utf8(content, 4096));
        }
    } else if kind == "model.turn" {
        if !model_decision(payload) { return false; }
        summary.messages++;
    }
    return true;
}

fn projection(summary: Summary&, data: const u8[:]) -> bool {
    var keys: UniqueKey[>..] = [];
    each_split(data, '\n') { line =>
        if line.len > 0 && !project_line(summary, line, keys) { return false; }
    }
    sort(keys[..]) { a, b => compare(a.hash,b.hash) < 0 }
    for item, i in keys {
        if i > 0 && item.hash[..] == keys[i-1].hash[..] { return false; }
    }
    return true;
}

fn title(scan: Scan&, dir: const u8[:], out: u8[>..]&) {
    let file = config::join_path(dir,"automatic-title.json");
    var data: u8[>..] = [];
    var updated = 0;
    if !read(scan, file, 2048, data, updated) { return; }
    var doc: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let root, err = json::parse(data, doc, strings);
    let value, ok = json::as_string(root);
    if !ok || err.len > 0 || unicode::rune_count(trim(value)) > 128 { return; }
    each_utf8(trim(value)) { ch => if ch < 32 || (ch >= 127 && ch <= 159) { return; } }
    out.append(trim(value));
}

fn folder(scan: Scan&, dir: const u8[:], row: Row&, id: u8[>..]&, created: u8[>..]&) -> bool {
    var stamp = 0;
    var marker: u8[>..] = [];
    if !read(scan, config::join_path(dir, "session.json"), 16384, marker, stamp) { return false; }
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let root, err = json::parse(marker, nodes, strings);
    let kind = value::text(root, "sessionKind");
    let key = value::text(root,"id");
    let date = value::text(root, "created_at");
    if err.len > 0 || !value::fields(root, " schema id created_at workspace effect_log sessionKind ") ||
        value::text(root,"schema") != "aster.code.session-folder.v1" || value::text(root,"workspace").len == 0 ||
        value::text(root,"effect_log") != str(row.component[..],".jsonl")[..] ||
        component(key)[..] != row.component[..] || !time::parse_rfc3339(date, stamp) { return false; }
    if kind == "interactive" { row.kind = 1; }
    else if kind == "headless" { row.kind = 2; }
    else if present(json::member(root,"sessionKind")) { return false; }
    id.append(key);
    created.append(date);
    return true;
}

fn inspect(scan: Scan&, dir: const u8[:], query: const Query&, legacy: bool, row: Row&) -> bool {
    if dir.len > 3900 || stat_kind(dir, false) != 2 { return false; }
    var id: u8[>..] = [];
    var created: u8[>..] = [];
    if legacy { id.append(row.component[..]); }
    else if !folder(scan, dir, row, id, created) { return false; }
    var data: u8[>..] = [];
    var summary = Summary { .. };
    let file = config::join_path(dir, str(row.component[..], ".jsonl"));
    if !read(scan, file, MAX_LOG, data, row.updated) || !projection(summary, data) { return false; }
    // The wire timestamp is second-granular. Continue must still pick the
    // latest write when several sessions changed during that second.
    var stamp: u64[6] = [0; 6];
    if filelock::node_stamp(file, data.len, row.updated, stamp) {
        row.nanos = filelock::mtime_nanos(stamp);
    }
    var label: u8[>..] = [];
    if !legacy { title(scan, dir, label); }
    if label.len == 0 {
        var end = find(summary.prompt[..], "\n");
        if end < 0 { end = summary.prompt.len; }
        if end > 0 && summary.prompt[end-1] == '\r' { end--; }
        if end > 0 { label.append(summary.prompt[..end]); } else { label.append(id[..]); }
    }
    row.valid = true;
    if query.shell && summary.messages == 0 { return true; }
    if query.needle.len > 0 && find(id, query.needle) < 0 && find(label, query.needle) < 0 &&
       find(summary.prompt, query.needle) < 0 { return true; }
    var stamp: u8[>..] = [];
    if !time::format_rfc3339(row.updated, stamp) { return false; }
    let created_json = if legacy { str("null") } else { value::quoted(created) };
    let prompt_json = if summary.first { value::quoted(summary.prompt) } else { str("null") };
    row.offset = scan.payload.len;
    if query.shell {
        format(scan.payload, "{\"sessionId\":", value::quoted(id)[..], ",\"title\":", value::quoted(label)[..],
            ",\"updatedAt\":", value::quoted(stamp)[..]);
        row.length = scan.payload.len - row.offset;
        return true;
    }
    format(scan.payload, "{\"id\":", value::quoted(id)[..], ",\"createdAt\":",
        created_json[..], ",\"updatedAt\":", value::quoted(stamp)[..],
        ",\"firstPrompt\":", prompt_json[..],
        ",\"firstPromptTruncated\":", summary.truncated, ",\"summary\":", value::quoted(label)[..],
        ",\"numMessages\":", summary.messages, ",\"factCount\":", summary.facts);
    if row.kind != 0 { format(scan.payload, ",\"sessionKind\":\"", if row.kind == 1 { "interactive" } else { "headless" }, "\""); }
    row.length = scan.payload.len - row.offset;
    return true;
}

fn collect(scan: Scan&, parent: const u8[:], query: const Query&, legacy: bool) -> bool {
    var children: dirscan::Entry[>..] = [];
    if stat_kind(parent, false) != 2 || !dirscan::read(parent, children) { return false; }
    for entry in children {
        if !visit(scan) { break; }
        let name = entry.name[..];
        if legacy && !ends_with(name, ".jsonl") { continue; }
        let key = if legacy { name[..name.len - 6] } else { name };
        if !valid_name(key) { skip(scan); continue; }
        var duplicate = false;
        for other, i in scan.rows {
            if other.component[..] == key {
                duplicate = true;
                if !legacy {
                    if other.valid { skip(scan); }
                    scan.rows[i].valid = false;
                    skip(scan);
                }
                break;
            }
        }
        if duplicate { continue; }
        var row = Row { .. };
        row.component.append(key);
        let directory = if legacy { str(parent) } else { config::join_path(parent, key) };
        if !inspect(scan, directory, query, legacy, row) { row.valid = false; skip(scan); }
        scan.rows.push(row);
    }
    return true;
}

fn gather(scan: Scan&, root: const u8[:], query: const Query&) -> bool {
    let kind = stat_kind(root,false);
    if kind == 0 { return true; }
    if kind != 2 { return false; }
    let sessions = config::join_path(root, "sessions");
    if stat_kind(sessions, false) != 0 {
        var children: dirscan::Entry[>..] = [];
        if stat_kind(sessions,false) != 2 || !dirscan::read(sessions, children) { return false; }
        for entry in children {
            if !visit(scan) { break; }
            let day = entry.name[..];
            var stamp = 0;
            if day.len != 10 || !time::parse_rfc3339(str(day, "T00:00:00Z"), stamp) { continue; }
            if !collect(scan, config::join_path(sessions, day), query, false) { skip(scan); }
        }
    }
    let legacy = config::join_path(root, "effect-log");
    return stat_kind(legacy, false) == 0 || collect(scan, legacy, query, true);
}

fn list(root: const u8[:], workspace: const u8[:], query: const Query&, result: u8[>..]&) -> bool {
    var scan = Scan { .. };
    if query.build && !gather(scan, root, query) { return false; }
    sort(scan.rows[..]) { a, b =>
        a.updated > b.updated || (a.updated == b.updated &&
            (a.nanos > b.nanos || (a.nanos == b.nanos && compare(a.component, b.component) < 0)))
    }
    var page = 0;
    var returned = 0;
    var unclassified = 0;
    let filtered = query.headless[..] != "include";
    result.append("{\"sessions\":[");
    for row in scan.rows {
        if !row.valid || row.length == 0 { continue; }
        page++;
        if page > query.limit { break; }
        if filtered {
            if row.kind == 0 { unclassified++; continue; }
            if (query.headless[..] == "only") != (row.kind == 2) { continue; }
        }
        if returned != 0 { result.push(','); }
        result.append(scan.payload[row.offset..row.offset+row.length]);
        if query.shell {
            format(result, ",\"cwd\":", value::quoted(workspace)[..], "}");
            returned++;
            continue;
        }
        format(result, ",\"cwd\":", value::quoted(workspace)[..],
            ",\"source\":\"local\",\"_meta\":{\"asterCode/sessionCatalog\":\"", SCHEMA, "\"}}");
        returned++;
    }
    let truncated = page > query.limit;
    if query.shell {
        format(result, "],\"_meta\":{\"aster/facets\":{\"scope\":\"window\",\"keys\":[]},\"aster/partial\":{\"conversations\":",
            scan.incomplete || truncated, "}}}");
        return true;
    }
    format(result, "],\"_meta\":{\"aster/listScope\":\"cwd\",\"asterCode/sessionCatalog\":{\"schema\":\"", SCHEMA,
        "\",\"incomplete\":", scan.incomplete || (filtered && (truncated || unclassified > 0)),
        ",\"truncated\":", truncated, ",\"skippedEntries\":", scan.skipped,
        ",\"unclassifiedPageEntries\":", unclassified, ",\"headlessPolicy\":\"", query.headless[..],
        "\",\"kindFacets\":", query.facets[..], "}}}");
    return true;
}
