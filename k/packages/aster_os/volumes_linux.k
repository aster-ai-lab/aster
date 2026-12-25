namespace volume;
import std;
import os;
import binary;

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
