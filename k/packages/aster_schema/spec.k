// JSON Schema validation for the local outputSchema contract. A schema may
// reference its own document, never a URL or a file on the host.
namespace schema;
import std;
import json;
import json.pointer;
import text.unicode;
import math;
import .patterns;
import .references;
import aster_json;

const MAX_DEPTH = 96;
const MAX_SCHEMA = 262144;
const MAX_OUTPUT = 8388608;

fn size(node: json::Node?) -> i64 {
    guard node else { return 0; }
    match node.val {
        Arr a => { return a.count; },
        Obj o => { return o.count; },
        Str s => { return unicode::rune_count(s.s); },
        _ => { return 0; },
    }
}

fn kind(node: json::Node?) -> const u8[:] {
    guard node else { return ""; }
    match node.val {
        Arr => { return "array"; },
        Obj => { return "object"; },
        Bool => { return "boolean"; },
        Str => { return "string"; },
        Int => { return "integer"; },
        Num n => { return if floor(n.v) == n.v { "integer" } else { "number" }; },
        Null => { return "null"; },
    }
}

fn type_name(s: const u8[:]) -> bool {
    return s == "object" || s == "array" || s == "null" || s == "number" || s == "integer" || s == "string" || s == "boolean";
}

fn matches_type(requested: const u8[:], actual: const u8[:]) -> bool {
    return requested == actual || (requested == "number" && actual == "integer");
}

fn count(node: json::Node?) -> i64 {
    let n, ok = json::as_f64(node);
    if !ok || n < 0 || floor(n) != n { return -1; }
    if n >= 2147483647.0 { return 2147483647; }
    return n as! i64;
}

fn range(spec: json::Node?, low: const u8[:], high: const u8[:], length: i64) -> bool {
    let from = json::member(spec, low);
    let to = json::member(spec, high);
    return (!from || count(from) <= length) && (!to || length <= count(to));
}

recursive fn same(a: json::Node?, b: json::Node?, depth: i64 = 0) -> bool {
    guard a else { return false; }
    guard b else { return false; }
    if depth > MAX_DEPTH || kind(a) != kind(b) { return false; }
    match a.val {
        Null => { return true; },
        Bool x => { let y, ok = json::as_bool(b); return ok && x.v == y; },
        Int x => {
            let n, integral = json::as_i64(b);
            if integral { return x.v == n; }
            let v, ok = json::as_f64(b);
            return ok && x.v == v;
        },
        Num x => { let y, ok = json::as_f64(b); return ok && x.v == y; },
        Str x => { let y, ok = json::as_string(b); return ok && x.s == y; },
        Obj => {
            if size(a) != size(b) { return false; }
            var c = a.first;
            while c {
                if !same(c, json::member(b, c.key), depth + 1) { return false; }
                c .= c.next;
            }
            return true;
        },
        Arr => {
            if size(a) != size(b) { return false; }
            var c = a.first;
            var d = b.first;
            while c && d {
                if !same(c, d, depth + 1) { return false; }
                c .= c.next;
                d .= d.next;
            }
            return !c && !d;
        },
    }
}

fn distinct(items: json::Node?, remaining: i64&) -> bool {
    guard items else { return false; }
    var item = items.first;
    while item {
        var other = item.next;
        while other {
            remaining--;
            if remaining <= 0 || same(item, other) { return false; }
            other .= other.next;
        }
        item .= item.next;
    }
    return true;
}

fn names(list: json::Node?, types: bool, remaining: i64&) -> bool {
    guard list else { return false; }
    if !value::is_array(list) || (types && size(list) < 1) || !distinct(list, remaining) { return false; }
    json::each(list) { item =>
        let name, flag = json::as_string(item);
        if !flag || (types && !type_name(name)) { return false; }
    }
    return true;
}

fn pattern(source: const u8[:], text: const u8[:], syntax: bool) -> bool {
    return patterns::check(source, text, syntax);
}

fn schema_list(key: const u8[:]) -> bool {
    return key == "allOf" || key == "anyOf" || key == "oneOf" || key == "prefixItems";
}

fn schema_table(key: const u8[:]) -> bool {
    return key == "$defs" || key == "definitions" || key == "dependentSchemas" || key == "dependencies" ||
        key == "properties" || key == "patternProperties";
}

fn subschema(key: const u8[:]) -> bool {
    return key == "not" || key == "if" || key == "then" || key == "else" || key == "items" || key == "additionalItems" ||
        key == "additionalProperties" || key == "propertyNames" || key == "contains" ||
        key == "unevaluatedItems" || key == "unevaluatedProperties" || key == "contentSchema";
}

fn bound_name(key: const u8[:]) -> bool {
    return key == "maxItems" || key == "minItems" || key == "maxProperties" || key == "minProperties" ||
        key == "maxContains" || key == "minContains" || key == "maxLength" || key == "minLength";
}

recursive fn well_formed(root: json::Node?, rule: json::Node?, remaining: i64&, depth: i64 = 0) -> bool {
    guard rule else { return false; }
    remaining--;
    if remaining < 1 || depth > MAX_DEPTH { return false; }
    if kind(rule) == "boolean" { return true; }
    if !value::is_object(rule) { return false; }
    json::each(rule) { field =>
        let k = field.key;
        let text, string = json::as_string(field);
        let n, numeric = json::as_f64(field);
        if k == "type" {
            if string { if !type_name(text) { return false; } }
            else if !names(field, true, remaining) { return false; }
        } else if k == "multipleOf" || k == "minimum" || k == "maximum" || k == "exclusiveMinimum" || k == "exclusiveMaximum" {
            if !numeric || !is_finite(n) || (k == "multipleOf" && n <= 0.0) { return false; }
        } else if k == "enum" {
            if !value::is_array(field) { return false; }
        } else if bound_name(k) {
            if count(field) < 0 { return false; }
        } else if k == "uniqueItems" || k == "readOnly" || k == "writeOnly" || k == "deprecated" {
            if kind(field) != "boolean" { return false; }
        } else if k == "$ref" || k == "$dynamicRef" {
            if !string { return false; }
        } else if k == "pattern" {
            if !string || !pattern(text, "", true) { return false; }
        } else if k == "required" {
            if !names(field, false, remaining) { return false; }
        } else if k == "dependentRequired" {
            if !value::is_object(field) { return false; }
            json::each(field) { dep => if !names(dep, false, remaining) { return false; } }
        } else if schema_list(k) || (k == "items" && value::is_array(field)) {
            if !value::is_array(field) || size(field) == 0 { return false; }
            json::each(field) { entry => if !well_formed(root, entry, remaining, depth+1) { return false; } }
        } else if schema_table(k) {
            if !value::is_object(field) { return false; }
            json::each(field) { entry =>
                if k == "patternProperties" && !pattern(entry.key, "", true) { return false; }
                if k == "dependencies" && value::is_array(entry) {
                    if !names(entry, false, remaining) { return false; }
                } else if !well_formed(root, entry, remaining, depth+1) { return false; }
            }
        } else if subschema(k) {
            if !well_formed(root, field, remaining, depth+1) { return false; }
        } else if k == "format" || k == "title" || k == "description" || k == "$id" || k == "$schema" || k == "$anchor" ||
                  k == "contentEncoding" || k == "contentMediaType" || k == "$dynamicAnchor" {
            if !string { return false; }
        }
    }
    return true;
}

fn valid_schema(root: json::Node?) -> bool {
    var budget = 262144;
    var table = Table { .. };
    return well_formed(root, root, budget) && build(table, root);
}
