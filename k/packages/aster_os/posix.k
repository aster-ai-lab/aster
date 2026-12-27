namespace filelock;
import std;
import os;

// Calls use only the two fixed arguments of open. No O_CREAT or O_TMPFILE.
extern fn fd_open(name: const u8&, flags: i32) -> i32 = "open";
extern fn fd_close(file: i32) -> i32 = "close";
extern fn flock(file: i32, flags: i32) -> i32 = "flock";
extern fn link_file(old: const u8&, target: const u8&) -> i32 = "link";

fn publish_once(old: const u8[:], target: const u8[:]) -> bool {
    if contains(old, 0) || contains(target, 0) || old.len == 0 || target.len == 0 { return false; }
    let from = str(old, "\0");
    let to = str(target, "\0");
    return link_file(from[0], to[0]) == 0;
}

// O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, plus O_DIRECTORY
// for pinned directories. Linux arm64 inherits the ARM file flag layout.
fn readonly_flags(directory: bool) -> i32 {
    var host: u8[>..] = [];
    var arch: u8[>..] = [];
    if !host_os(host) || !host_arch(arch) { return -1; }
    if host[..] == "darwin" { return if directory { 0x01100104 } else { 0x01000104 }; }
    if host[..] != "linux" { return -1; }
    if arch[..] == "arm64" { return if directory { 0x8c800 } else { 0x88800 }; }
    if arch[..] == "amd64" { return if directory { 0xb0800 } else { 0xa0800 }; }
    return -1;
}

// The same advisory lock used by Rust File::try_lock and fs2 on Unix.
// Nonblocking so a publication never stalls the ACP dispatcher.
fn acquire(path: const u8[:], exclusive: bool) -> u64 {
    if path.len == 0 || contains(path, 0) || stat_kind(path, false) != 1 { return 0; }
    let flags = readonly_flags(false);
    if flags < 0 { return 0; }
    let name = str(path, "\x00");
    let fd = fd_open(name[0], flags);
    if fd < 0 { return 0; }
    if flock(fd, if exclusive { 6 } else { 5 }) != 0 || stat_kind(path, false) != 1 {
        fd_close(fd);
        return 0;
    }
    return (fd as! u64) + 1;
}

fn release(handle: u64) {
    if handle == 0 { return; }
    let fd = (handle - 1) as! i32;
    // A concurrently forked process shares this open file description
    // until exec. Closing just our copy can leave writer.lock held.
    flock(fd, 8); // LOCK_UN
    fd_close(fd);
}

// Keep the actual launch directory open. A path can be rebound while
// approval is pending, even when its canonical spelling does not change.
// On the supported 64-bit Darwin and Linux ABIs the first 16 bytes contain
// device and inode. Darwin packs mode and link count into the upper half of
// the first word, so only the lower 32 bits of that word denote its device.
struct DirectoryMetadata { words: u64[64] }
extern fn inspect_fd(file: i32, buffer: DirectoryMetadata&) -> i32 = "fstat";

fn pin_directory(path: const u8[:]) -> u64 {
    if path.len == 0 || contains(path, 0) || stat_kind(path, false) != 2 { return 0; }
    let flags = readonly_flags(true);
    if flags < 0 { return 0; }
    let name = str(path, "\x00");
    let fd = fd_open(name[0], flags);
    if fd < 0 { return 0; }
    return (fd as! u64) + 1;
}

fn matches_directory(pinned: u64, path: const u8[:]) -> bool {
    if pinned == 0 { return false; }
    let current = pin_directory(path);
    if current == 0 { return false; }
    defer release(current);
    var a = DirectoryMetadata { words: [0; 64] };
    var b = DirectoryMetadata { words: [0; 64] };
    var host: u8[>..] = [];
    if !host_os(host) || inspect_fd((pinned - 1) as! i32, a) != 0 || inspect_fd((current - 1) as! i32, b) != 0 { return false; }
    if a.words[1] != b.words[1] { return false; }
    if host[..] == "darwin" { return (a.words[0] & 0xffffffff) == (b.words[0] & 0xffffffff); }
    return a.words[0] == b.words[0];
}

// Node identity as used by the original stat-only walk on large workspaces.
// The supported little-endian 64-bit ABIs place the six word-sized fields
// at these offsets. Validate size and mtime against the K runtime view. If
// a target has another layout the caller falls back to hashing the bytes.
extern fn inspect_path(name: const u8&, buffer: DirectoryMetadata&) -> i32 = "lstat";

fn node_stamp(path: const u8[:], expected: i64, modified: i64, values: u64[6]&) -> bool {
    if path.len == 0 || path.len > 4095 || contains(path, 0) || expected < 0 { return false; }
    var host: u8[>..] = [];
    if !host_os(host) || (host[..] != "darwin" && host[..] != "linux") { return false; }
    let name = str(path, "\x00");
    var meta = DirectoryMetadata { words: [0; 64] };
    if inspect_path(name[0], meta) != 0 { return false; }
    let darwin = host[..] == "darwin";
    let time_at = if darwin { 6 } else { 11 };
    let size_at = if darwin { 12 } else { 6 };
    if meta.words[size_at] != (expected as! u64) || meta.words[time_at] != (modified as! u64) ||
        meta.words[time_at+1] >= 1000000000 || meta.words[time_at+3] >= 1000000000 || meta.words[1] == 0 { return false; }
    values[0] = if darwin { meta.words[0] & 0xffffffff } else { meta.words[0] };
    values[1] = meta.words[1];
    for i in 4 { values[i+2] = meta.words[time_at+i]; }
    return true;
}

fn mtime_nanos(stamp: const u64[6]&) -> u64 {
    return stamp[3];
}

// Immutable-view handles never own an advisory lock. The caller holds
// the collection lock and still compares every byte on every lookup.
extern fn source_read(file: i32, dst: u8&, size: i64, offset: i64) -> i64 = "pread";
extern fn can_read(name: const u8&, mode: i32) -> i32 = "access";

fn pin_source(path: const u8[:]) -> u64 {
    if path.len == 0 || contains(path, 0) || stat_kind(path, false) != 1 { return 0; }
    let flags = readonly_flags(false);
    if flags < 0 { return 0; }
    let name = str(path, "\0");
    let fd = fd_open(name[0], flags);
    if fd < 0 { return 0; }
    return (fd as! u64) + 1;
}

fn close_source(pin: u64) {
    if pin != 0 { fd_close((pin - 1) as! i32); }
}

fn source_matches(pin: u64, path: const u8[:], expected: const u8[:]) -> bool {
    if pin == 0 || path.len == 0 || contains(path, 0) { return false; }
    let fd = (pin - 1) as! i32;
    let name = str(path, "\0");
    var a = DirectoryMetadata { words: [0; 64] };
    var b = DirectoryMetadata { words: [0; 64] };
    if inspect_path(name[0], a) != 0 || inspect_fd(fd, b) != 0 ||
        a.words[0] != b.words[0] || a.words[1] != b.words[1] ||
        can_read(name[0], 4) != 0 { return false; }
    var chunk: u8[32768] = [0; 32768];
    var offset = 0;
    loop {
        let n = source_read(fd, chunk[0], min(chunk.len, expected.len - offset + 1), offset);
        if n == 0 { return offset == expected.len; }
        if n < 0 || n > expected.len - offset || chunk[..n] != expected[offset..offset+n] { return false; }
        offset += n;
    }
}
