// One POSIX stream socket on the parent side, duped to 0 and 1 in the child.
// The caller supplies a complete argv and a positive environment list.
// Both lists and the pointed-to K storage stay pinned until spawn returns.
namespace duplex;
import std;
import os;
import ffi;

struct Endpoint {
    fd: i32 = -1,
    pid: i32 = -1,
    darwin: bool = false,
}

struct DescriptorPair { parent: i32 = -1, child: i32 = -1 }
struct WaitFd { fd: i32, events: i16, ready: i16 = 0 }

extern fn pair(domain: i32, kind: i32, protocol: i32, descriptors: DescriptorPair&) -> i32 = "socketpair";
extern fn wait_ready(p: WaitFd&, count: i32, timeout: i32) -> i32 = "poll";
extern fn send_data(fd: i32, p: const u8&, n: i64, flags: i32) -> i64 = "send";
extern fn receive_data(fd: i32, p: u8&, n: i64, flags: i32) -> i64 = "recv";
extern fn shutdown(fd: i32, how: i32) -> i32 = "shutdown";
extern fn actions_init(actions: u64) -> i32 = "posix_spawn_file_actions_init";
extern fn actions_destroy(actions: u64) -> i32 = "posix_spawn_file_actions_destroy";
extern fn map_fd(actions: u64, old: i32, destination: i32) -> i32 = "posix_spawn_file_actions_adddup2";
extern fn drop_fd(actions: u64, fd: i32) -> i32 = "posix_spawn_file_actions_addclose";
extern fn working_dir(actions: u64, path: const u8&) -> i32 = "posix_spawn_file_actions_addchdir_np";
extern fn attrs_init(attrs: u64) -> i32 = "posix_spawnattr_init";
extern fn attrs_destroy(attrs: u64) -> i32 = "posix_spawnattr_destroy";
extern fn set_flags(attrs: u64, flags: i16) -> i32 = "posix_spawnattr_setflags";
extern fn set_group(attrs: u64, id: i32) -> i32 = "posix_spawnattr_setpgroup";
extern fn run_child(pid: i32&, path: const u8&, actions: u64, attrs: u64, argv: u64, envp: u64) -> i32 = "posix_spawnp";
extern fn terminate(pid: i32, signal: i32) -> i32 = "kill";
extern fn reap(pid: i32, status: i32&, options: i32) -> i32 = "waitpid";

fn pointers(raw: const u8[:], ptrs: u64[>..]&) -> bool {
    if raw.len < 2 || raw[raw.len - 1] != 0 || raw[raw.len - 2] != 0 { return false; }
    var pos = 0;
    for byte, i in raw {
        if byte == 0 {
            if i == pos {
                if i + 1 != raw.len { return false; }
                break;
            }
            ptrs.push(ffi::slice_ptr(raw[pos..i + 1]));
            pos = i + 1;
        }
    }
    ptrs.push(0);
    return ptrs.len >= 2;
}

fn create(endpoint: Endpoint&, argv: const u8[:], directory: const u8[:], envp: const u8[:]) -> bool {
    var arguments: u64[>..] = [];
    var environment: u64[>..] = [];
    if !pointers(argv, arguments) || !pointers(envp, environment) || contains(directory, 0) || directory.len == 0 { return false; }
    var host: u8[>..] = [];
    if !host_os(host) { return false; }
    let darwin = host[..] == "darwin";
    // System headers define the opaque attr/action storage. Use aligned
    // oversized buffers for the supported 64-bit Darwin, GNU and musl ABIs.
    let base = ffi::alloc(2048 + (arguments.len + environment.len) * 8);
    if base == 0 { return false; }
    defer ffi::free(base);
    let acts = base;
    let attrs = base + 1024;
    let av = base + 2048;
    let ev = av + (arguments.len as! u64) * 8;
    for ptr, i in arguments { ffi::store_u64(av + (i as! u64) * 8, ptr); }
    for ptr, i in environment { ffi::store_u64(ev + (i as! u64) * 8, ptr); }
    if actions_init(acts) != 0 { return false; }
    defer actions_destroy(acts);
    if attrs_init(attrs) != 0 { return false; }
    defer attrs_destroy(attrs);
    var fds = DescriptorPair { .. };
    if pair(1, if darwin { 1 } else { 0x80001 }, 0, fds) != 0 { return false; }
    defer filelock::fd_close(fds.child);
    defer { if endpoint.fd < 0 { filelock::fd_close(fds.parent); } }
    let dev = "/dev/null\0";
    let quiet = filelock::fd_open(dev[0], if darwin { 0x1000001 } else { 0x80001 });
    if quiet < 0 { return false; }
    defer filelock::fd_close(quiet);
    let cwd = str(directory, "\0");
    if min(fds.parent, fds.child) < 3 || quiet < 3 || map_fd(acts, fds.child, 0) != 0 || map_fd(acts, fds.child, 1) != 0 ||
       map_fd(acts, quiet, 2) != 0 || drop_fd(acts, fds.parent) != 0 || drop_fd(acts, fds.child) != 0 ||
       drop_fd(acts, quiet) != 0 || working_dir(acts, cwd[0]) != 0 || set_group(attrs, 0) != 0 ||
       set_flags(attrs, if darwin { 0x4002 } else { 2 }) != 0 { return false; }
    var pid: i32 = -1;
    if run_child(pid, argv[0], acts, attrs, av, ev) != 0 || pid <= 0 { return false; }
    endpoint = Endpoint { fd: fds.parent, pid: pid, darwin: darwin };
    return true;
}

extern fn socket_fd(domain: i32, kind: i32, protocol: i32) -> i32 = "socket";
extern fn connect_fd(fd: i32, address: const u8&, size: u32) -> i32 = "connect";

// sockaddr_un starts with sun_len + sun_family on Darwin and sa_family_t on Linux.
fn connect_local(endpoint: Endpoint&, path: const u8[:]) -> bool {
    var platform: u8[>..] = [];
    if !host_os(platform) || path.len == 0 || contains(path, 0) { return false; }
    let darwin = platform[..] == "darwin";
    if path.len > (if darwin { 103 } else { 107 }) { return false; }
    var address: u8[110] = [0; 110];
    let size = path.len + 3;
    if darwin { address[0] = size as! u8; address[1] = 1; } else { address[0] = 1; }
    for i in path.len { address[2+i] = path[i]; }
    let fd = socket_fd(1, if darwin { 1 } else { 0x80801 }, 0);
    if fd < 0 { return false; }
    if connect_fd(fd, address[0], size as! u32) != 0 { filelock::fd_close(fd); return false; }
    endpoint.fd = fd;
    endpoint.darwin = darwin;
    return true;
}

extern fn get_peer(fd: i32, level: i32, option: i32, info: i32&, length: u32&) -> i32 = "getsockopt";

fn peer_pid(endpoint: const Endpoint&) -> i64 {
    var info: i32[3] = [0; 3];
    var length: u32 = if endpoint.darwin { 4 } else { 12 };
    let status = get_peer(endpoint.fd, if endpoint.darwin { 0 } else { 1 },
        if endpoint.darwin { 2 } else { 17 }, info[0], length);
    return if status == 0 && length >= 4 { info[0] } else { -1 };
}

fn ready(endpoint: const Endpoint&, write: bool, timeout: i32) -> i32 {
    var p = WaitFd { fd: endpoint.fd, events: if write { 4 } else { 1 }, .. };
    let count = wait_ready(p, 1, timeout);
    if count <= 0 { return count; }
    if p.ready & p.events != 0 { return 1; }
    return -1;
}

fn push(endpoint: const Endpoint&, data: const u8[:], timeout: i32) -> i64 {
    if data.len == 0 { return 0; }
    let state = ready(endpoint, true, timeout);
    if state <= 0 { return state; }
    return send_data(endpoint.fd, data[0], min(8192, data.len), if endpoint.darwin { 0x80080 } else { 0x4040 });
}

fn pull(endpoint: const Endpoint&, out: u8[>..]&, timeout: i32) -> i64 {
    let state = ready(endpoint, false, timeout);
    if state <= 0 { return state; }
    var buffer: u8[16384] = [0; 16384];
    let count = receive_data(endpoint.fd, buffer[0], buffer.len, if endpoint.darwin { 0x80 } else { 0x40 });
    if count <= 0 { return -1; }
    out.append(buffer[..count]);
    return count;
}

fn close(endpoint: Endpoint&) {
    if endpoint.fd < 0 { return; }
    shutdown(endpoint.fd, 1);
    filelock::fd_close(endpoint.fd);
    endpoint.fd = -1;
    if endpoint.pid < 0 { return; }
    var status: i32 = 0;
    for _ in 10 {
        if reap(endpoint.pid, status, 1) == endpoint.pid { endpoint.pid = -1; return; }
        sleep_ms(3);
    }
    terminate(-endpoint.pid, 9);
    reap(endpoint.pid, status, 0);
    endpoint.pid = -1;
}

// A pipe read returns the available prefix without waiting for the buffer
// to fill. A cancelled system call with no transferred bytes can be retried.
extern fn read_descriptor(fd: i32, dst: u8&, size: i64) -> i64 = "read";

fn stdin_chunk(dst: u8[:]) -> i64 {
    if dst.len == 0 { return -1; }
    let err = volume::errno_ptr();
    loop {
        let got = read_descriptor(0, dst[0], dst.len);
        if got >= 0 || err == 0 || ffi::load_i32(err) != 4 { return got; }
    }
}

extern fn write_descriptor(fd: i32, bytes: const u8&, size: i64) -> i64 = "write";
extern fn signals_empty(mask: u64&) -> i32 = "sigemptyset";
extern fn signals_add(mask: u64&, number: i32) -> i32 = "sigaddset";
extern fn signals_set(how: i32, mask: const u64&, old: u64&) -> i32 = "pthread_sigmask";

// Only noninteractive commands use this, after spawning the ACP child.
// Mask SIGPIPE in the writer so EPIPE can cancel the turn and reap the child.
fn prepare_output() -> bool {
    install_cancel_handlers();
    var system: u8[>..] = [];
    var mask: u64[16] = [0; 16];
    var previous: u64[16] = [0; 16];
    return host_os(system) && signals_empty(mask[0]) == 0 && signals_add(mask[0], 13) == 0 &&
        signals_set(if system[..] == "darwin" { 1 } else { 0 }, mask[0], previous[0]) == 0;
}

// A closed downstream reader (-1) ends a turn successfully. Poll between
// writes of at most POSIX's minimum PIPE_BUF to keep SIGINT observable even
// when the reader is open and has stopped draining its pipe.
fn write_stream(bytes: const u8[:]) -> i32 {
    let err = volume::errno_ptr();
    var pos = 0;
    while pos < bytes.len {
        if is_cancelled() { return 130; }
        var item = WaitFd { fd: 1, events: 4, .. };
        let ready = wait_ready(item, 1, 40);
        if ready == 0 { continue; }
        if ready > 0 {
            let n = write_descriptor(1, bytes[pos], min(512, bytes.len - pos));
            if n > 0 { pos += n; continue; }
            if n == 0 { return 1; }
        }
        if err == 0 { return 1; }
        let code = ffi::load_i32(err);
        if code == 32 { return -1; }
        if code != 4 && code != 11 && code != 35 { return 1; }
    }
    return 0;
}

extern fn exec_image(filename: const u8&, argv: u64) -> i32 = "execv";

fn executable_file(path: const u8[:]) -> bool {
    if path.len == 0 || contains(path, 0) || !file_exists(path) { return false; }
    let name = str(path, "\0");
    return filelock::can_read(name[0], 1) == 0;
}

// exec keeps the foreground process, descriptors and native argv byte strings.
// The argument count distinguishes empty arguments from the trailing sentinel.
fn inherit(argv: const u8[:], count: i64) -> i32 {
    if count <= 0 || argv.len < count + 2 || argv[0] == 0 || !ends_with(argv, "\0\0") { return -1; }
    let base = ffi::alloc((count + 1) * 8);
    if base == 0 { return -1; }
    defer ffi::free(base);
    var offset = 0;
    var n = 0;
    for byte, i in argv {
        if byte != 0 || i + 1 == argv.len { continue; }
        if n == count { return -1; }
        ffi::store_u64(base + (n as! u64) * 8, ffi::slice_ptr(argv[offset..i+1]));
        offset = i + 1;
        n++;
    }
    if n != count { return -1; }
    ffi::store_u64(base + (n as! u64) * 8, 0);
    return exec_image(argv[0], base);
}

fn path_bytes(name: const u8[:]) -> u8[>..] { return str(name); }

fn decode_path(bytes: const u8[:], name: u8[>..]&) -> bool {
    name.append(bytes);
    return true;
}
