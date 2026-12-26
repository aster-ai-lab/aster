namespace store;
import std;
import os;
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

fn product_home() -> u8[>..] {
    var root: u8[>..] = [];
    if env("ASTER_HOME", root) && root.len > 0 { return root; }
    if env("GROK_HOME", root) && root.len > 0 { return root; }
    let home = config::home();
    if home.len > 0 { root.append(config::join_path(home, ".aster")); }
    else { root.append(".aster"); }
    return root;
}
