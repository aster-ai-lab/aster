// Each application keeps the indices it evaluated at the current instance.
// A failing branch never grants coverage to unevaluatedItems/Properties.
namespace schema;
import std;
import math;
import text.unicode;
import json;
import aster_json;
import .spec;
import .references;

root struct Evaluation {
    indices: i64[>..] = [],
    path: i64[97] = [0; 97],
    used: i64 = 0,
    remaining: i64 = 1000000,
    exhausted: bool = false,
}

fn mark(state: Evaluation&, i: i64) {
    if state.used >= 1000000 { state.exhausted = true; return; }
    if state.used < state.indices.len { state.indices[state.used] = i; }
    else { state.indices.push(i); }
    state.used++;
}

fn covered(state: Evaluation&, start: i64, i: i64) -> bool {
    for j in start..state.used {
        state.remaining--;
        if state.remaining <= 0 { state.exhausted = true; return false; }
        if state.indices[j] == i { return true; }
    }
    return false;
}

fn type_allows(spec: json::Node?, name: const u8[:]) -> bool {
    guard spec else { return true; }
    let text, single = json::as_string(spec);
    if single { return matches_type(text, name); }
    json::each(spec) { item =>
        let t, ok = json::as_string(item);
        if ok && matches_type(t, name) { return true; }
    }
    return false;
}

fn includes(options: json::Node?, data: json::Node?) -> bool {
    guard options else { return true; }
    json::each(options) { item => if same(item, data) { return true; } }
    return false;
}

fn number_matches(rule: json::Node?, data: json::Node?) -> bool {
    let n, ok = json::as_f64(data);
    if !ok || !is_finite(n) { return false; }
    let a, ai = json::as_i64(data);
    for key in ["minimum", "maximum", "exclusiveMinimum", "exclusiveMaximum", "multipleOf"] {
        let field = json::member(rule, key);
        if !field { continue; }
        let b, bi = json::as_i64(field);
        if ai && bi {
            if key == "minimum" && a < b || key == "maximum" && a > b || key == "exclusiveMinimum" && a <= b ||
               key == "exclusiveMaximum" && a >= b || key == "multipleOf" && (b <= 0 || a % b != 0) { return false; }
            continue;
        }
        let m, numeric = json::as_f64(field);
        if !numeric || !is_finite(m) || key == "minimum" && n < m || key == "maximum" && n > m ||
           key == "exclusiveMinimum" && n <= m || key == "exclusiveMaximum" && n >= m { return false; }
        if key == "multipleOf" {
            if m <= 0.0 { return false; }
            let q = n / m;
            if !is_finite(q) || (q != 0.0 && abs(q - round(q)) > min(0.000000001, abs(q)*0.000000000000001)) { return false; }
        }
    }
    return true;
}

fn present(data: json::Node?, required: json::Node?) -> bool {
    guard required else { return true; }
    json::each(required) { item =>
        let key, ok = json::as_string(item);
        if !ok || !json::member(data, key) { return false; }
    }
    return true;
}

recursive fn child(state: Evaluation&, root: const Table&, rule: json::Node?, data: json::Node?, depth: i64, as_key: bool = false) -> bool {
    let previous = state.used;
    let valid = assess(state, root, rule, data, depth+1, as_key);
    state.used = previous;
    return valid;
}

recursive fn object_matches(state: Evaluation&, root: const Table&, rule: json::Node?, data: json::Node&, depth: i64) -> bool {
    if !range(rule, "minProperties", "maxProperties", size(data)) || !present(data, json::member(rule, "required")) { return false; }
    for keyword in ["dependentRequired", "dependentSchemas", "dependencies"] {
        let table = json::member(rule, keyword);
        if table {
            json::each(table) { dependency =>
                if json::member(data, dependency.key) {
                    if value::is_array(dependency) {
                        if !present(data, dependency) { return false; }
                    } else if !assess(state, root, dependency, data, depth+1) { return false; }
                }
            }
        }
    }
    let properties = json::member(rule, "properties");
    let patterns = json::member(rule, "patternProperties");
    let extra = json::member(rule, "additionalProperties");
    let labels = json::member(rule, "propertyNames");
    var index = 0;
    json::each(data) { property =>
        let sub = json::member(properties, property.key);
        var evaluated = false;
        if labels {
            if !child(state, root, labels, property, depth, true) { return false; }
        }
        if sub {
            evaluated = true;
            if !child(state, root, sub, property, depth) { return false; }
        }
        if patterns {
            json::each(patterns) { entry =>
                state.remaining -= 32;
                if state.remaining < 1 { state.exhausted = true; return false; }
                if pattern(entry.key, property.key, false) {
                    evaluated = true;
                    if !child(state, root, entry, property, depth) { return false; }
                }
            }
        }
        if !evaluated && extra {
            evaluated = true;
            if !child(state, root, extra, property, depth) { return false; }
        }
        if evaluated { mark(state, index); }
        index++;
    }
    return true;
}

fn element(prefix: json::Node?, i: i64) -> json::Node? {
    guard prefix else { return null; }
    var cursor = prefix.first;
    var offset = 0;
    while cursor {
        if offset == i { return cursor; }
        offset++;
        cursor .= cursor.next;
    }
    return null;
}

recursive fn array_matches(state: Evaluation&, root: const Table&, rule: json::Node?, data: json::Node&, depth: i64) -> bool {
    if !range(rule, "minItems", "maxItems", size(data)) { return false; }
    if value::flag(rule, "uniqueItems") && !distinct(data, state.remaining) {
        if state.remaining <= 0 { state.exhausted = true; }
        return false;
    }
    var prefix = json::member(rule, "prefixItems");
    var rest = json::member(rule, "items");
    if value::is_array(rest) {
        prefix .= rest;
        rest .= json::member(rule, "additionalItems");
    }
    let match_rule = json::member(rule, "contains");
    var hits = 0;
    let length = size(prefix);
    var index = 0;
    json::each(data) { item =>
        var evaluated = false;
        if index < length {
            state.remaining -= index;
            if !child(state, root, element(prefix, index), item, depth) { return false; }
            evaluated = true;
        } else if rest {
            if !child(state, root, rest, item, depth) { return false; }
            evaluated = true;
        }
        if match_rule && child(state, root, match_rule, item, depth) {
            hits++;
            evaluated = true;
        }
        if evaluated { mark(state, index); }
        index++;
    }
    if match_rule && !json::member(rule, "minContains") && hits == 0 { return false; }
    return !match_rule || range(rule, "minContains", "maxContains", hits);
}

recursive fn compose(state: Evaluation&, root: const Table&, rule: json::Node?, data: json::Node?, depth: i64, as_key: bool = false) -> bool {
    for key in ["$ref", "$dynamicRef"] {
        if json::member(rule, key) {
            let target = lookup(root, state.path[depth], value::text(rule, key), key == "$dynamicRef", state.path[..depth+1]);
            if !target || !assess(state, root, target, data, depth+1, as_key) { return false; }
        }
    }
    for key in ["allOf", "anyOf", "oneOf"] {
        let children = json::member(rule, key);
        if children {
            var passed = 0;
            json::each(children) { sub =>
                let before = state.used;
                if assess(state, root, sub, data, depth+1, as_key) { passed++; }
                else {
                    state.used = before;
                    if key == "allOf" { return false; }
                }
            }
            if passed == 0 || (key == "oneOf" && passed != 1) { return false; }
        }
    }
    let negative = json::member(rule, "not");
    if negative && child(state, root, negative, data, depth, as_key) { return false; }
    let condition = json::member(rule, "if");
    if condition {
        let mark_at = state.used;
        let test = assess(state, root, condition, data, depth+1, as_key);
        if !test { state.used = mark_at; }
        let branch = json::member(rule, if test { "then" } else { "else" });
        if branch && !assess(state, root, branch, data, depth+1, as_key) { return false; }
    }
    return true;
}

recursive fn assess(state: Evaluation&, root: const Table&, rule: json::Node?, data: json::Node?, depth: i64, as_key: bool = false) -> bool {
    guard rule else { return false; }
    guard data else { return false; }
    state.remaining--;
    if depth > MAX_DEPTH || state.remaining <= 0 || state.exhausted { state.exhausted = true; return false; }
    state.path[depth] = if root.resources.len > 1 { find_rule(root, rule) } else { 0 };
    let flag, plain = json::as_bool(rule);
    if plain { return flag; }
    let actual = if as_key { "string" } else { kind(data) };
    if !value::is_object(rule) || !type_allows(json::member(rule, "type"), actual) { return false; }
    let fixed = json::member(rule, "const");
    if as_key {
        if fixed && !key_equal(fixed, data.key) || !includes_name(json::member(rule, "enum"), data.key) { return false; }
    } else if fixed && !same(data, fixed) || !includes(json::member(rule, "enum"), data) { return false; }
    let start = state.used;
    if !compose(state, root, rule, data, depth, as_key) { return false; }
    if actual == "number" || actual == "integer" { return number_matches(rule, data); }
    if actual == "string" {
        let content, _ = json::as_string(data);
        let text = if as_key { data.key } else { content };
        let regex_text = value::text(rule, "pattern");
        return range(rule, "minLength", "maxLength", unicode::rune_count(text)) && pattern(regex_text, text, false);
    }
    if actual != "object" && actual != "array" { return true; }
    let object = actual == "object";
    if object && !object_matches(state, root, rule, data, depth) { return false; }
    if !object && !array_matches(state, root, rule, data, depth) { return false; }
    let untouched = json::member(rule, if object { "unevaluatedProperties" } else { "unevaluatedItems" });
    if untouched {
        var index = 0;
        json::each(data) { item =>
            if !covered(state, start, index) {
                if !child(state, root, untouched, item, depth) { return false; }
                mark(state, index);
            }
            index++;
        }
    }
    return !state.exhausted;
}

fn accepts(rule: json::Node?, data: json::Node?) -> bool {
    var state = Evaluation { .. };
    var table = Table { .. };
    return build(table, rule) && assess(state, table, rule, data, 0) && !state.exhausted;
}

fn key_equal(item: json::Node?, key: const u8[:]) -> bool {
    let value, ok = json::as_string(item);
    return ok && key == value;
}

fn includes_name(options: json::Node?, name: const u8[:]) -> bool {
    guard options else { return true; }
    json::each(options) { item => if key_equal(item, name) { return true; } }
    return false;
}
