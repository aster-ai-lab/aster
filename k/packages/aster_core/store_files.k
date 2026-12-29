namespace store;
import std;
import os;
import path;
import uuid;
import aster_os;
import .config_paths;

const MAX_HISTORY = 67108864;

fn private_dir(dir: const u8[:]) -> bool {
    let kind = stat_kind(dir, false);
    if kind == 2 { return true; }
    if kind != 0 || !make_dir(dir) || stat_kind(dir, false) != 2 { return false; }
    return chmod(dir, 448);
}

fn read_bounded(file: const u8[:], cap: i64, out: u8[>..]&) -> bool {
    let info, ok = os::lstat(file);
    if !ok || info.kind != 1 || info.size < 0 || info.size > cap { return false; }
    let fd = os_reader::open(file);
    if fd == 0 { return false; }
    defer os_reader::close(fd);
    let start = out.len;
    loop {
        let n = os_reader::read(fd, out, min(65536, cap + 1 - (out.len - start)));
        if n < 0 || out.len - start > cap { return false; }
        if n == 0 { return true; }
    }
}

fn write_private(file: const u8[:], data: const u8[:]) -> bool {
    let kind = stat_kind(file, false);
    if kind != 1 && kind != 0 { return false; }
    if !write_file_atomic(file, data) { return false; }
    return chmod(file, 384);
}

// Atomic temp-file rename with 0600 permissions without F_FULLFSYNC, for
// derived caches backed by a separately synced authoritative journal.
fn write_private_fast(file: const u8[:], data: const u8[:]) -> bool {
    let kind = stat_kind(file, false);
    if kind != 1 && kind != 0 { return false; }
    let tmp = str(file, ".tmp");
    if !write_file(tmp, data) || !chmod(tmp, 384) { delete_file(tmp); return false; }
    if !rename_file(tmp, file) { delete_file(tmp); return false; }
    return true;
}

fn product_home() -> u8[>..] {
    var root: u8[>..] = [];
    if env("ASTER_HOME", root) && root.len > 0 { return root; }
    if env("GROK_HOME", root) && root.len > 0 { return root; }
    let home = config::home();
    if home.len > 0 { root.append(config::join_path(home, ".aster")); }
    else { root.append(".aster"); }
    return root;
}

// Publish without replacing a file that appeared after the preview.
fn publish_new(file: const u8[:], data: const u8[:]) -> bool {
    let folder = path::dir(file);
    let directory = if folder.len == 0 { "." } else { folder };
    let handle = filelock::pin_directory(directory);
    if handle == 0 { return false; }
    defer filelock::release(handle);
    var key: u8[>..] = [];
    uuid::format(uuid::v4(), key);
    let temporary = config::join_path(directory, str(".aster-create-", key[..]));
    if !write_private(temporary, data) { return false; }
    defer { if filelock::matches_directory(handle, directory) { delete_file(temporary); } }
    return sync_file(temporary) && filelock::matches_directory(handle, directory) && filelock::publish_once(temporary, file);
}
