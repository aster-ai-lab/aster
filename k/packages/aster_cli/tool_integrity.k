// Locking compares complete trees, including unlisted files. Directories
// are scanned without following links. File contents share one byte budget.
namespace toolcheck;
import std;
import os;
import path;
import crypto;
import hex;
import json;
import text.unicode;
import aster_os;
import aster_json;
import aster_core.store_files;
import aster_core.config_paths;
import .command_output;
import .tool_store;

const MAX_ENTRIES = 8192;
const MAX_BYTES = 4294967296;

struct File { first: i64, end: i64, sha: u8[..64] = "" }
struct Dir { first: i64 = 0, end: i64 = 0 }
root struct Contents {
    files: File[>..] = [],
    paths: u8[>..] = [],
    archive: u8[..64] = "",
    record: u8[..64] = "",
}

fn member(name: const u8[:]) -> bool {
    if name.len == 0 || name[0] == '/' || ends_with(name, "/") || contains(name, '\\') ||
       contains(name, ':') || contains(name, 0) || find(name, "//") >= 0 || !unicode::valid_utf8(name) { return false; }
    for part in split(name, '/') { if part == "." || part == ".." { return false; } }
    return true;
}

fn add(data: Contents&, name: const u8[:], sha: const u8[:]) -> bool {
    if !member(name) || !toolstore::digest(sha) || data.files.len >= MAX_ENTRIES || data.archive.len > 0 { return false; }
    var file = File { first: data.paths.len, end: data.paths.len + name.len, .. };
    file.sha = sha;
    data.files.push(file);
    data.paths.append(name);
    return true;
}

fn order(data: Contents&) -> bool {
    if data.archive.len > 0 { return data.files.len == 0 && data.record.len == 64; }
    if data.files.len == 0 { return false; }
    let pool = data.paths[..];
    sort(data.files[..]) { a, b => compare(pool[a.first..a.end], pool[b.first..b.end]) < 0 }
    for i in 1..data.files.len {
        let a = data.files[i-1];
        let b = data.files[i];
        if pool[a.first..a.end] == pool[b.first..b.end] { return false; }
    }
    return true;
}

fn same(a: const Contents&, b: const Contents&) -> bool {
    if a.archive[..] != b.archive[..] || a.record[..] != b.record[..] || a.files.len != b.files.len { return false; }
    for f, i in a.files {
        let g = b.files[i];
        if f.sha[..] != g.sha[..] || a.paths[f.first..f.end] != b.paths[g.first..g.end] { return false; }
    }
    return true;
}

fn file_matches(file: const u8[:], expected: const u8[:], remaining: i64&) -> bool {
    if !toolstore::digest(expected) { return false; }
    let size = stat_size(file, false);
    if size < 0 || size > remaining { return false; }
    let fd = os_reader::open(file);
    if fd == 0 { return false; }
    defer os_reader::close(fd);
    var state = crypto::sha256_init();
    var buf: u8[>..] = [];
    var total = 0;
    loop {
        buf.clear();
        let n = os_reader::read(fd, buf, 65536);
        if n < 0 || n > remaining { return false; }
        if n == 0 { break; }
        remaining -= n;
        total += n;
        crypto::sha256_update(state, buf);
    }
    var hexed: u8[>..] = [];
    let digest = crypto::sha256_final(state);
    hex::encode(hexed, digest[..]);
    return size == total && hexed[..] == expected;
}

fn inspect(root: const u8[:], row: const toolstore::Receipt&, files: Contents&, remaining: i64&) -> bool {
    let archive = toolstore::receipt_path(root, row, ".archive.json");
    let archived = stat_kind(archive, false) != 0;
    let path = if archived { str(archive[..]) } else { toolstore::receipt_path(root, row, ".files.json") };
    var raw: u8[>..] = [];
    if !store::read_bounded(path, 16777216, raw) { return false; }
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let doc, issue = json::parse(raw, nodes, strings);
    if issue.len > 0 { return false; }
    let entries = json::member(doc, if archived { "entries" } else { "files" });
    if !value::is_object(entries) { return false; }
    if archived {
        let sha = value::text(doc, "archive_sha256");
        if !toolstore::digest(sha) || value::text(doc, "schema") != toolstore::ARCHIVE ||
           value::text(doc, "name") != row.name[..] || value::text(doc, "spec") != row.spec[..] ||
           value::text(doc, "version") != row.version[..] { return false; }
        files.archive = sha;
        var encoded: u8[>..] = [];
        var digest: u8[>..] = [];
        if !cmdout::pretty(encoded, doc) { return false; }
        crypto::sha256_hex(encoded, digest);
        files.record = digest[..];
    } else if value::text(doc, "schema") != "aster.use.tool-acquire.files.v1" ||
              value::text(entries, row.executable) != row.sha[..] { return false; }
    var host: u8[>..] = [];
    if archived && !host_os(host) { return false; }
    var expected = 0;
    guard entries else { return false; }
    json::each(entries) { item =>
        expected++;
        if expected > MAX_ENTRIES || !member(item.key) { return false; }
    }
    let folder = toolstore::installation(root, row);
    if stat_kind(folder, false) != 2 || expected == 0 { return false; }
    var directories: Dir[>..] = [];
    directories.push(Dir { .. });
    var paths: u8[>..] = [];
    var index = 0;
    var count = 0;
    var visited = 0;
    while index < directories.len {
        let dir = directories[index];
        index++;
        let prefix = str(paths[dir.first..dir.end]);
        let folder_path = if prefix.len == 0 { str(folder[..]) } else { config::join_path(folder, prefix) };
        var children: dirscan::Entry[>..] = [];
        if !dirscan::read(folder_path, children) { return false; }
        visited += children.len;
        if visited > MAX_ENTRIES { return false; }
        for child in children {
            let relative = if prefix.len == 0 { str(child.name[..]) } else { str(prefix[..], "/", child.name[..]) };
            let file = config::join_path(folder_path, child.name);
            if !member(relative) || stat_kind(file, false) != child.kind { return false; }
            let info = json::member(entries, relative);
            let kind = value::text(info, "kind");
            if child.kind == 2 {
                if archived && kind != "directory" { return false; }
                directories.push(Dir { first: paths.len, end: paths.len + relative.len });
                paths.append(relative[..]);
                if !archived { continue; }
            } else if child.kind == 1 {
                let sha = if archived { value::text(info, "sha256") } else { value::text(entries, relative) };
                if archived {
                    if kind != "file" { return false; }
                    if host[..] == "windows" {
                        let mode = json::member(info, "mode");
                        guard mode else { return false; }
                        match mode.val { Null => {}, _ => { return false; } }
                    } else {
                        let mode = stat_mode(file, false);
                        if mode < 0 || (mode & 511) != value::number(info, "mode", -1) { return false; }
                    }
                } else if !add(files, relative, sha) { return false; }
                if !file_matches(file, sha, remaining) { return false; }
            } else if child.kind == 3 && archived && kind == "symlink" {
                var link: u8[>..] = [];
                var resolved: u8[>..] = [];
                var base: u8[>..] = [];
                if !readlink(file, link) || link[..] != value::text(info, "target") || path::is_abs(link) ||
                   !realpath(folder, base) || !toolstore::member(base, relative, resolved) { return false; }
            } else { return false; }
            count++;
        }
    }
    return expected == count && order(files);
}
