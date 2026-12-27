// Activate a verified installation in the same store used by exec. Keep the
// previous pointer until its matching receipt is durably published.
namespace toolactivate;
import std;
import os;
import json;
import aster_json;
import aster_os;
import aster_core.config_paths;
import aster_core.store_files;
import .tool_shims;
import .tool_store;
import .env_sources;
import .env_command;
import .tool_integrity;
import .command_output;

fn verify(root: const u8[:], name: const u8[:], version: const u8[:], row: toolstore::Receipt&, remaining: i64&) -> bool {
    if !toolstore::load(row, root, name, version) || row.spec[..] != toolstore::catalog(name) ||
       row.executable[..] != name {
        cmdout::fail(str("tool not installed: ", name, "@", version, " (downloads disabled)"));
        return false;
    }
    if stat_kind(toolstore::receipt_path(root, row, ".archive.json"), false) == 0 &&
       stat_kind(toolstore::receipt_path(root, row, ".files.json"), false) == 0 {
        cmdout::fail(str("installation manifest missing for ", name, "@", version, "; reinstall this version before creating a lock"));
        return false;
    }
    var files = toolcheck::Contents { .. };
    if !toolcheck::inspect(root, row, files, remaining) {
        cmdout::fail(str("installed or downloaded files do not match env lock for ", name));
        return false;
    }
    return true;
}

fn shim(root: const u8[:], row: const toolstore::Receipt&, command: const u8[:],
        target: const u8[:], windows: bool, archived: bool) -> bool {
    if !envcommand::name_ok(command, true) { return false; }
    let file = toolstore::child(root, "shims", str(command, if windows && archived { ".cmd" } else { "" }));
    let name = row.name[..];
    var script: u8[>..] = [];
    if windows {
        format(script, "@echo off\r\nsetlocal DisableDelayedExpansion\r\nset \"root=%~dp0..\"\r\n",
            "set /p version=<\"%root%\\current\\", name, "\"\r\n\"%root%\\installs\\",
            name, "\\%version%\\");
        for byte in target {
            if byte == '%' { script.push('%'); }
            script.push(if byte == '/' { '\\' } else { byte });
        }
        script.append("\" %*\r\n");
    } else {
        format(script, "#!/bin/sh\nset -eu\nhere=$(CDPATH= cd -- \"$(dirname -- \"$0\")\" && pwd)\n",
            "root=$(CDPATH= cd -- \"$here/..\" && pwd)\nversion=$(cat -- \"$root/current/", name,
            "\")\nexec \"$root/installs/", name, "/$version\"/");
        toolshims::append_argument(script, target);
        script.append("\"$@\"\n");
    }
    let kind = stat_kind(file, false);
    return (kind == 0 || kind == 1) && write_file_atomic(file, script) && (windows || chmod(file, 493));
}

fn shims(root: const u8[:], row: const toolstore::Receipt&, windows: bool) -> bool {
    let file = toolstore::receipt_path(root, row, ".archive.json");
    if stat_kind(file, false) == 0 { return shim(root, row, row.executable, row.executable, windows, false); }
    var raw: u8[>..] = [];
    if !store::read_bounded(file, 16777216, raw) { return false; }
    var nodes: json::Node[>..] = [];
    var pool: u8[>..] = [];
    let doc, issue = json::parse(raw, nodes, pool);
    let commands = json::member(doc, "entrypoints");
    if issue.len > 0 || !value::is_object(commands) { return false; }
    guard commands else { return false; }
    let folder = toolstore::installation(root, row);
    json::each(commands) { entry =>
        let target, valid = json::as_string(entry);
        var resolved: u8[>..] = [];
        if !valid || !toolstore::member(folder, target, resolved) ||
           !shim(root, row, entry.key, target, windows, true) { return false; }
    }
    return true;
}

fn encode(row: const toolstore::Receipt&) -> u8[>..] {
    return str("{\n  \"schema\": \"", toolstore::SCHEMA, "\",\n  \"name\": ", value::quoted(row.name),
        ",\n  \"spec\": ", value::quoted(row.spec), ",\n  \"version\": ", value::quoted(row.version),
        ",\n  \"executable\": ", value::quoted(row.executable), ",\n  \"sha256\": ", value::quoted(row.sha),
        ",\n  \"installedAtMs\": ", row.installed, "\n}");
}

fn publish(root: const u8[:], row: const toolstore::Receipt&, windows: bool) -> bool {
    for dir in ["shims", "current", "receipts"] {
        let folder = config::join_path(root, dir);
        if !make_dir_all(folder) || stat_kind(folder, false) != 2 { return false; }
    }
    let pointer = toolstore::child(root, "current", row.name);
    let receipt = toolstore::child(root, "receipts", str(row.name[..], ".json"));
    let kind = stat_kind(receipt, false);
    if kind != 0 && kind != 1 { return false; }
    var previous: u8[>..] = [];
    let existed = stat_kind(pointer, false) != 0;
    if existed && !store::read_bounded(pointer, 4096, previous) { return false; }
    if !shims(root, row, windows) || !write_file_atomic(pointer, str(row.version[..], "\n")) { return false; }
    if write_file_atomic(receipt, encode(row)) { return true; }
    if existed { write_file_atomic(pointer, previous); }
    else { delete_file(pointer); }
    return false;
}

fn activate(root: const u8[:], name: const u8[:], version: const u8[:], windows: bool) -> bool {
    let handle = envsources::lock(root);
    if handle == 0 { return false; }
    defer filelock::release(handle);
    var row = toolstore::Receipt { .. };
    var remaining: i64 = toolcheck::MAX_BYTES;
    if !verify(root, name, version, row, remaining) { return false; }
    if publish(root, row, windows) { return true; }
    cmdout::fail(str("cannot activate ", name, "@", version));
    return false;
}
