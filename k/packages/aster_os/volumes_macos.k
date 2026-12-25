// Darwin LP64. sys/mount.h (statfs64) and sys/proc_info.h
// (proc_vnodepathinfo) define the field offsets and sizes used here.
namespace volume;
import std;
import os;
import ffi;
import binary;
import .duplex_posix;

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
