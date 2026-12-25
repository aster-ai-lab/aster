namespace forms;
import std;
import json;
import aster_json;
import .fields;

struct Name {
    id: u8[..48] = "",
    depth: i64 = 0,
}

fn enqueue(entries: Name[>..]&, id: const u8[:], depth: i64, limit: i64) -> bool {
    if depth > 20 || entries.len >= limit || !identifier(id) { return false; }
    for entry in entries { if entry.id[..] == id { return false; } }
    var item = Name { depth: depth, .. };
    item.id.append(id);
    entries.push(item);
    return true;
}

fn known(fields: const Name[:], state: json::Node?) -> bool {
    if !state { return true; }
    if !value::is_object(state) { return false; }
    var names: Name[>..] = [];
    json::each(state) { item =>
        if !enqueue(names, item.key, 0, 64) { return false; }
        var matched = false;
        for name in fields { if item.key == name.id[..] { matched = true; break; } }
        if !matched { return false; }
    }
    return true;
}

fn walk(node: json::Node?, depth: i64, fields: Name[>..]&, todo: Name[>..]&, initial: json::Node?, answers: json::Node?) -> bool {
    if !value::fields(node, " type props children ") { return false; }
    let kind = value::text(node, "type");
    let props = json::member(node, "props");
    let allowed = component(kind);
    if allowed.len == 0 || !value::fields(props, allowed) { return false; }
    let children = json::member(node, "children");
    if children {
        if !value::is_array(children) { return false; }
        var count = 0;
        json::each(children) { child =>
            if kind != "Card" && kind != "Form" && kind != "Grid" && kind != "Stack" { return false; }
            count++;
            let id, text = json::as_string(child);
            if count > 64 || !text || !enqueue(todo, id, depth + 1, 160) { return false; }
        }
    }
    if kind != "Input" && kind != "Textarea" && kind != "Slider" && kind != "Checkbox" && kind != "Select" {
        return static_node(kind, props);
    }
    let bind = json::member(props, if kind == "Checkbox" { "checked" } else { "value" });
    let entry = value::text(bind, "$bindState");
    if !value::fields(bind, " $bindState ") || !starts_with(entry, "/form/") { return false; }
    let name = entry[6..];
    if !enqueue(fields, name, 0, 64) || !field_value(kind, props, json::member(initial, name), false) { return false; }
    return !answers || field_value(kind, props, json::member(answers, name), true);
}

fn validate(doc: json::Node?, answers: json::Node? = null) -> bool {
    if !value::fields(doc, " root elements state ") { return false; }
    let state = json::member(doc, "state");
    let initial = json::member(state, "form");
    if state && !value::fields(state, " form ") { return false; }
    let elements = json::member(doc, "elements");
    if !elements || !value::is_object(elements) { return false; }
    var ids: Name[>..] = [];
    json::each(elements) { element =>
        if !enqueue(ids, element.key, 0, 160) { return false; }
    }
    var todo: Name[>..] = [];
    var fields: Name[>..] = [];
    if !enqueue(todo, value::text(doc, "root"), 0, 160) { return false; }
    var position = 0;
    while position < todo.len {
        let key = todo[position];
        let item = json::member(elements, key.id);
        if !walk(item, key.depth, fields, todo, initial, answers) { return false; }
        position++;
    }
    return ids.len == todo.len && known(fields, initial) && known(fields, answers);
}

fn check(source: const u8[:], answers: json::Node? = null) -> bool {
    if source.len == 0 || source.len > LIMIT { return false; }
    var table: json::Node[>..] = [];
    var buf: u8[>..] = [];
    let doc, err = json::parse(source, table, buf);
    return err.len == 0 && validate(doc, answers);
}

fn append_field_schema(kind: const u8[:], props: json::Node?, out: u8[>..]&) {
    if kind == "Checkbox" {
        out.append("""{"type":"boolean"}""");
        return;
    }
    let input = value::text(props, "type");
    if kind == "Slider" || input == "number" {
        out.append("""{"type":"number"}""");
        return;
    }
    if kind == "Select" {
        let options = json::member(props, "options");
        out.append("""{"type":"string","enum":[""");
        var first = true;
        if options {
            json::each(options) { opt =>
                let s, ok = json::as_string(opt);
                if ok {
                    if !first { out.push(','); }
                    first = false;
                    json::format_string(out, s);
                }
            }
        }
        out.append("]}");
        return;
    }
    out.append("""{"type":"string"}""");
}

fn describe_fields(source: const u8[:], out: u8[>..]&) -> bool {
    if source.len == 0 || source.len > LIMIT { return false; }
    var table: json::Node[>..] = [];
    var buf: u8[>..] = [];
    let doc, err = json::parse(source, table, buf);
    if err.len != 0 || !validate(doc, null) { return false; }
    let elements = json::member(doc, "elements");
    var todo: Name[>..] = [];
    if !enqueue(todo, value::text(doc, "root"), 0, 160) { return false; }
    out.push('[');
    var first = true;
    var position = 0;
    while position < todo.len {
        let key = todo[position];
        let item = json::member(elements, key.id);
        let kind = value::text(item, "type");
        let props = json::member(item, "props");
        let children = json::member(item, "children");
        if children && value::is_array(children) {
            json::each(children) { child =>
                let id, text = json::as_string(child);
                if text { enqueue(todo, id, key.depth + 1, 160); }
            }
        }
        if kind == "Input" || kind == "Textarea" || kind == "Slider" || kind == "Checkbox" || kind == "Select" {
            let bind = json::member(props, if kind == "Checkbox" { "checked" } else { "value" });
            let entry = value::text(bind, "$bindState");
            if starts_with(entry, "/form/") {
                let name = entry[6..];
                let mandatory = value::flag(props, "required");
                if !first { out.push(','); }
                first = false;
                format(out, "{\"id\":", value::quoted(name)[..], ",\"schema\":");
                append_field_schema(kind, props, out);
                format(out, ",\"required\":", mandatory, "}");
            }
        }
        position++;
    }
    out.push(']');
    return true;
}
