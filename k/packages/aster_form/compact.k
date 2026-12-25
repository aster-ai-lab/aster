namespace forms;
import std;
import json;
import aster_json;
import .document;
import .fields;

fn expand(doc: json::Node?, result: u8[>..]&) -> bool {
    if !value::fields(doc, " root state ") { return false; }
    let title = value::text(doc, "root");
    var length = 0;
    each_utf8(title) { ch => length++; }
    if trim(title).len == 0 || length > 80 { return false; }
    let state = json::member(doc, "state");
    let inputs = json::member(state, "form");
    if !value::fields(state, " form ") || !inputs || !value::is_object(inputs) { return false; }
    var names: Name[>..] = [];
    json::each(inputs) { item =>
        if item.key == "root" || item.key == "submit" || !enqueue(names, item.key, 0, 12) { return false; }
    }
    if names.len == 0 { return false; }
    sort(names[..]) { a, b => compare(a.id, b.id) < 0 }
    var elements: u8[>..] = [];
    var children: u8[>..] = [];
    for name, i in names {
        let initial = json::member(inputs, name.id);
        let text, string = json::as_string(initial);
        let _, boolean = json::as_bool(initial);
        let _, numeric = number(initial);
        if !string && !boolean && !numeric { return false; }
        let kind = if boolean { "Checkbox" } else if contains(text, '\n') { "Textarea" } else { "Input" };
        let slot = if boolean { "checked" } else { "value" };
        format(elements, "\"f", i, "\":{\"type\":\"", kind, "\",\"props\":{\"label\":\"", name.id[..], "\",",
            if numeric { "\"type\":\"number\"," } else { "" }, "\"", slot, "\":{\"$bindState\":\"/form/", name.id[..], "\"}}},");
        format(children, "\"f", i, "\",");
    }
    format(result, "{\"root\":\"root\",\"elements\":{", elements[..],
        "\"submit\":{\"type\":\"Button\",\"props\":{\"action\":\"submit\",\"label\":\"提交\"}},",
        "\"root\":{\"type\":\"Card\",\"props\":{\"title\":", value::quoted(title)[..], "},\"children\":[",
        children[..], "\"submit\"]}},\"state\":", value::encode(state)[..], "}");
    return check(result);
}

fn prepare(source: const u8[:], out: u8[>..]&) -> bool {
    if source.len == 0 || source.len > LIMIT { return false; }
    var table: json::Node[>..] = [];
    var buf: u8[>..] = [];
    let doc, error = json::parse(source, table, buf);
    if error.len > 0 { return false; }
    if !json::member(doc, "elements") { return expand(doc, out); }
    if !validate(doc) { return false; }
    out.append(source);
    return true;
}
