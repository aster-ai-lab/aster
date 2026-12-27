namespace volume;
import std;
import os;
import binary;
import .duplex_posix;

import .active_paths;
import ffi;
extern fn errno_ptr() -> u64 = "__errno_location";

extern fn fs_info(name: const u8&, out: u8&) -> i32 = "statfs";

fn network(path: const u8[:]) -> bool {
    if path.len == 0 || contains(path, 0) { return false; }
    let name = str(path, "\0");
    var data: u8[256] = [0; 256];
    if fs_info(name[0], data[0]) != 0 { return false; }
    let kind = binary::u32le(data, 0) as i64;
    for magic in [0x6969, 0x517b, 0xfe534d42, 0xff534d42, 0x01021997, 0x73757245, 0x5346414f, 0x6b414653,
        0x00c36400, 0x0bd00bd0, 0x01161970, 0x47504653, 0x7461636f, 0x18031977, 0x65735546] {
        if kind == magic { return true; }
    }
    return false;
}

fn mounts(out: u8[>..]&) -> bool {
    var rows: u8[>..] = [];
    if !read_file("/proc/self/mountinfo", rows) || rows.len == 0 || rows.len > 16777216 { return false; }
    for row in split(rows[..], '\n') {
        if row.len == 0 { continue; }
        var field = 0;
        for word in split(row, ' ') {
            field++;
            if field != 5 { continue; }
            var pos = 0;
            while pos < word.len {
                if word[pos] != '\\' { out.push(word[pos]); pos++; continue; }
                if pos + 4 > word.len { return false; }
                let code, ok = parse_int(str(word[pos + 1..pos + 4]), 8);
                if !ok || code <= 0 || code > 255 { return false; }
                out.push(code as! u8);
                pos += 4;
            }
            out.push(0);
            break;
        }
        if field != 5 { return false; }
    }
    return out.len > 0;
}

fn live(pid: i64) -> bool {
    return pid > 0 && pid <= 2147483647 && is_dir(str("/proc/", pid));
}

fn working_dirs(out: u8[>..]&) -> bool {
    var current: u8[>..] = [];
    var entries: u8[>..] = [];
    if !cwd(current) || !list_dir("/proc", entries) { return false; }
    var own = false;
    for pid in split(entries[..], '\n') {
        if pid.len == 0 || !ascii::is_digit(pid[0]) { continue; }
        var dir: u8[>..] = [];
        if !readlink(str("/proc/", pid, "/cwd"), dir) { continue; }
        if dir[..] == current[..] { own = true; }
        out.append(dir[..]);
        out.push(0);
    }
    return own;
}

// Linux LP64 sys/stat.h and sys/vfs.h. st_blocks counts 512-byte units
// including sparse files. statfs uses f_frsize for filesystem block counts.
extern fn link_stat(name: const u8&, out: u8&) -> i32 = "lstat";

fn storage(path: const u8[:]) -> i64, u64, i64, i32 {
    var arch: u8[>..] = [];
    var data: u8[256] = [0; 256];
    let name = str(path, "\0");
    if !host_arch(arch) || link_stat(name[0], data[0]) != 0 { return -1, 0, 0, 0; }
    let mode = binary::u32le(data, if arch[..] == "amd64" { 24 } else { 16 }) & 0xf000;
    let blocks = binary::u64le(data, 64);
    if blocks > 18014398509481983 { return -1, 0, 0, 0; }
    return (blocks as! i64) * 512, binary::u64le(data, 0), binary::u64le(data, 88) as! i64,
        if mode == 0x4000 { 2 } else if mode == 0xa000 { 3 } else { 1 };
}

fn capacity(path: const u8[:]) -> i64, i64 {
    var data: u8[256] = [0; 256];
    let name = str(path, "\0");
    if fs_info(name[0], data[0]) != 0 { return -1, -1; }
    let unit = binary::u64le(data, 72);
    let unit_size = if unit == 0 { binary::u64le(data, 8) } else { unit };
    let total = binary::u64le(data, 16);
    let free = binary::u64le(data, 32);
    if unit_size == 0 || max(total, free) > 9223372036854775807 / unit_size { return -1, -1; }
    return (total * unit_size) as! i64, (free * unit_size) as! i64;
}

fn signal_target(pid: i64, image: u8[>..]&) -> bool {
    var executable: u8[>..] = [];
    if !live(pid) || !realpath(str("/proc/", pid, "/exe"), executable) { return false; }
    for part in split(executable, '/') { image.clear(); image.append(part); }
    return image.len > 0;
}

fn signal_term(pid: i64) -> bool {
    return pid > 0 && pid <= 2147483647 && (duplex::terminate(pid as! i32, 15) == 0 || !live(pid));
}

fn running_paths(root: const u8[:], out: u8[>..]&) -> bool {
    var entries: u8[>..] = [];
    if !list_dir("/proc", entries) { return false; }
    for pid in split(entries[..], '\n') {
        if pid.len == 0 || !ascii::is_digit(pid[0]) { continue; }
        var exe: u8[>..] = [];
        if readlink(str("/proc/", pid, "/exe"), exe) { activepaths::collect(root, exe, out); }
        let id = os_reader::open(str("/proc/", pid, "/cmdline"));
        if id == 0 {
            let err = ffi::bytes(errno_ptr(), 4);
            if err.len != 4 { return false; }
            let n = binary::u32le(err, 0);
            if n == 1 || n == 2 || n == 3 || n == 13 || n == 22 { continue; }
            return false;
        }
        defer os_reader::close(id);
        var buf: u8[>..] = [];
        defer secure_zero(buf[..]);
        loop {
            let n = os_reader::read(id, buf, min(65536, activepaths::MAX_ARGS + 1 - buf.len));
            if n < 0 || buf.len > activepaths::MAX_ARGS { return false; }
            if n == 0 { break; }
        }
        activepaths::unix_argv(root, buf, buf.len, out);
    }
    return true;
}
