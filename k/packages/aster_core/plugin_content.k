// The native publisher hashes relative UTF-8 paths in byte order. Follow no
// links from the store, and include every regular file in the surface.
namespace plugin;
import std;
import os;
import path;
import binary;
import crypto;
import text.unicode;
import json;
import aster_os;
import .store;
import .config;
import .value;

const MAX_UNPACKED = 67108864;
const SELECTION = "studio-installed-plugins";
const SELECTION_SCHEMA = "aster.use.selection-snapshot.v1";

struct Scope {
    requested: u8[..4096] = "",
    workspace: u8[..4096] = "",
    store_root: u8[..4096] = "",
    handle: u64 = 0,
    generation: i64 = 0,
    revision: u8[..71] = "",
    receipt: u8[..71] = "",
}

struct Surface {
    kind: u8[] = "",
    name: u8[] = "",
    directory: u8[] = "",
    entry: u8[] = "",
    hash: u8[] = "",
}

fn digest(data: const u8[:]) -> u8[>..] {
    var hex: u8[>..] = [];
    crypto::sha256_hex(data, hex);
    return str("sha256:", hex[..]);
}

fn valid_digest(s: const u8[:]) -> bool {
    if s.len != 71 || !starts_with(s, "sha256:") { return false; }
    for c in s[7..] { if !contains("0123456789abcdef", c) { return false; } }
    return true;
}

fn segment(key: const u8[:]) -> bool {
    if key.len == 0 || key[..] == "." || key[..] == ".." { return false; }
    for c in key { if !ascii::is_alnum(c) && !contains("-._", c) { return false; } }
    return true;
}

fn encoded(id: const u8[:]) -> u8[>..] {
    var out: u8[>..] = [];
    if id.len > 200 || !contains(id, '/') || ends_with(id, "/") { return out; }
    for part in split(id, '/') {
        if !segment(part) { out.clear(); return out; }
        if out.len > 0 { out.append("%2F"); }
        out.append(part);
    }
    return out;
}

fn regular(root: const u8[:], relative: const u8[:], directory: bool) -> bool {
    if relative.len == 0 || path::is_abs(relative) || contains(relative, '\\') || contains(relative, ':') ||
        contains(relative, 0) || ends_with(relative, "/") || root.len + relative.len > 4000 || stat_kind(root, false) != 2 { return false; }
    var cursor = str(root);
    each_split(relative, '/') { component =>
        if component.len == 0 || component == "." || component == ".." || stat_kind(cursor, false) != 2 { return false; }
        format(cursor, "/", component);
    }
    return stat_kind(cursor, false) == (if directory { 2 } else { 1 });
}

fn workspace_ok(scope: const Scope&, request: const u8[:]) -> bool {
    if !path::is_abs(request) || contains(request, 0) || scope.handle == 0 { return false; }
    var actual: u8[>..] = [];
    var current: u8[>..] = [];
    return realpath(request, actual) && actual[..] == scope.workspace &&
        realpath(scope.requested, current) && current[..] == scope.workspace &&
        filelock::matches_directory(scope.handle, scope.workspace);
}

struct File {
    relative: u8[..4000] = "",
    size: i64 = 0,
}

fn gather(root: const u8[:], relative: const u8[:], files: File[>..]&, total: i64&, entries: i64&, queue: File[>..]&) -> bool {
    let dir = if relative.len == 0 { str(root) } else { config::join_path(root, relative) };
    var list: dirscan::Entry[>..] = [];
    if stat_kind(dir, false) != 2 || !dirscan::read(dir, list) || list.len > 512 - entries { return false; }
    entries += list.len;
    for entry in list {
        let rel = if relative.len == 0 { str(entry.name[..]) } else { str(relative, "/", entry.name[..]) };
        if root.len + rel.len >= 4000 || !unicode::valid_utf8(rel) || contains(rel[..], '\\') ||
            contains(rel[..], ':') || contains(rel[..], 0) || entry.name == "." || entry.name == ".." { return false; }
        let info, ok = os::lstat(config::join_path(root, rel));
        if !ok || info.kind != entry.kind { return false; }
        if info.kind == 2 {
            var folder = File { .. };
            folder.relative.append(rel[..]);
            queue.push(folder);
        } else if info.kind == 1 {
            if info.size < 0 || info.size > MAX_UNPACKED - total { return false; }
            total += info.size;
            var file = File { size: info.size, .. };
            file.relative.append(rel[..]);
            files.push(file);
        } else { return false; }
    }
    return true;
}

fn verified(root: const u8[:], expected: const u8[:]) -> bool {
    if !valid_digest(expected) { return false; }
    var files: File[>..] = [];
    var entries = 0;
    var bytes = 0;
    var queue: File[>..] = [];
    if !gather(root, "", files, bytes, entries, queue) { return false; }
    var index = 0;
    while index < queue.len {
        let directory = queue[index];
        if !gather(root, directory.relative, files, bytes, entries, queue) { return false; }
        index++;
    }
    if files.len == 0 { return false; }
    sort(files[..]) { a, b => compare(a.relative, b.relative) < 0 }
    var data: u8[>..] = [];
    for file, i in files {
        if i > 0 && files[i-1].relative == file.relative { return false; }
        data.append(file.relative);
        data.push(0);
        binary::write_i64le(data, file.size);
        let begin = data.len;
        if !regular(root, file.relative, false) || !store::read_bounded(config::join_path(root, file.relative), file.size, data) ||
            data.len != begin + file.size { return false; }
    }
    return digest(data)[..] == expected;
}

fn executable(root: const u8[:], file: const u8[:]) -> bool {
    if !regular(root, file, false) { return false; }
    var host: u8[>..] = [];
    if !host_os(host) { return false; }
    let mode = stat_mode(config::join_path(root, file), false);
    return host[..] == "windows" || (mode >= 0 && mode & 64 != 0);
}

fn valid_surface(scope: const Scope&, item: const Surface&) -> bool {
    let at = scope.store_root.len + 1;
    if at > item.directory.len || !starts_with(item.directory, scope.store_root) ||
        !regular(scope.store_root, item.directory[at..], true) || !verified(item.directory, item.hash) { return false; }
    return item.kind == "skill" || executable(item.directory, item.entry);
}

fn tool(items: const Surface[:], name: const u8[:]) -> i64 {
    for item, i in items { if item.kind == "tool" && item.name == name { return i; } }
    return -1;
}
