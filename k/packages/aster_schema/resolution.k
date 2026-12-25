// Resolve only complete JSON values from the actual answer. Never execute
// generated content or follow a reference outside this schema document.
namespace schema;
import std;
import json;
import .spec;
import .validation;
import aster_json;

fn candidate(rule: json::Node?, text: const u8[:], direct: bool, out: u8[>..]&) -> bool {
    let raw = trim(text);
    if raw.len == 0 { return false; }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let item, err = json::parse(raw, nodes, decoded);
    if err.len != 0 || !item { return false; }
    let expected = value::text(rule, "type");
    if !value::is_object(item) && !value::is_array(item) && (!direct || expected == "object" || expected == "array") {
        return false;
    }
    if accepts(rule, item) {
        value::write(out, item);
        return true;
    }
    if expected == "object" || !value::is_object(item) || size(item) != 1 { return false; }
    let inner = json::member(item, if expected == "array" { "elements" } else { "value" });
    if inner && accepts(rule, inner) {
        value::write(out, inner);
        return true;
    }
    return false;
}

fn balanced(rule: json::Node?, text: const u8[:], open: u8, close: u8, budget: i64&, out: u8[>..]&) -> bool {
    var depth = 0;
    var start = 0;
    var quoted = false;
    var escaped = false;
    for c, i in text {
        if depth == 0 {
            if c == open { start = i; depth = 1; }
        } else if escaped { escaped = false; }
        else if quoted && c == '\\' { escaped = true; }
        else if c == '"' { quoted = !quoted; }
        else if !quoted && c == open { depth++; }
        else if !quoted && c == close {
            depth--;
            if depth == 0 {
                if budget <= 0 { return false; }
                budget--;
                if candidate(rule, text[start..i + 1], false, out) { return true; }
            }
        }
    }
    return false;
}

fn extract(document: const u8[:], text: const u8[:], out: u8[>..]&) -> bool {
    if document.len > MAX_SCHEMA || text.len > MAX_OUTPUT { return false; }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let rule, err = json::parse(document, nodes, decoded);
    if err.len != 0 || !value::is_object(rule) || !valid_schema(rule) { return false; }
    let raw = trim(text);
    if candidate(rule, raw, true, out) { return true; }
    let fence: u8[3] = [96, 96, 96];
    if raw.len > 6 && starts_with(raw, fence) && ends_with(raw, fence) {
        let _, inner, found = split_once(raw[3..raw.len - 3], '\n');
        if found && candidate(rule, inner, true, out) { return true; }
    }
    var budget = 64;
    return balanced(rule, raw, '{', '}', budget, out) || balanced(rule, raw, '[', ']', budget, out);
}

fn supported(document: const u8[:]) -> bool {
    if document.len == 0 || document.len > MAX_SCHEMA { return false; }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let rule, err = json::parse(document, nodes, decoded);
    return err.len == 0 && value::is_object(rule) && valid_schema(rule);
}
