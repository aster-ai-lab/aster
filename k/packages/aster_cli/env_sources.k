// The tool store tracks declaration files by native path. Paths are byte
// arrays in the on-disk format, so a Unix filename need not be UTF-8.
namespace envsources;
import std;
import os;
import path;
import time;
import json;
import aster_json;
import aster_os;
import aster_core.store_files;
import aster_core.config_paths;
import .command_output;
import .tool_record;

const MAX_BYTES = 4194304;
const MAX_SOURCES = 4096;
struct Entry { first: i64, last: i64 }
root struct Paths {
    rows: Entry[>..] = [],
    bytes: u8[>..] = [],
}

fn lock(root: const u8[:]) -> u64 {
    let lock = config::join_path(root, ".install.lock");
    if stat_kind(lock, false) == 0 && !append_file(lock, "") { invalid("cannot create install lock"); return 0; }
    if stat_kind(lock, false) != 1 { invalid("invalid install lock"); return 0; }
    var handle: u64 = 0;
    for _ in 50 {
        handle = filelock::acquire(lock, true);
        if handle != 0 { break; }
        sleep_ms(20);
    }
    if handle == 0 { invalid("cannot acquire install lock"); }
    return handle;
}

fn track(root: const u8[:], sources: const u8[:], windows: bool) -> bool {
    if sources.len == 0 { return true; }
    let handle = lock(root);
    if handle == 0 { return false; }
    defer filelock::release(handle);
    let file = config::join_path(root, "env-sources-v1.json");
    let schema = if windows { "aster.use.env-sources.windows.v1" } else { "aster.use.env-sources.unix.v1" };
    var paths = Paths { .. };
    if !read(file, schema, paths) { return false; }
    let before = paths.rows.len;
    for source in split(sources, 0) {
        if source.len == 0 { continue; }
        if !insert(paths, source) { return false; }
    }
    if before == paths.rows.len { return true; }
    return write(file, schema, paths);
}

fn read(file: const u8[:], schema: const u8[:], paths: Paths&) -> bool {
    if stat_kind(file, false) == 0 { return true; }
    var raw: u8[>..] = [];
    if !store::read_bounded(file, MAX_BYTES, raw) { return invalid("cannot read tracking data"); }
    return decode(file, raw, schema, paths);
}

fn write(file: const u8[:], schema: const u8[:], paths: Paths&) -> bool {
    let pool = paths.bytes[..];
    sort(paths.rows[..]) { a, b => compare(pool[a.first..a.last], pool[b.first..b.last]) < 0 }
    var out = str("{\n  \"schema\": \"", schema, "\",\n  \"paths\": [");
    for row, i in paths.rows {
        let source = pool[row.first..row.last];
        if i > 0 { out.push(','); }
        out.append("\n    [");
        let bytes = duplex::path_bytes(source);
        for byte, j in bytes {
            if j > 0 { out.push(','); }
            format(out, "\n      ", byte as i64);
        }
        out.append("\n    ]");
        if out.len > MAX_BYTES { return invalid("tracking exceeds its byte limit"); }
    }
    out.append(if paths.rows.len == 0 { "]\n}" } else { "\n  ]\n}" });
    if out.len > MAX_BYTES { return invalid("tracking exceeds its byte limit"); }
    if !store::write_private(file, out) { return invalid("cannot publish tracking data"); }
    return true;
}

fn invalid(reason: const u8[:]) -> bool {
    cmdout::fail(str("invalid environment tracking: ", reason));
    return false;
}

fn insert(paths: Paths&, name: const u8[:]) -> bool {
    if !path::is_abs(name) { return invalid("source must be an absolute path"); }
    for row in paths.rows { if paths.bytes[row.first..row.last] == name { return true; } }
    if paths.rows.len >= MAX_SOURCES { return invalid("source count exceeds 4096"); }
    let first = paths.bytes.len;
    paths.bytes.append(name);
    paths.rows.push(Entry { first: first, last: paths.bytes.len });
    return true;
}

fn decode(file: const u8[:], raw: const u8[:], schema: const u8[:], paths: Paths&) -> bool {
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let doc, issue = json::parse(raw, nodes, strings);
    var reason: u8[>..] = [];
    if !toolrecord::fields(doc, raw, file, ["schema", "paths"], reason) {
        if reason.len > 0 { cmdout::fail(reason); return false; }
        return invalid("unsupported schema or source count");
    }
    let items = json::member(doc, "paths");
    if issue.len > 0 || value::text(doc, "schema") != schema || !value::is_array(items) {
        return invalid("unsupported schema or source count");
    }
    guard items else { return false; }
    var count = 0;
    json::each(items) { row =>
        count++;
        if count > MAX_SOURCES || !value::is_array(row) { return invalid("unsupported schema or source count"); }
        var encoded: u8[>..] = [];
        json::each(row) { unit =>
            let byte, ok = json::as_i64(unit);
            if !ok || byte < 0 || byte > 255 { return invalid("invalid path bytes"); }
            encoded.push(byte as! u8);
        }
        var name: u8[>..] = [];
        if !duplex::decode_path(encoded, name) { return invalid("invalid Windows path units"); }
        if !insert(paths, name) { return false; }
    }
    return true;
}
