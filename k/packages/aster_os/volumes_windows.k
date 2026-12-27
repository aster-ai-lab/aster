namespace volume;
import std;
import os;
import ffi;
import .duplex_windows;
import binary;
import .active_paths;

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

extern "kernel32" {
    fn QueryFullProcessImageNameW(handle: u64, flags: u32, text: u16&, len: u32&) -> i32;
}

fn signal_target(pid: i64, image: u8[>..]&) -> bool {
    if pid <= 0 || pid > 4294967295 { return false; }
    let handle = OpenProcess(0x1000, 0, pid as! u32);
    if handle == 0 { return false; }
    defer CloseHandle(handle);
    var path: u16[1024] = [0; 1024];
    var length: u32 = 1024;
    if QueryFullProcessImageNameW(handle, 0, path[0], length) == 0 { return false; }
    for i in length as i64 {
        let unit = path[i];
        if unit == 92 || unit == 47 { image.clear(); }
        else { image.push(if unit < 128 { unit as! u8 } else { 255 }); }
    }
    return image.len > 0;
}

fn signal_term(pid: i64) -> bool {
    if pid <= 0 || pid > 4294967295 { return false; }
    let handle = OpenProcess(1, 0, pid as! u32);
    if handle == 0 { return false; }
    defer CloseHandle(handle);
    return duplex::TerminateProcess(handle, 1) != 0;
}

extern "kernel32" {
    fn K32EnumProcesses(buf: u64, cap: u32, size: u32&) -> i32;
    fn LocalFree(address: u64) -> u64;
    fn lstrlenW(text: u64) -> i32;
}
extern "ntdll" {
    fn NtQueryInformationProcess(handle: u64, kind: u32, info: u64, cap: u32, size: u32&) -> i32;
    fn RtlNtStatusToDosError(code: i32) -> u32;
}
extern "shell32" {
    fn CommandLineToArgvW(text: u64, count: i32&) -> u64;
}

fn unavailable(code: u32) -> bool {
    return code == 2 || code == 3 || code == 5 || code == 87;
}

fn inspect_args(handle: u64, root: const u8[:], out: u8[>..]&) -> bool {
    var buffer: u8[>..] = [];
    buffer.resize(131072, 0);
    defer secure_zero(buffer[..]);
    let base = ffi::slice_ptr(buffer);
    var used: u32 = 0;
    // ProcessCommandLineInformation returns a UNICODE_STRING whose Buffer
    // must point inside the returned allocation on both supported 64-bit ABIs.
    let status = NtQueryInformationProcess(handle, 60, base, 131072, used);
    if status < 0 { return unavailable(RtlNtStatusToDosError(status)); }
    if used > 131072 || used < 16 { return false; }
    let size = binary::u16le(buffer, 0) as i64;
    if size == 0 { return true; }
    let text = binary::u64le(buffer, 8);
    if size % 2 != 0 || text < base || text - base > used { return false; }
    let offset = (text - base) as! i64;
    if offset + size > used { return false; }
    var line = str(buffer[offset..offset+size], "\0\0");
    defer secure_zero(line[..]);
    var count: i32 = 0;
    let argv = CommandLineToArgvW(ffi::slice_ptr(line), count);
    if argv == 0 { return false; }
    defer LocalFree(argv);
    if count < 0 || count > line.len / 2 { return false; }
    let pointers = ffi::bytes(argv, count * 8);
    if pointers.len != count * 8 { return false; }
    for i in count {
        let p = binary::u64le(pointers, i * 8);
        if p == 0 { return false; }
        let units = lstrlenW(p);
        if units < 0 || units > size / 2 { return false; }
        if units < 2 { continue; }
        var bytes = ffi::bytes(p, units * 2);
        defer secure_zero(bytes[..]);
        var arg: u8[>..] = [];
        defer secure_zero(arg[..]);
        if bytes.len != units * 2 || !duplex::decode_path(bytes, arg) { return false; }
        activepaths::collect(root, arg, out);
    }
    return true;
}

fn running_paths(root: const u8[:], out: u8[>..]&) -> bool {
    var ids: u8[>..] = [];
    ids.resize(4194304, 0);
    var size: u32 = 0;
    if K32EnumProcesses(ffi::slice_ptr(ids), 4194304, size) == 0 || size == 0 ||
       size >= 4194304 || size % 4 != 0 { return false; }
    for i in (size as i64) / 4 {
        let pid = binary::u32le(ids, i * 4);
        if pid == 0 { continue; }
        let handle = OpenProcess(0x1000, 0, pid);
        if handle == 0 {
            if !unavailable(duplex::GetLastError()) { return false; }
            continue;
        }
        defer CloseHandle(handle);
        var name: u16[32768] = [0; 32768];
        var len: u32 = 32768;
        if QueryFullProcessImageNameW(handle, 0, name[0], len) != 0 {
            if len > 32768 { return false; }
            var bytes: u8[>..] = [];
            for j in len as i64 { binary::write_u16le(bytes, name[j]); }
            var image: u8[>..] = [];
            if !duplex::decode_path(bytes, image) { return false; }
            activepaths::collect(root, image, out);
        }
        if !inspect_args(handle, root, out) { return false; }
    }
    return true;
}
