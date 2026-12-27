namespace cmdout;
import std;
import os;
import json;
import aster_json;
import aster_os;
import aster_core.config_paths;

fn home_label(home: const u8[:]) -> const u8[:] {
    let standard = config::join_path(config::home(), ".aster");
    var real: u8[>..] = [];
    if home == standard[..] || (realpath(standard, real) && home == real[..]) { return "~/.aster"; }
    return "$ASTER_HOME";
}

fn fail(reason: const u8[:]) -> i32 {
    write_stderr(str("Error: ", reason, "\n"));
    return 1;
}

fn line(out: u8[>..]&, depth: i64) {
    out.push('\n');
    for _ in depth { out.append("  "); }
}

recursive fn pretty(out: u8[>..]&, item: json::Node?, depth: i64 = 0) -> bool {
    guard item else { return false; }
    if depth > 128 || out.len > 67108864 { return false; }
    let object = value::is_object(item);
    if !object && !value::is_array(item) { value::write(out, item); return true; }
    out.push(if object { '{' } else { '[' });
    var child = item.first;
    while child {
        line(out, depth + 1);
        if object { json::format_key(out, child.key); out.push(' '); }
        if !pretty(out, child, depth + 1) { return false; }
        child .= child.next;
        if child { out.push(','); }
    }
    if item.first { line(out, depth); }
    out.push(if object { '}' } else { ']' });
    return true;
}

fn write(text: const u8[:]) -> i32 {
    if !duplex::prepare_output() { return fail("Cannot initialize standard output"); }
    let status = duplex::write_stream(text);
    if status == 1 { return fail("Cannot write to stdout"); }
    return max(0, status);
}

fn machine(item: json::Node?) -> i32 {
    var out: u8[>..] = [];
    if !pretty(out, item) { return fail("Invalid JSON result"); }
    out.push('\n');
    return write(out);
}
