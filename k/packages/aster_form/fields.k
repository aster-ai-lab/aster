// Closed JSON Render vocabulary. Form submissions carry data only and never
// confer authority. The ACP caller validates both schema and submitted values.
namespace forms;
import std;
import json;
import math;
import aster_json;

const LIMIT = 65536;

fn identifier(id: const u8[:]) -> bool {
    if id.len < 1 || id.len > 48 || !ascii::is_alnum(id[0]) || ascii::is_digit(id[0]) ||
        id == "prototype" || id == "__proto__" || id == "constructor" { return false; }
    for c in id { if !ascii::is_alnum(c) && c != '_' { return false; } }
    return true;
}

fn component(name: const u8[:]) -> const u8[:] {
    if name == "Form" { return " submitAction "; }
    if name == "Card" { return " title "; }
    if name == "Stack" { return " direction gap "; }
    if name == "Grid" { return " columns "; }
    if name == "Text" { return " content "; }
    if name == "Input" { return " label value type min max step required placeholder "; }
    if name == "Textarea" { return " label value required placeholder "; }
    if name == "Select" { return " label value options required placeholder "; }
    if name == "Slider" { return " label value min max step "; }
    if name == "Checkbox" { return " label checked required "; }
    if name == "Metric" { return " label value unit "; }
    if name == "BarChart" { return " labels values "; }
    if name == "Button" { return " action label "; }
    return "";
}

fn optional_text(props: json::Node?, key: const u8[:], needed: bool = false) -> bool {
    let node = json::member(props, key);
    if !node { return !needed; }
    let _, ok = json::as_string(node);
    return ok;
}

fn number(node: json::Node?) -> f64, bool {
    let n, ok = json::as_f64(node);
    return n, ok && is_finite(n);
}

fn chart(props: json::Node?) -> bool {
    let labels = json::member(props, "labels");
    let amounts = json::member(props, "values");
    if !labels || !amounts || !value::is_array(labels) || !value::is_array(amounts) { return false; }
    var count = 0;
    json::each(labels) { label =>
        let _, ok = json::as_string(label);
        if !ok || count >= 64 { return false; }
        count++;
    }
    json::each(amounts) { amount =>
        let value, ok = number(amount);
        if !ok || value < 0.0 { return false; }
        count--;
    }
    return count == 0;
}

fn static_node(kind: const u8[:], p: json::Node?) -> bool {
    if kind == "Form" { return !json::member(p, "submitAction") || value::text(p, "submitAction") == "submit"; }
    if kind == "Card" { return optional_text(p, "title"); }
    if kind == "Text" { return optional_text(p, "content", true); }
    if kind == "Button" { return value::text(p, "action") == "submit" && optional_text(p, "label", true); }
    if kind == "Grid" {
        let columns = json::member(p, "columns");
        let n, valid = number(columns);
        return !columns || (valid && (n == 1.0 || n == 2.0 || n == 3.0));
    }
    if kind == "Stack" {
        let direction = value::text(p, "direction");
        let gap = json::member(p, "gap");
        let n, valid = number(gap);
        return (!json::member(p, "direction") || direction == "vertical" || direction == "horizontal") &&
            (!gap || (valid && n >= 0.0 && n <= 24.0));
    }
    if kind == "Metric" {
        let _, numeric = number(json::member(p, "value"));
        return optional_text(p, "label", true) && optional_text(p, "unit") && (numeric || optional_text(p, "value", true));
    }
    return kind == "BarChart" && chart(p);
}

fn selectable(options: json::Node?, selected: const u8[:]) -> bool {
    if !options || !value::is_array(options) { return false; }
    var options_seen: u8[][>..] = [];
    var found = selected.len == 0;
    json::each(options) { option =>
        let name, ok = json::as_string(option);
        if !ok || name.len == 0 || options_seen.len >= 64 { return false; }
        for previous in options_seen { if previous == name { return false; } }
        options_seen.push(name);
        found = found || name == selected;
    }
    return found && options_seen.len > 0;
}

fn field_value(kind: const u8[:], p: json::Node?, item: json::Node?, submitted: bool) -> bool {
    let required = json::member(p, "required");
    let mandatory, flag = json::as_bool(required);
    if (required && !flag) || trim(value::text(p, "label")).len == 0 || !optional_text(p, "placeholder") { return false; }
    if !item && submitted { return !mandatory; }
    if kind == "Checkbox" {
        let b, typed = json::as_bool(item);
        return !item || (typed && (!submitted || !mandatory || b));
    }
    let input = value::text(p, "type");
    if json::member(p, "type") && input != "number" && input != "text" && input != "tel" && input != "email" { return false; }
    let numeric = input == "number" || kind == "Slider";
    let lo = json::member(p, "min");
    let hi = json::member(p, "max");
    let stride = json::member(p, "step");
    let low, has_low = number(lo);
    let high, has_high = number(hi);
    let step, has_step = number(stride);
    if (lo && !has_low) || (hi && !has_high) || (stride && !has_step) { return false; }
    if numeric {
        let n, typed = number(item);
        return (!item || typed) && n >= -9007199254740991.0 && n <= 9007199254740991.0 &&
            (!has_low || n >= low) && (!has_high || n <= high) && (!has_low || !has_high || low < high) &&
            (!has_step || step > 0.0) && (kind != "Slider" || (has_low && has_high));
    }
    let s, typed = json::as_string(item);
    return (!item || typed) && s.len <= 4096 && (!submitted || !mandatory || trim(s).len > 0) &&
        (kind != "Select" || selectable(json::member(p, "options"), s));
}
