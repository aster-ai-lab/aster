namespace memory;
import std;
import os;
import aster_os;
import json;
import time;
import text.unicode;
import aster_vec;
import .config;
import .value;
import .store;
import .memory_record;
import .memory_store;

fn strength(s: const u8[:]) -> i64 {
    if s == "semantic" || s == "procedural" { return 3; }
    if s == "working" { return 2; }
    return 1;
}

fn newer(a: const u8[:], b: const u8[:]) -> bool {
    var x = 0;
    var y = 0;
    if !time::parse_rfc3339(a, x) { return false; }
    if !time::parse_rfc3339(b, y) { return true; }
    return x > y || (x == y && fraction(a) > fraction(b));
}

fn fraction(stamp: const u8[:]) -> i64 {
    if stamp.len <= 20 || stamp[19] != '.' { return 0; }
    var value = 0;
    var scale = 100000000;
    for ch in stamp[20..] {
        if ch < '0' || ch > '9' || scale == 0 { break; }
        value += (ch - '0') * scale;
        scale = scale / 10;
    }
    return value;
}

fn joined(a: const u8[:], b: const u8[:]) -> u8[>..] {
    var out: u8[>..] = [];
    let both = str(a, ",", b);
    for raw in split(both[..], ',') {
        let word = trim(raw);
        var exists = false;
        for old in split(out[..], ',') { if old == word { exists = true; } }
        if !exists && word.len > 0 {
            if out.len > 0 { out.push(','); }
            out.append(word);
        }
    }
    return out;
}

fn merge_metadata(previous: json::Node?, incoming: json::Node?, id: const u8[:]) -> u8[>..] {
    guard previous else { return value::encode(incoming); }
    guard incoming else { return value::encode(previous); }
    var count_raw = str(value::text(previous, "duplicate_count"));
    let count, ok = parse_int(count_raw[..]);
    let n = if ok && count > 0 && count < 4294967295 { count } else { 0 };
    var stamp: u8[>..] = [];
    time::format_rfc3339(time::now_unix(), stamp);
    var out = str("{\"duplicate_count\":\"", n + 1, "\",\"last_duplicate_at\":", value::quoted(stamp)[..],
        ",\"duplicate_ids\":", value::quoted(joined(value::text(previous, "duplicate_ids"), id))[..]);
    json::each(previous) { item =>
        let key = item.key;
        if key != "duplicate_count" && key != "last_duplicate_at" && key != "duplicate_ids" {
            out.push(',');
            json::format_key(out, key);
            if key == "supersedes" || key == "conflicts_with" || key == "tools" || key == "aliases" || key == "entity_aliases" {
                json::format_string(out, joined(value::text(previous, key), value::text(incoming, key)));
            } else { value::write(out, item); }
        }
    }
    json::each(incoming) { item =>
        let key = item.key;
        if key != "duplicate_count" && key != "last_duplicate_at" && key != "duplicate_ids" &&
            !json::member(previous, key) && trim(value::text(incoming, key)).len > 0 {
            out.push(',');
            json::format_key(out, key);
            value::write(out, item);
        }
    }
    out.push('}');
    return out;
}

fn add_tags(items: json::Node?, previous: json::Node?, plain: u8[>..]&, exact: u8[>..]&) {
    guard items else { return; }
    json::each(items) { tag =>
        let text, _ = json::as_string(tag);
        var seen = false;
        if previous {
            json::each(previous) { old =>
                let saved, _ = json::as_string(old);
                if text == saved { seen = true; }
            }
        }
        if !seen {
            if exact.len > 1 { exact.push(','); plain.push(' '); }
            json::format_string(exact, text);
            plain.append(text);
        }
    }
}

fn merge_observation(c: avec::Collection&, previous: json::Node?, incoming: json::Node?, item: avec::Document&) -> bool {
    let old_importance, _ = json::as_f64(json::member(previous, "importance"));
    let importance, ok = json::as_f64(json::member(incoming, "importance"));
    if !ok || !(importance >= 0.0 && importance <= 1.0) { return false; }
    let content = value::text(incoming, "content");
    let old = value::text(previous, "content");
    if !previous || importance > old_importance ||
        (importance == old_importance && unicode::rune_count(content) > unicode::rune_count(old)) {
        item.content = avec::put(c, content);
    }
    if !previous || importance > old_importance { item.importance = importance as! f32; }
    let kind = value::text(incoming, "memory_type");
    if !previous || strength(kind) > strength(value::text(previous, "memory_type")) {
        item.kind = avec::put(c, value::quoted(kind));
    }
    let stamp = value::text(incoming, "timestamp");
    if !previous || newer(stamp, value::text(previous, "timestamp")) { item.stamp = avec::put(c, stamp); }
    let recent = value::text(incoming, "last_accessed");
    let last = value::text(previous, "last_accessed");
    let access = if newer(recent, last) { recent } else { last };
    let when = if access.len > 0 { value::quoted(access) } else { str("null") };
    let old_tags = json::member(previous, "tags");
    var tags: u8[>..] = [];
    var exact = str("[");
    add_tags(old_tags, null, tags, exact);
    add_tags(json::member(incoming, "tags"), old_tags, tags, exact);
    exact.push(']');
    let metadata = merge_metadata(json::member(previous, "metadata"), json::member(incoming, "metadata"), value::text(incoming, "id"));
    let meta = str("{\"metadata\":", metadata[..], ",\"access_count\":", max(value::number(previous, "access_count"), value::number(incoming, "access_count")),
        ",\"last_accessed\":", when[..], ",\"tags\":", exact[..], "}");
    item.tags = avec::put(c, tags);
    item.meta = avec::put(c, meta);
    return c.data.len <= 33554432;
}

fn observe(root: const u8[:], c: avec::Collection&, incoming: json::Node?) -> i64 {
    let id = value::text(incoming, "id");
    let content = value::text(incoming, "content");
    let count = value::number(incoming, "access_count", -1);
    var time_sec = 0;
    if !avec::valid_id(id) || !string(json::member(incoming, "content")) ||
        !kind_valid(value::text(incoming, "memory_type")) || !strings_valid(json::member(incoming, "tags"), false) ||
        !strings_valid(json::member(incoming, "metadata"), true) || count < 0 || count > 4294967295 ||
        !time::parse_rfc3339(value::text(incoming, "timestamp"), time_sec) ||
        (!nullish(json::member(incoming, "last_accessed")) && !time::parse_rfc3339(value::text(incoming, "last_accessed"), time_sec)) { return -1; }
    let same = avec::find_id(c, id);
    if same >= 0 { return same; }
    let normalized = folded(content, true);
    var index = -1;
    if unicode::rune_count(normalized) >= 24 {
        for saved, i in c.docs {
            if saved.active && folded(avec::field(c, saved.content), true)[..] == normalized[..] { index = i; break; }
        }
    }
    var item = avec::Document { active: true, .. };
    item.id.append(id);
    if index >= 0 {
        item = copy(c.docs[index]);
        let raw = inspect(root, c, item);
        var nodes: json::Node[>..] = [];
        var decoded: u8[>..] = [];
        let existing, error = json::parse(raw, nodes, decoded);
        if error.len > 0 || !merge_observation(c, existing, incoming, item) { return -1; }
    } else if !merge_observation(c, null, incoming, item) { return -1; }
    if inspect(root, c, item).len == 0 { return -1; }
    item.dirty = true;
    if index >= 0 { c.docs[index] = copy(item); return index; }
    if !avec::add_document(c, item) { return -1; }
    return c.docs.len - 1;
}

// Parse every legacy observation before publishing. A single malformed file
// leaves the entire old directory intact and the manifest unchanged.
fn import_items(dir: const u8[:], root: const u8[:], c: avec::Collection&) -> bool {
    let items = config::join_path(dir, "items");
    if stat_kind(items, false) == 0 { return true; }
    let archived = config::join_path(dir, "items.imported");
    var listing: dirscan::Entry[>..] = [];
    if stat_kind(items, false) != 2 || stat_kind(archived, false) != 0 || !dirscan::read(items, listing) { return false; }
    var count = 0;
    var size = 0;
    sort(listing[..]) { a,b => compare(a.name, b.name) < 0 }
    for entry in listing {
        let name = entry.name[..];
        if !ends_with(name, ".json") { continue; }
        var raw: u8[>..] = [];
        if !store::read_bounded(config::join_path(items, name), 65536, raw) { return false; }
        size += raw.len;
        count++;
        if size > 16777216 || count > 10000 { return false; }
        var nodes: json::Node[>..] = [];
        var decoded: u8[>..] = [];
        let incoming, err = json::parse(raw, nodes, decoded);
        if err.len > 0 || observe(root, c, incoming) < 0 { return false; }
    }
    if count == 0 { return true; }
    return publish(root, c) && rename_file(items, archived);
}
