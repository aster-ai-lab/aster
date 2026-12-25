// K 0.9.2's line-oriented directory API cannot represent an embedded LF.
// Preserve the actual entry bytes before the next call to readdir.
namespace dirscan;
import std;
import os;
import ffi;

struct Entry { name: u8[..1024] = "", kind: i32 }

extern fn begin_read(name: const u8&) -> u64 = "opendir";
extern fn next_entry(handle: u64) -> u64 = "readdir";
extern fn end_read(handle: u64) -> i32 = "closedir";

fn read(path: const u8[:], out: Entry[>..]&) -> bool {
    if path.len == 0 || contains(path, 0) || stat_kind(path, false) != 2 { return false; }
    let name = str(path, "\0");
    let handle = begin_read(name[0]);
    if handle == 0 { return false; }
    defer end_read(handle);
    var host: u8[>..] = [];
    var arch: u8[>..] = [];
    if !host_os(host) || !host_arch(arch) { return false; }
    let mac = host[..] == "darwin";
    // Intel Darwin exports the pre-INODE64 layout at the unsuffixed symbol.
    let legacy = mac && arch[..] == "amd64";
    let count_at: u64 = if legacy { 4 } else { 16 };
    let type_at: u64 = if legacy { 6 } else if mac { 20 } else { 18 };
    let name_at: u64 = if legacy { 8 } else { type_at + 1 };
    let err = volume::errno_ptr();
    if err == 0 { return false; }
    var bytes: u8[>..] = [];
    loop {
        ffi::store_i32(err, 0);
        let ptr = next_entry(handle);
        if ptr == 0 { return ffi::load_i32(err) == 0; }
        let size = ffi::load_u8(ptr + count_at) + (ffi::load_u8(ptr + count_at + 1) as u64) * 256;
        if size <= name_at || size > 8192 { return false; }
        let code = ffi::load_u8(ptr + type_at);
        bytes.clear();
        if !ffi::bytes(ptr + name_at, (size - name_at) as! i64, bytes) { return false; }
        let label, _, found = split_once(bytes[..], 0);
        if !found || label.len == 0 || contains(label, '/') { return false; }
        if label == "." || label == ".." { continue; }
        var kind: i32 = if code == 4 { 2 } else if code == 8 { 1 } else if code == 10 { 3 } else { 4 };
        if code == 0 { kind = stat_kind(str(path, "/", label), false); }
        var item = Entry { kind: kind, .. };
        if label.len > item.name.cap { return false; }
        item.name.append(label);
        out.push(item);
    }
}
