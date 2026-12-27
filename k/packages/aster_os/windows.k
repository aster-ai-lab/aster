namespace filelock;
import std;
import os;
import ffi;
import text.unicode;
import .duplex_windows;

// CreateFileW opens the reparse point itself and never follows the last
// component. Closing the file handle releases the full-range LockFileEx.
struct Overlapped { data: u64[4] }

extern "kernel32" {
    fn CreateFileW(name: u64, access: u32, share: u32, attrs: u64, disposition: u32, flags: u32, template_file: u64) -> u64;
    fn LockFileEx(file: u64, flags: u32, reserved: u32, count_low: u32, count_high: u32, overlapped: Overlapped&) -> i32;
    fn CloseHandle(file: u64) -> i32;
    fn CreateHardLinkW(new_file: u64, old_file: u64, security: u64) -> i32;
}

fn publish_once(old: const u8[:], target: const u8[:]) -> bool {
    if contains(old, 0) || contains(target, 0) || old.len == 0 || target.len == 0 ||
        !unicode::valid_utf8(old) || !unicode::valid_utf8(target) { return false; }
    let from = duplex::wide(old);
    let to = duplex::wide(target);
    return CreateHardLinkW(ffi::slice_ptr(to), ffi::slice_ptr(from), 0) != 0;
}

fn acquire(path: const u8[:], exclusive: bool) -> u64 {
    if path.len == 0 || contains(path, 0) || !unicode::valid_utf8(path) || stat_kind(path, false) != 1 { return 0; }
    let path_bytes = duplex::wide(path);
    let handle = CreateFileW(ffi::slice_ptr(path_bytes), 0x80000000, 7, 0, 3, 0x00200000, 0);
    if handle == 0 || handle == 18446744073709551615 { return 0; }
    var state = Overlapped { data: [0; 4] };
    if LockFileEx(handle, if exclusive { 3 } else { 1 }, 0, 0xffffffff, 0xffffffff, state) == 0 ||
        stat_kind(path, false) != 1 {
        CloseHandle(handle);
        return 0;
    }
    return handle;
}

fn release(handle: u64) {
    if handle != 0 { CloseHandle(handle); }
}

struct DirectoryMetadata { words: u32[13] }

extern "kernel32" {
    fn GetFileInformationByHandle(file: u64, info: DirectoryMetadata&) -> i32;
}

fn pin_directory(path: const u8[:]) -> u64 {
    if path.len == 0 || contains(path, 0) || !unicode::valid_utf8(path) || stat_kind(path, false) != 2 { return 0; }
    let wide = duplex::wide(path);
    // OPEN_REPARSE_POINT | BACKUP_SEMANTICS
    let handle = CreateFileW(ffi::slice_ptr(wide), 0x80, 7, 0, 3, 0x02200000, 0);
    if handle == 0 || handle == 18446744073709551615 { return 0; }
    var info = DirectoryMetadata { words: [0; 13] };
    if GetFileInformationByHandle(handle, info) == 0 || (info.words[0] & 0x410) != 0x10 {
        CloseHandle(handle);
        return 0;
    }
    return handle;
}

fn matches_directory(pinned: u64, path: const u8[:]) -> bool {
    if pinned == 0 { return false; }
    let current = pin_directory(path);
    if current == 0 { return false; }
    defer release(current);
    var a = DirectoryMetadata { words: [0; 13] };
    var b = DirectoryMetadata { words: [0; 13] };
    return GetFileInformationByHandle(pinned, a) != 0 && GetFileInformationByHandle(current, b) != 0 &&
        a.words[7] == b.words[7] && a.words[11] == b.words[11] && a.words[12] == b.words[12];
}

struct BasicInformation { words: u64[5] }

extern "kernel32" {
    fn GetFileInformationByHandleEx(file: u64, class_id: i32, info: BasicInformation&, length: u32) -> i32;
}

fn node_stamp(path: const u8[:], expected: i64, modified: i64, values: u64[6]&) -> bool {
    if path.len == 0 || contains(path, 0) || expected < 0 || !unicode::valid_utf8(path) { return false; }
    let wide = duplex::wide(path);
    let h = CreateFileW(ffi::slice_ptr(wide), 0x80, 7, 0, 3, 0x00200000, 0);
    if h == 0 || h == 18446744073709551615 { return false; }
    defer CloseHandle(h);
    var id = DirectoryMetadata { words: [0; 13] };
    var basic = BasicInformation { words: [0; 5] };
    if GetFileInformationByHandle(h, id) == 0 || GetFileInformationByHandleEx(h, 0, basic, 40) == 0 ||
       (id.words[0] & 0x410) != 0 || basic.words[2] < 116444736000000000 || basic.words[3] == 0 { return false; }
    let size = (id.words[8] as u64 << 32) | id.words[9];
    if size != (expected as! u64) || (basic.words[2] - 116444736000000000) / 10000000 != (modified as! u64) { return false; }
    values[0] = id.words[7];
    values[1] = (id.words[11] as u64 << 32) | id.words[12];
    values[2] = basic.words[2];
    values[3] = basic.words[3];
    values[4] = basic.words[0];
    values[5] = basic.words[4] & 0xffffffff;
    return values[1] != 0;
}

fn mtime_nanos(stamp: const u64[6]&) -> u64 {
    return (stamp[2] % 10000000) * 100;
}

// Use the bounded reopen path so a cached reader cannot obstruct replacement.
fn pin_source(path: const u8[:]) -> u64 { return 0; }
fn close_source(pin: u64) {}
fn source_matches(pin: u64, path: const u8[:], expected: const u8[:]) -> bool { return false; }
