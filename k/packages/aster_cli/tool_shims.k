// Generate command dispatchers from all recorded versions. Only files with
// our complete dispatch header may be retired during a rebuild.
namespace toolshims;
import std;
import os;
import json;
import aster_json;
import aster_os;
import aster_core.config_paths;
import aster_core.store_files;
import .tool_store;
import .env_sources;

const HEADER = "#!/bin/sh\n# Aster project dispatch shim v1\n";
const LIMIT = 8192;

struct Command {
    name: u8[..255] = "",
    tool: u8[..255] = "",
}

fn add(commands: Command[>..]&, tool: const u8[:], name: const u8[:]) -> bool {
    if name.len == 0 || name.len > 255 || name == "." || name == ".." ||
       contains(name, 0) || contains(name, '/') || contains(name, '\\') { return false; }
    for i in commands.len {
        if commands[i].name[..] == name { commands[i].tool = tool; return true; }
    }
    if commands.len >= LIMIT { return false; }
    var next = Command { .. };
    next.name = name;
    next.tool = tool;
    commands.push(next);
    return true;
}

fn collect(commands: Command[>..]&, root: const u8[:], row: const toolstore::Receipt&) -> bool {
    let archive = toolstore::receipt_path(root, row, ".archive.json");
    let archived = stat_kind(archive, false) != 0;
    let file = if archived { str(archive[..]) } else { toolstore::receipt_path(root, row, ".files.json") };
    if !archived {
        if !add(commands, row.name, row.executable) { return false; }
        if stat_kind(file, false) == 0 { return true; }
    }
    var raw: u8[>..] = [];
    if !store::read_bounded(file, 16777216, raw) { return false; }
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let doc, issue = json::parse(raw, nodes, strings);
    if issue.len > 0 { return false; }
    let schema = value::text(doc, "schema");
    if archived {
        if schema != toolstore::ARCHIVE || value::text(doc, "name") != row.name[..] ||
           value::text(doc, "version") != row.version[..] || value::text(doc, "spec") != row.spec[..] { return false; }
    } else if schema != "aster.use.tool-acquire.files.v1" { return false; }
    let files = json::member(doc, if archived { "entrypoints" } else { "files" });
    if !value::is_object(files) { return false; }
    let folder = toolstore::installation(root, row);
    guard files else { return false; }
    var field = files.first;
    while field {
        let name = field.key;
        let data, valid = json::as_string(field);
        field .= field.next;
        if !valid { return false; }
        if !archived {
            if !toolstore::digest(data) { return false; }
            if name == row.executable[..] || contains(name, '/') { continue; }
            let member = config::join_path(folder, name);
            let mode = stat_mode(member, false);
            if stat_kind(member, false) != 1 || mode < 0 || (mode & 73) == 0 { continue; }
        }
        if !add(commands, row.name, name) { return false; }
    }
    return true;
}

fn append_argument(script: u8[>..]&, value: const u8[:]) {
    script.push('\'');
    for byte in value {
        if byte == '\'' { script.append("'\"'\"'"); }
        else { script.push(byte); }
    }
    script.append("' ");
}

fn stale(file: const u8[:]) -> bool {
    if stat_kind(file, false) != 1 { return false; }
    let fd = os_reader::open(file);
    if fd == 0 { return false; }
    defer os_reader::close(fd);
    var data: u8[>..] = [];
    return os_reader::read(fd, data, HEADER.len) == HEADER.len && data[..] == HEADER;
}

fn rebuild(home: const u8[:], root: const u8[:]) -> i64 {
    var image: u8[>..] = [];
    var absolute: u8[>..] = [];
    if !product::executable(image) || !realpath(image, absolute) { return -1; }
    let lock = envsources::lock(root);
    if lock == 0 { return -1; }
    defer filelock::release(lock);
    var rows: toolstore::Receipt[>..] = [];
    var reason: u8[>..] = [];
    if !toolstore::inventory(root, rows, reason) { return -1; }
    var commands: Command[>..] = [];
    for row in rows { if !collect(commands, root, row) { return -1; } }
    sort(commands[..]) { a, b => compare(a.name, b.name) < 0 }
    let folder = config::join_path(root, "shims");
    if !os::make_dir_all(folder) || stat_kind(folder, false) != 2 { return -1; }
    var prior: dirscan::Entry[>..] = [];
    if !dirscan::read(folder, prior) || prior.len > LIMIT { return -1; }
    var start = str(HEADER, "exec ");
    append_argument(start, absolute);
    start.append("'--no-auto-update' 'tool' 'shim-exec' ");
    append_argument(start, home);
    for item in commands {
        var script = str(start[..]);
        append_argument(script, item.tool);
        append_argument(script, item.name);
        script.append("\"$@\"\n");
        let dest = config::join_path(folder, item.name);
        if !write_file_atomic(dest, script) || !chmod(dest, 493) { return -1; }
    }
    for entry in prior {
        if entry.kind != 1 { continue; }
        var kept = false;
        for item in commands { if item.name[..] == entry.name[..] { kept = true; break; } }
        if kept { continue; }
        let file = config::join_path(folder, entry.name);
        if stale(file) && !os::delete_file(file) { return -1; }
    }
    return commands.len;
}
