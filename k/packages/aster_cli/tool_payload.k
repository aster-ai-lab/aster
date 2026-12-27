// Stage the complete distribution under its installation lock. Package
// scripts are never invoked. Only signed Node distributions retain links.
namespace toolpayload;
import std;
import os;
import path;
import time;
import crypto;
import json;
import archive.tar;
import archive.zip;
import compress.gzip;
import aster_json;
import aster_os;
import aster_office.container;
import aster_core.config_paths;
import aster_core.store;
import .tool_integrity;
import .tool_store;
import .tool_activate;
import .env_sources;

const DOWNLOAD = 209715200;
const EXPANDED = 536870912;
enum Kind { File, Directory, Link }
struct Part {
    kind: Kind = .File,
    path: u8[..1024] = "",
    first: i64 = 0,
    end: i64 = 0,
    executable: bool = false,
}

root struct Files {
    primary: u8[..1024] = "",
    archive_hash: u8[..64] = "",
    commands: u8[>..] = [],
    parts: Part[>..] = [],
    data: u8[>..] = [],
}

fn add(files: Files&, path: const u8[:], bytes: const u8[:], executable: bool, kind: Kind = .File) -> bool {
    var part = Part { first: files.data.len, end: files.data.len + bytes.len, executable: executable, .. };
    if path.len > part.path.cap || !toolcheck::member(path) || part.end > EXPANDED ||
       files.parts.len >= toolcheck::MAX_ENTRIES { return false; }
    part.kind = kind;
    part.path = path;
    files.data.append(bytes);
    files.parts.push(part);
    return true;
}

fn archive(files: Files&, name: const u8[:], raw: const u8[:]) -> bool {
    if raw.len == 0 || raw.len > DOWNLOAD { return false; }
    if ends_with(name, ".tar.gz") || ends_with(name, ".tgz") {
        var data: u8[>..] = [];
        var arc = tar::Archive { .. };
        if gzip::decompress(raw, EXPANDED, data) <= 0 || !tar::parse(data, arc) ||
           arc.entries.len > toolcheck::MAX_ENTRIES { return false; }
        for item, i in arc.entries {
            var key = tar::entry_name(arc, i);
            if starts_with(key, "./") { key = key[2..]; }
            if item.typeflag == tar::TYPE_DIR { continue; }
            if item.typeflag != tar::TYPE_FILE || !add(files, key, tar::entry_data(data, arc, i), (item.mode & 73) != 0) {
                return false;
            }
        }
    } else if ends_with(name, ".zip") {
        var book = opc::Book { .. };
        if !opc::open_archive(raw, book, DOWNLOAD, EXPANDED) { return false; }
        for part, i in book.parts {
            let key = opc::name(book, i);
            if ends_with(key, "/") { continue; }
            if !add(files, key, book.buffer[part.offset..part.offset+part.size], ends_with(key, ".exe")) { return false; }
        }
    } else { return false; }
    return unique(files);
}

fn unique(files: Files&) -> bool {
    sort(files.parts[..]) { a, b => compare(a.path, b.path) < 0 }
    for i in 1..files.parts.len {
        if files.parts[i-1].path[..] == files.parts[i].path[..] { return false; }
    }
    return files.parts.len > 0;
}

fn program(files: Files&, tool: const u8[:]) -> i64 {
    if files.parts.len == 0 { return -1; }
    let prefix, _, nested = split_once(files.parts[0].path, '/');
    var common = nested;
    var chosen = -1;
    for part, i in files.parts {
        let top, _, has_dir = split_once(part.path, '/');
        if !has_dir || top != prefix { common = false; }
        let name = path::base(part.path);
        if name == tool || name == str(tool, ".exe")[..] || (tool == "rg" && name == "ripgrep") {
            if chosen >= 0 { return -1; }
            chosen = i;
        }
    }
    if chosen == -1 && files.parts.len == 1 { chosen = 0; }
    if chosen < 0 { return -1; }
    if common {
        let skip = prefix.len + 1;
        for i in files.parts.len {
            let relative = str(files.parts[i].path[skip..]);
            files.parts[i].path = relative[..];
        }
    }
    files.parts[chosen].path = tool;
    files.parts[chosen].executable = true;
    return chosen;
}

fn npm(files: Files&, tool: const u8[:], raw: const u8[:]) -> bool {
    var pack = Files { .. };
    if !archive(pack, "package.tgz", raw) { return false; }
    var key: u8[>..] = [];
    for part in pack.parts {
        if part.path[..] != "package/package.json" { continue; }
        var nodes: json::Node[>..] = [];
        var strings: u8[>..] = [];
        let doc, issue = json::parse(pack.data[part.first..part.end], nodes, strings);
        if issue.len > 0 { return false; }
        let bin = json::member(doc, "bin");
        let single, ok = json::as_string(bin);
        let path = if ok { single } else { value::text(bin, tool) };
        let target = if starts_with(path, "./") { path[2..] } else { path };
        if !toolcheck::member(target) { return false; }
        format(key, "package/", target);
    }
    for part in pack.parts {
        if part.path[..] != key[..] || part.first == part.end { continue; }
        let script = pack.data[part.first..part.end];
        if (ends_with(key, ".js") || ends_with(key, ".mjs")) && !starts_with(script, "#!") {
            return add(files, tool, str("#!/usr/bin/env node\n", script), true);
        }
        return add(files, tool, script, true);
    }
    return false;
}

fn publish(root: const u8[:], tool: const u8[:], version: const u8[:], files: const Files&,
           windows: bool, activate: bool = false) -> bool {
    let spec = toolstore::catalog(tool);
    if spec.len == 0 || files.parts.len == 0 || !toolstore::valid_version(version) { return false; }
    let lock = envsources::lock(root);
    if lock == 0 { return false; }
    defer filelock::release(lock);
    var row = toolstore::Receipt { installed: time::wall_ns() / 1000000, .. };
    row.name = tool;
    row.spec = spec;
    row.version = version;
    row.executable = tool;
    for directory in ["installs", "receipts"] {
        if !store::private_dir(config::join_path(root, directory)) ||
           !store::private_dir(toolstore::child(root, directory, tool)) { return false; }
    }
    let install = toolstore::installation(root, row);
    let receipt = toolstore::receipt_path(root, row, ".json");
    let archived = files.archive_hash.len != 0;
    let metadata = toolstore::receipt_path(root, row, if archived { ".archive.json" } else { ".files.json" });
    if stat_kind(install, false) != 0 || stat_kind(receipt, false) != 0 || stat_kind(metadata, false) != 0 ||
       stat_kind(toolstore::receipt_path(root, row, if archived { ".files.json" } else { ".archive.json" }), false) != 0 { return false; }
    let stage = config::join_path(root, str(".acquire-", store::unique()[..]));
    if !os_detail::make_dir_exclusive(stage) { return false; }
    defer { if stat_kind(stage, false) == 2 { os::remove_dir_all(stage); } }
    if !windows && !chmod(stage, 448) { return false; }
    var manifest = str("{\"schema\":\"aster.use.tool-acquire.files.v1\",\"files\":{");
    let primary = if archived { files.primary[..] } else { tool };
    if archived {
        manifest = str("{\"schema\":\"", toolstore::ARCHIVE, "\",\"name\":", value::quoted(tool),
            ",\"spec\":", value::quoted(spec), ",\"version\":", value::quoted(version),
            ",\"archive_sha256\":\"", files.archive_hash[..], "\",\"entrypoints\":{", files.commands[..],
            "},\"bin_dirs\":[\"", if windows { "." } else { "bin" }, "\"],\"entries\":{");
    }
    for part, i in files.parts {
        let relative = part.path[..];
        let file = config::join_path(stage, relative);
        let content = files.data[part.first..part.end];
        if i > 0 { manifest.push(','); }
        format(manifest, value::quoted(relative), ":");
        if !make_dir_all(path::dir(file)) || stat_kind(file, false) != 0 { return false; }
        if part.kind == .Directory {
            if !archived || !os_detail::make_dir_exclusive(file) { return false; }
            manifest.append("{\"kind\":\"directory\"}");
            continue;
        }
        if part.kind == .Link {
            if !archived || windows { return false; }
            format(manifest, "{\"kind\":\"symlink\",\"target\":", value::quoted(content), "}");
            continue;
        }
        if !write_file(file, content) || (!windows && !chmod(file, if part.executable { 493 } else { 420 })) ||
           !sync_file(file) { return false; }
        var sha: u8[>..] = [];
        crypto::sha256_hex(content, sha);
        if relative == primary {
            if !part.executable || content.len == 0 { return false; }
            row.sha = sha[..];
        }
        if archived {
            let mode = if windows { "null" } else if part.executable { "493" } else { "420" };
            format(manifest, "{\"kind\":\"file\",\"sha256\":\"", sha[..], "\",\"mode\":", mode, "}");
        } else { format(manifest, "\"", sha[..], "\""); }
    }
    // No path is written through a symlink. Targets must already be regular
    // files in this same staging tree.
    for part in files.parts {
        if part.kind != .Link { continue; }
        let target = files.data[part.first..part.end];
        var relative: u8[>..] = [];
        path::join(path::dir(part.path), target, relative);
        if stat_kind(config::join_path(stage, relative), false) != 1 ||
           !symlink(target, config::join_path(stage, part.path)) { return false; }
    }
    manifest.append("}}");
    if row.sha.len != 64 || !rename_file(stage, install) { return false; }
    var committed = false;
    defer {
        if !committed {
            os::delete_file(receipt);
            os::delete_file(metadata);
            os::remove_dir_all(install);
        }
    }
    if !store::write_private(metadata, manifest) || !store::write_private(receipt, toolactivate::encode(row)) { return false; }
    var checked = toolcheck::Contents { .. };
    var remaining: i64 = toolcheck::MAX_BYTES;
    if !toolcheck::inspect(root, row, checked, remaining) { return false; }
    committed = true;
    // The lock is still held after the complete tree verification. Publishing
    // the pointer here avoids reopening every member to activate it.
    return !activate || toolactivate::publish(root, row, windows);
}
