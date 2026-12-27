// Darwin LP64. sys/mount.h (statfs64) and sys/proc_info.h
// (proc_vnodepathinfo) define the field offsets and sizes used here.
namespace volume;
import std;
import os;
import ffi;
import binary;
import .duplex_posix;
import .posix;
import .active_paths;

extern fn fs_info(name: const u8&, out: u8&) -> i32 = "statfs";
extern fn filesystems(out: u64, bytes: i32, flags: i32) -> i32 = "getfsstat";
extern fn processes(out: u64, bytes: i32) -> i32 = "proc_listallpids";
extern fn directory(pid: i32, flavor: i32, arg: u64, out: u8&, bytes: i32) -> i32 = "proc_pidinfo";
extern fn errno_ptr() -> u64 = "__error";

fn network(path: const u8[:]) -> bool {
    if path.len == 0 || contains(path, 0) { return false; }
    let name = str(path, "\0");
    var data: u8[2168] = [0; 2168];
    if fs_info(name[0], data[0]) != 0 { return false; }
    if (binary::u32le(data, 64) & 0x1000) == 0 { return true; }
    let kind, _, _ = split_once(data[72..88], 0);
    for remote in ["nfs", "smbfs", "cifs", "afpfs", "webdav", "macfuse", "osxfuse"] {
        if kind == remote { return true; }
    }
    return false;
}

// Never stat a possibly unresponsive network destination to test whether
// it is mounted. Pass MNT_NOWAIT and fail closed on a truncated result.
fn mounts(out: u8[>..]&) -> bool {
    let count = filesystems(0, 0, 2);
    if count <= 0 || count > 8192 { return false; }
    var data: u8[>..] = [];
    data.resize((count + 32) * 2168, 0);
    let found = filesystems(ffi::slice_ptr(data), data.len as! i32, 2);
    if found <= 0 || found >= count + 32 { return false; }
    for i in found {
        let pos = i * 2168 + 88;
        let name, _, _ = split_once(data[pos..pos + 1024], 0);
        if name.len > 0 { out.append(name); out.push(0); }
    }
    return true;
}

fn live(pid: i64) -> bool {
    if pid <= 0 || pid > 2147483647 { return false; }
    if duplex::terminate(pid as! i32, 0) == 0 { return true; }
    let status = ffi::bytes(errno_ptr(), 4);
    return status.len != 4 || binary::u32le(status, 0) != 3;
}

fn working_dirs(out: u8[>..]&) -> bool {
    var current: u8[>..] = [];
    if !cwd(current) { return false; }
    let count = processes(0, 0);
    if count < 1 || count > 1048576 { return false; }
    var data: u8[>..] = [];
    data.resize((count + 512) * 4, 0);
    let found = processes(ffi::slice_ptr(data), data.len as! i32);
    if found < 1 || found >= count + 512 { return false; }
    var own = false;
    for i in found {
        let pid = binary::u32le(data, i * 4) as! i32;
        var record: u8[2352] = [0; 2352];
        if pid <= 0 || directory(pid, 9, 0, record[0], 2352) != 2352 || binary::u32le(record, 0) == 0 { continue; }
        let name, _, _ = split_once(record[152..1176], 0);
        if name.len == 0 || name.len >= 1024 { continue; }
        if name == current[..] { own = true; }
        out.append(name);
        out.push(0);
    }
    return own;
}

// The unsuffixed libc symbols use Darwin's original inode layout on Intel,
// and the 64-bit inode layout on arm64. Sizes and offsets are from
// sys/stat.h and sys/mount.h, including the legacy statfs long fields.
fn storage(path: const u8[:]) -> i64, u64, i64, i32 {
    var arch: u8[>..] = [];
    var data = filelock::DirectoryMetadata { words: [0; 64] };
    let name = str(path, "\0");
    if !host_arch(arch) || filelock::inspect_path(name[0], data) != 0 { return -1, 0, 0, 0; }
    let legacy = arch[..] == "amd64";
    let mode = (if legacy { data.words[1] } else { data.words[0] >> 32 }) & 0xf000;
    let blocks = data.words[if legacy { 10 } else { 13 }];
    if blocks > 18014398509481983 { return -1, 0, 0, 0; }
    return (blocks as! i64) * 512, data.words[0] & 0xffffffff,
        data.words[if legacy { 5 } else { 6 }] as! i64,
        if mode == 0x4000 { 2 } else if mode == 0xa000 { 3 } else { 1 };
}

fn capacity(path: const u8[:]) -> i64, i64 {
    var arch: u8[>..] = [];
    var data: u8[2168] = [0; 2168];
    let name = str(path, "\0");
    if !host_arch(arch) || fs_info(name[0], data[0]) != 0 { return -1, -1; }
    let legacy = arch[..] == "amd64";
    let unit_size = if legacy { binary::u64le(data, 8) } else { binary::u32le(data, 0) as u64 };
    let total = binary::u64le(data, if legacy { 24 } else { 8 });
    let free = binary::u64le(data, if legacy { 40 } else { 24 });
    if unit_size == 0 || max(total, free) > 9223372036854775807 / unit_size { return -1, -1; }
    return (total * unit_size) as! i64, (free * unit_size) as! i64;
}

extern fn process_name(pid: i32, out: u8&, size: u32) -> i32 = "proc_name";

fn signal_target(pid: i64, image: u8[>..]&) -> bool {
    if !live(pid) { return false; }
    var name: u8[1024] = [0; 1024];
    let count = process_name(pid as! i32, name[0], 1024);
    if count <= 0 || count >= 1024 { return false; }
    image.append(name[..count]);
    return true;
}

fn signal_term(pid: i64) -> bool {
    return pid > 0 && pid <= 2147483647 && (duplex::terminate(pid as! i32, 15) == 0 || !live(pid));
}

extern fn executable_path(pid: i32, data: u8&, size: u32) -> i32 = "proc_pidpath";
// Pass all three MIB words together. K passes a scalar i32& via a temporary.
struct KernelQuery { words: i32[3] }
extern fn process_info(mib: const KernelQuery&, count: u32, out: u64, size: u64&, data: u64, bytes: u64) -> i32 = "sysctl";

fn running_paths(root: const u8[:], out: u8[>..]&) -> bool {
    let count = processes(0, 0);
    if count < 1 || count > 1048576 { return false; }
    var pids: u8[>..] = [];
    pids.resize((count + 512) * 4, 0);
    let found = processes(ffi::slice_ptr(pids), pids.len as! i32);
    if found < 1 || found >= count + 512 { return false; }
    var bytes: u8[>..] = [];
    bytes.resize(activepaths::MAX_ARGS, 0);
    defer secure_zero(bytes[..]);
    for i in found {
        let pid = binary::u32le(pids, i * 4) as! i32;
        if pid <= 0 { continue; }
        var path: u8[4096] = [0; 4096];
        let n = executable_path(pid, path[0], 4096);
        if n > 0 && n <= path.len {
            let image, _, _ = split_once(path[..n], 0);
            activepaths::collect(root, image, out);
        }
        // KERN_PROCARGS2 returns argc, the executable, padding, argv and env.
        let mib = KernelQuery { words: [1, 49, pid] };
        // Darwin rejects a capacity above kern.argmax with EINVAL, even for
        // a short argv. Ask for this process's exact length before reading.
        var size: u64 = 0;
        var result = process_info(mib, 3, 0, size, 0, 0);
        if result == 0 && size > 0 {
            if size > bytes.len as! u64 { return false; }
            result = process_info(mib, 3, ffi::slice_ptr(bytes), size, 0, 0);
        }
        if result != 0 {
            let raw = ffi::bytes(errno_ptr(), 4);
            if raw.len != 4 { return false; }
            let code = binary::u32le(raw, 0);
            if code == 1 || code == 2 || code == 3 || code == 5 || code == 13 || code == 22 { continue; }
            return false;
        }
        if size == 0 { continue; }
        if size < 4 || size > bytes.len as! u64 { return false; }
        let used = size as! i64;
        let argc = binary::u32le(bytes, 0) as i64;
        if argc > 2147483647 { return false; }
        var first = 4;
        while first < used && bytes[first] != 0 { first++; }
        while first < used && bytes[first] == 0 { first++; }
        activepaths::unix_argv(root, bytes[first..used], argc, out);
        secure_zero(bytes[..used]);
    }
    return true;
}
