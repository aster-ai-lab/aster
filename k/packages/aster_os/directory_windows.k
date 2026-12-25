namespace dirscan;
import std;
import os;
import ffi;
import binary;
import .duplex_windows;

struct Entry { name: u8[..1024] = "", kind: i32 }
extern "kernel32" {
    fn FindFirstFileW(path: u64, result: u8&) -> u64;
    fn FindNextFileW(handle: u64, result: u8&) -> i32;
    fn FindClose(handle: u64) -> i32;
    fn GetLastError() -> u32;
    fn WideCharToMultiByte(code_page: u32, flags: u32, input: u64, length: i32, output: u8&, cap: i32, fallback: u64, used: u64) -> i32;
}

fn read(path: const u8[:], out: Entry[>..]&) -> bool {
    if path.len == 0 || contains(path, 0) || stat_kind(path, false) != 2 { return false; }
    let query = duplex::wide(str(path, "\\*"));
    // WIN32_FIND_DATAW.cFileName starts after the first 44 bytes.
    var row: u8[592] = [0; 592];
    let handle = FindFirstFileW(ffi::slice_ptr(query), row[0]);
    if handle == duplex::INVALID { return GetLastError() == 2; }
    defer FindClose(handle);
    loop {
        let attr = binary::u32le(row, 0);
        var name: u8[1040] = [0; 1040];
        let size = WideCharToMultiByte(65001, 128, ffi::slice_ptr(row[44..564]), -1, name[0], 1040, 0, 0);
        if size <= 1 || size > 1040 { return false; }
        let label = name[..size - 1];
        if contains(label, '/') || contains(label, '\\') { return false; }
        if label != "." && label != ".." {
            let kind: i32 = if (attr & 1024) != 0 { 3 } else if (attr & 16) != 0 { 2 } else { 1 };
            var item = Entry { kind: kind, .. };
            if label.len > item.name.cap { return false; }
            item.name.append(label);
            out.push(item);
        }
        if FindNextFileW(handle, row[0]) == 0 { return GetLastError() == 18; }
    }
}
