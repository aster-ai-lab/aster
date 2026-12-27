namespace volume;
import std;
import os;
import ffi;
import .duplex_windows;

extern "kernel32" {
    fn GetDriveTypeW(name: u64) -> u32;
    fn OpenProcess(access: u32, inherit: i32, pid: u32) -> u64;
    fn WaitForSingleObject(handle: u64, ms: u32) -> u32;
    fn CloseHandle(handle: u64) -> i32;
}

fn network(path: const u8[:]) -> bool {
    if starts_with(path, "\\\\") || starts_with(path, "//") { return true; }
    if path.len < 3 || path[1] != ':' { return false; }
    let root = duplex::wide(str(path[..2], "\\"));
    return GetDriveTypeW(ffi::slice_ptr(root)) == 4;
}

fn mounts(out: u8[>..]&) -> bool {
    for drive in "ABCDEFGHIJKLMNOPQRSTUVWXYZ" {
        out.push(drive);
        out.append(":\\\0");
    }
    return true;
}

fn live(pid: i64) -> bool {
    if pid <= 0 || pid > 4294967295 { return false; }
    let handle = OpenProcess(0x00100000, 0, pid as! u32);
    if handle == 0 { return true; }
    defer CloseHandle(handle);
    return WaitForSingleObject(handle, 0) != 0;
}

fn working_dirs(out: u8[>..]&) -> bool {
    if !cwd(out) { return false; }
    out.push(0);
    return true;
}

// The native Windows report uses logical lengths and omits volume totals.
fn storage(path: const u8[:]) -> i64, u64, i64, i32 {
    let info, ok = os::lstat(path);
    if !ok { return -1, 0, 0, 0; }
    return info.size, 0, info.mtime, info.kind;
}

fn capacity(path: const u8[:]) -> i64, i64 {
    return -1, -1;
}
