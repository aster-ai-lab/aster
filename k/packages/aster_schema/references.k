namespace schema;
import std;
import json;
import url;
import json.pointer;
import aster_json;
import .spec;

struct Ref { item: json::Node? }
struct Resource { origin: Ref, begin: i64, end: i64 }
struct Entry { rule: Ref, home: i64 }
root struct Table {
    entries: Entry[>..] = [],
    resources: Resource[>..] = [],
    names: u8[>..] = [],
}

fn register(t: Table&, rule: json::Node?, home: i64) {
    t.entries.push(Entry { rule: Ref { item: rule }, home: home });
}

fn find_rule(t: const Table&, rule: json::Node?) -> i64 {
    for e in t.entries {
        if e.rule == (Ref { item: rule }) { return e.home; }
    }
    return 0;
}

fn uri(t: const Table&, index: i64) -> const u8[:] {
    let resource = t.resources[index];
    return t.names[resource.begin..resource.end];
}

fn resolve_uri(base: const u8[:], relative: const u8[:], out: u8[>..]&) -> bool {
    // An empty file authority is legal in an identifier. The URL parser
    // requires a host after "//", so use the equivalent absolute path form.
    if starts_with(relative, "file:///") { return url::resolve(base, str("file:", relative[7..]), out); }
    return url::resolve(base, relative, out);
}

fn add_resource(t: Table&, entry: i64, parent: i64, id: const u8[:]) -> bool {
    var base: u8[>..] = [];
    if parent >= 0 { base.append(uri(t, parent)); }
    else { base.append("aster-schema:/root"); }
    var resolved: u8[>..] = [];
    if id.len == 0 { resolved.append(base[..]); }
    else if id.len > 8192 || !resolve_uri(base, id, resolved) || resolved.len > 8192 { return false; }
    let document, fragment, _ = split_once(resolved[..], '#');
    if fragment.len != 0 || t.resources.len >= 2048 || t.names.len + document.len > MAX_OUTPUT { return false; }
    for i in t.resources.len { if document == uri(t, i) { return false; } }
    let start = t.names.len;
    t.names.append(document);
    t.entries[entry].home = t.resources.len;
    t.resources.push(Resource { origin: t.entries[entry].rule, begin: start, end: t.names.len });
    return true;
}

fn named(t: const Table&, home: i64, key: const u8[:], dynamic: bool) -> json::Node? {
    for item in t.entries {
        if item.home == home && (value::text(item.rule.item, "$dynamicAnchor") == key ||
            (!dynamic && value::text(item.rule.item, "$anchor") == key)) { return item.rule.item; }
    }
    return null;
}

// Resolve URI references against the closest declaring resource. No name,
// including absolute HTTP or file URIs, can result in external I/O.
fn lookup(t: const Table&, home: i64, ref_text: const u8[:], dynamic: bool, path: const i64[:]) -> json::Node? {
    if ref_text.len == 0 { return t.resources[home].origin.item; }
    let base = uri(t, home);
    var normalized: u8[>..] = [];
    if ref_text.len > 8192 || !resolve_uri(base, ref_text, normalized) { return null; }
    let document, suffix, _ = split_once(normalized[..], '#');
    var resource = -1;
    for i in t.resources.len { if uri(t, i) == document { resource = i; break; } }
    if resource < 0 { return null; }
    let origin = t.resources[resource].origin.item;
    if suffix.len == 0 { return origin; }
    var fragment: u8[>..] = [];
    if !url::percent_decode(suffix, fragment) { return null; }
    if starts_with(fragment[..], "/") { return json_pointer::resolve(origin, fragment); }
    let direct = named(t, resource, fragment, false);
    if dynamic && value::text(direct, "$dynamicAnchor") == fragment[..] {
        var prior = -1;
        for index in path {
            if index == prior { continue; }
            let scoped = named(t, index, fragment, true);
            if scoped { return scoped; }
            prior = index;
        }
    }
    return direct;
}

fn build(t: Table&, root: json::Node?) -> bool {
    register(t, root, -1);
    var i = 0;
    while i < t.entries.len {
        let rule = t.entries[i].rule.item;
        let parent = t.entries[i].home;
        guard rule else { return false; }
        let id = value::text(rule, "$id");
        if parent < 0 || id.len > 0 {
            if !add_resource(t, i, parent, id) { return false; }
        }
        let home = t.entries[i].home;
        var field = rule.first;
        while field {
            let k = field.key;
            if schema_table(k) || schema_list(k) || (k == "items" && value::is_array(field)) {
                var sub = field.first;
                while sub {
                    if value::is_object(sub) || kind(sub) == "boolean" { register(t, sub, home); }
                    sub .= sub.next;
                }
            } else if subschema(k) { register(t, field, home); }
            field .= field.next;
        }
        i++;
    }
    for item in t.entries {
        for key in ["$ref", "$dynamicRef"] {
            if json::member(item.rule.item, key) {
                let ref_text = value::text(item.rule.item, key);
                let empty: i64[1] = [0];
                if !lookup(t, item.home, ref_text, false, empty[..0]) { return false; }
            }
        }
    }
    return true;
}
