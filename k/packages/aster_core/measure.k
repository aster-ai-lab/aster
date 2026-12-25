namespace measure;
import std;
import json;
import math;
import fmt;
import aster_office;
import .value;
import .memory_record;
import .provenance;
import .turn;
import .workspace;
import .permission_rules;
import .store;

fn ordinal(s: const u8[:]) -> i64 {
    if s.len != 10 || s[4] != '-' || s[7] != '-' { return -1; }
    for ch, i in s { if i != 4 && i != 7 && (ch < '0' || ch > '9') { return -1; } }
    let y, _ = parse_int(s[..4]);
    let m, _ = parse_int(s[5..7]);
    let d, _ = parse_int(s[8..]);
    if y <= 0 || m < 1 || m > 12 || d <= 0 { return -1; }
    let leap = y % 4 == 0 && (y % 100 != 0 || y % 400 == 0);
    let days: i64[12] = [31, if leap { 29 } else { 28 }, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31];
    if d > days[m - 1] { return -1; }
    let n = y - 1;
    var total = n * 365 + n / 4 - n / 100 + n / 400 + d;
    for i in m - 1 { total += days[i]; }
    return total;
}

fn numeric(node: json::Node?) -> bool {
    guard node else { return false; }
    match node.val {
        Null => { return true; },
        Int _ => { return true; },
        Num n => { return is_finite(n.v); },
        _ => { return false; },
    }
}

fn percent(current: f64, previous: f64, present: bool, out: u8[>..]&, sequence: bool) {
    var bad: const u8[:] = "";
    var value = 0.0;
    if !present { bad = "missing value; not provided"; }
    else if previous == 0.0 { bad = "zero baseline; percentage change is undefined"; }
    else {
        let norm = if previous < 0.0 { -previous } else { previous };
        let delta = current - previous;
        value = if is_finite(delta) { delta / norm * 100.0 } else { (current / norm - previous / norm) * 100.0 };
        if !is_finite(value) { bad = "percentage change exceeds the finite numeric range"; }
    }
    out.append(if sequence { "\"percentage_change\":" } else { "\"value\":" });
    if bad.len > 0 {
        out.append(if sequence { "null" } else { "null,\"display\":null" });
        format(out, ",\"reason\":", value::quoted(bad)[..]);
        return;
    }
    json::format_number(out, value);
    var rendered: u8[>..] = [];
    if value < 8e16 && value > -8e16 { fmt::format_float_fixed(value, 2, rendered); }
    else { json::format_number(rendered, value); }
    var end = rendered.len;
    if contains(rendered[..], '.') && !contains(rendered[..], 'e') {
        while end > 0 && rendered[end - 1] == '0' { end--; }
        if end > 0 && rendered[end - 1] == '.' { end--; }
    }
    let zero = rendered[..end] == "-0" || rendered[..end] == "0";
    format(out, ",\"display\":\"", if zero || value < 0.0 { "" } else { "+" }, if zero { "0" } else { rendered[..end] }, "%\"");
}

fn sequence(values: json::Node?, out: u8[>..]&) -> bool {
    guard values else { return false; }
    if !value::is_array(values) { return false; }
    var n = 0;
    var complete = true;
    var decreases: u8[>..] = [];
    var previous = values.first;
    out.append("{\"steps\":[");
    json::each(values) { current =>
        if !numeric(current) || n >= 512 { return false; }
        if n > 0 {
            let from, a = json::as_f64(previous);
            let to, b = json::as_f64(current);
            let indices = str("\"from_index\":", n - 1, ",\"to_index\":", n);
            if n > 1 { out.push(','); }
            format(out, "{", indices[..], ",\"previous\":", value::encode(previous)[..], ",\"current\":",
                value::encode(current)[..], ",\"difference\":");
            if a && b {
                if !is_finite(to - from) { return false; }
                json::format_number(out, to - from);
                if to < from {
                    if decreases.len > 0 { decreases.push(','); }
                    format(decreases, "{", indices[..], "}");
                }
            } else { complete = false; out.append("null"); }
            out.push(',');
            percent(to, from, a && b, out, true);
            out.push('}');
        }
        previous .= current;
        n++;
    }
    format(out, "],\"decreases\":[", decreases[..], "],\"all_steps_observed\":", complete, ",\"non_decreasing\":",
        if !complete { "null" } else if decreases.len == 0 { "true" } else { "false" }, "}");
    return n >= 2;
}

fn pairs(list: json::Node?, out: u8[>..]&) -> bool {
    guard list else { return false; }
    if !value::is_array(list) { return false; }
    out.append("{\"results\":[");
    var count = 0;
    json::each(list) { item =>
        let previous = json::member(item, "previous");
        let current = json::member(item, "current");
        if count >= 512 || !memory::keys_valid(item, " previous current ") || !numeric(previous) || !numeric(current) { return false; }
        if count > 0 { out.push(','); }
        out.push('{');
        let from, a = json::as_f64(previous);
        let to, b = json::as_f64(current);
        percent(to, from, a && b, out, false);
        out.push('}');
        count++;
    }
    out.append("]}");
    return true;
}

fn references(run: const agent::Run&, list: json::Node?, out: u8[>..]&) -> bool {
    guard list else { return false; }
    if !value::is_array(list) { return false; }
    var count = 0;
    var valid = true;
    var budget = 33554432;
    out.append("{\"results\":[");
    json::each(list) { entry =>
        if !memory::keys_valid(entry, " file line code ") || count >= 32 { return false; }
        let filename = value::text(entry, "file");
        let line = value::number(entry, "line", -1);
        let code, ok = json::as_string(json::member(entry, "code"));
        if !ok || line < 0 { return false; }
        var file: u8[>..] = [];
        var data: u8[>..] = [];
        var status: const u8[:] = "exact";
        var actual = str("null");
        if line == 0 { status = "invalid_line"; }
        else if filename.len == 0 || filename.len > 4096 || code.len > 8192 || contains(code, '\n') || contains(code, '\r') { status = "invalid_argument"; }
        else if !tools::resolve_for(run, filename, false, file) { status = "invalid_path"; }
        else if permissions::read_denied(run.denies, run.workspace, file) ||
                !store::read_bounded(file, min(budget, 8388608), data) || !tools::valid_text(data) { status = "unreadable"; }
        else {
            budget -= data.len;
            var first = 0;
            var index = 1;
            while index < line && first < data.len {
                let end = find(data[first..], "\n");
                first = if end < 0 { data.len } else { first + end + 1 };
                index++;
            }
            if first >= data.len { status = "line_out_of_range"; }
            else {
                let end = find(data[first..], "\n");
                let raw = if end < 0 { data[first..] } else { data[first..first + end] };
                let text = if ends_with(raw, "\r") { raw[..raw.len - 1] } else { raw };
                if text.len > 8192 { status = "line_too_long"; }
                else {
                    actual.clear();
                    json::format_string(actual, text);
                    if text != code { status = if trim(text) == trim(code) { "whitespace" } else { "mismatch" }; }
                }
            }
        }
        if count > 0 { out.push(','); }
        if status != "exact" { valid = false; }
        format(out, "{\"index\":", count, ",\"file\":", value::quoted(filename)[..], ",\"line\":", line,
            ",\"valid\":", status == "exact", ",\"match\":\"", status, "\",\"exactCode\":", actual[..], "}");
        count++;
    }
    format(out, "],\"valid\":", valid, "}");
    return count > 0;
}

fn evaluate(run: const agent::Run&, args: json::Node?, out: u8[>..]&) -> bool {
    let action = value::text(args, "action");
    if action == "record_provenance" { return provenance::evaluate(args, out); }
    if action == "text_length" && memory::keys_valid(args, " action text ") {
        let text, ok = json::as_string(json::member(args, "text"));
        if !ok || text.len > 131072 { return false; }
        let count, visible, words = grapheme::measure(text);
        if count > 32768 { return false; }
        format(out, "{\"characters\":", count, ",\"nonWhitespaceCharacters\":", visible, ",\"whitespaceDelimitedWords\":", words, "}");
        return true;
    }
    if action == "date_span" && memory::keys_valid(args, " action start end endpoint_counting ") {
        let start = value::text(args, "start");
        let end = value::text(args, "end");
        let mode = value::text(args, "endpoint_counting");
        let first = ordinal(start);
        let last = ordinal(end);
        if first < 0 || last < first || (mode != "elapsed" && mode != "inclusive") { return false; }
        format(out, "{\"start\":\"", start, "\",\"end\":\"", end, "\",\"endpoint_counting\":\"", mode,
            "\",\"days\":", last - first + (if mode == "inclusive" { 1 } else { 0 }), "}");
        return true;
    }
    if action == "sequence_changes" && memory::keys_valid(args, " action values ") { return sequence(json::member(args, "values"), out); }
    if action == "percentage_change" && memory::keys_valid(args, " action pairs ") { return pairs(json::member(args, "pairs"), out); }
    if action == "source_lines" && memory::keys_valid(args, " action references ") { return references(run, json::member(args, "references"), out); }
    return false;
}
