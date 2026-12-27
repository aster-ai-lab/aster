// Windows x64 / ARM64. Only the three child stream handles are inherited.
// Start suspended to attach the process to a kill-on-close job before it runs.
namespace duplex;
import std;
import os;
import ffi;
import uuid;
import .winargv;
import .leader_pipe;
import text.unicode;

const INVALID = 18446744073709551615;
struct Endpoint {
    input: u64 = 0,
    output: u64 = 0,
    errors: u64 = 0,
    process: u64 = 0,
    group: u64 = 0,
}

struct Child { process: u64, thread: u64, pid: u32, tid: u32 }

extern "kernel32" {
    fn GetStdHandle(name: i32) -> u64;
    fn GetCurrentProcess() -> u64;
    fn GetExitCodeProcess(process: u64, code: u32&) -> i32;
    fn DuplicateHandle(source: u64, original: u64, target: u64, duplicate: u64&, access: u32, inherit: i32, flags: u32) -> i32;
    fn GetSystemDirectoryW(buffer: u8&, count: u32) -> u32;
    fn CreateNamedPipeW(name: u64, open_mode: u32, mode: u32, instances: u32, out_max: u32, in_max: u32, timeout: u32, attrs: u64) -> u64;
    fn CreateProcessW(app: u64, command: u64, process_attrs: u64, thread_attrs: u64, inherit: i32, flags: u32, envp: u64, cwd: u64, startup: u64, child: Child&) -> i32;
    fn CreateJobObjectW(attrs: u64, name: u64) -> u64;
    fn SetInformationJobObject(group: u64, kind: i32, data: u64, n: u32) -> i32;
    fn AssignProcessToJobObject(group: u64, process: u64) -> i32;
    fn InitializeProcThreadAttributeList(handle: u64, count: u32, flags: u32, size: u64&) -> i32;
    fn UpdateProcThreadAttribute(handle: u64, flags: u32, attribute: u64, value: u64, size: u64, previous: u64, written: u64) -> i32;
    fn DeleteProcThreadAttributeList(handle: u64);
    fn TerminateProcess(process: u64, code: u32) -> i32;
    fn WaitForSingleObject(handle: u64, timeout: u32) -> u32;
    fn ResumeThread(thread: u64) -> u32;
    fn ReadFile(handle: u64, bytes: u8&, count: u32, read: u32&, overlapped: u64) -> i32;
    fn WriteFile(handle: u64, bytes: const u8&, count: u32, wrote: u32&, overlapped: u64) -> i32;
    fn PeekNamedPipe(handle: u64, buf: u64, count: u32, read: u64, available: u32&, left: u64) -> i32;
    fn GetLastError() -> u32;
}

fn unit(out: u8[>..]&, word: i64) {
    out.push((word & 255) as! u8);
    out.push(((word >> 8) & 255) as! u8);
}

fn wide(text: const u8[:]) -> u8[>..] {
    var bytes: u8[>..] = [];
    each_utf8(text) { c =>
        if c < 65536 { unit(bytes, c); }
        else {
            let x = c - 65536;
            unit(bytes, 0xd800 + (x >> 10));
            unit(bytes, 0xdc00 + (x & 1023));
        }
    }
    unit(bytes, 0);
    return bytes;
}

// Pin the shell to the OS installation. No CWD or PATH lookup.
fn shell_path() -> u8[>..] {
    var bytes: u8[2048] = [0; 2048];
    let n = GetSystemDirectoryW(bytes[0], 1024);
    if n == 0 || n >= 1024 { return str(""); }
    var path: u8[>..] = [];
    path.append(bytes[..(n as i64) * 2]);
    path.append(wide("\\cmd.exe")[..]);
    return path;
}

fn pipe(to_child: bool, attrs: u64, parent: u64&, child: u64&) -> bool {
    var name = str("\\\\.\\pipe\\aster-");
    uuid::format(uuid::v4(), name);
    let path = wide(name);
    let server = CreateNamedPipeW(ffi::slice_ptr(path), if to_child { 0x80002 } else { 0x80001 },
        9, 1, 65536, 65536, 0, 0);
    if server == INVALID { return false; }
    let client = filelock::CreateFileW(ffi::slice_ptr(path), if to_child { 0x80000000 } else { 0x40000000 }, 0, attrs, 3, 0, 0);
    if client == INVALID { filelock::CloseHandle(server); return false; }
    parent = server;
    child = client;
    return true;
}

fn create(endpoint: Endpoint&, argv: const u8[:], directory: const u8[:], envp: const u8[:], capture: bool = false) -> bool {
    if argv.len < 3 || !unicode::valid_utf8(argv) || !unicode::valid_utf8(envp) || !unicode::valid_utf8(directory) { return false; }
    if contains(directory, 0) || directory.len == 0 || !ends_with(envp, "\0\0") { return false; }
    let shell = capture && starts_with(argv, winargv::SHELL);
    let application = if shell { shell_path() } else { str("") };
    if shell && application.len == 0 { return false; }
    let command = wide(winargv::line(argv, shell));
    let env = wide(envp);
    let work = wide(directory);
    if command.len < 6 || command.len > 65534 || env.len > 65534 { return false; }
    // SECURITY_ATTRIBUTES + three handles + STARTUPINFOEXW + job limits.
    let mem = ffi::alloc(304);
    if mem == 0 { return false; }
    defer ffi::free(mem);
    let empty: u8[304] = [0; 304];
    if !ffi::write_bytes(mem, empty[..]) { return false; }
    ffi::store_u32(mem, 24);
    ffi::store_u32(mem + 16, 1);
    var stdin: u64 = 0;
    var stdout: u64 = 0;
    if !pipe(true, mem, endpoint.input, stdin) { return false; }
    defer filelock::CloseHandle(stdin);
    defer { if endpoint.process == 0 { close(endpoint); } }
    if !pipe(false, mem, endpoint.output, stdout) { return false; }
    defer filelock::CloseHandle(stdout);
    let sink = wide("NUL");
    var stderr: u64 = 0;
    if capture {
        if !pipe(false, mem, endpoint.errors, stderr) { return false; }
    } else {
        stderr = filelock::CreateFileW(ffi::slice_ptr(sink), 0x40000000, 3, mem, 3, 0, 0);
        if stderr == INVALID { return false; }
    }
    defer filelock::CloseHandle(stderr);
    let app: u64 = if shell { ffi::slice_ptr(application) } else { 0 };
    return launch(endpoint, mem, stdin, stdout, stderr, app, ffi::slice_ptr(command),
        0x08080404, ffi::slice_ptr(env), ffi::slice_ptr(work));
}

fn launch(endpoint: Endpoint&, mem: u64, stdin: u64, stdout: u64, stderr: u64, app: u64,
          command: u64, flags: u32, environment: u64, directory: u64) -> bool {
    var needed: u64 = 0;
    InitializeProcThreadAttributeList(0, 1, 0, needed);
    if needed == 0 || needed > 65536 { return false; }
    let attrs = ffi::alloc(needed as i64);
    if attrs == 0 { return false; }
    defer ffi::free(attrs);
    if InitializeProcThreadAttributeList(attrs, 1, 0, needed) == 0 { return false; }
    defer DeleteProcThreadAttributeList(attrs);
    let handles = mem + 24;
    ffi::store_u64(handles, stdin);
    ffi::store_u64(handles + 8, stdout);
    ffi::store_u64(handles + 16, stderr);
    if UpdateProcThreadAttribute(attrs, 0, 0x20002, handles, 24, 0, 0) == 0 { return false; }
    let info = mem + 48;
    ffi::store_u32(info, 112);
    ffi::store_u32(info + 60, 0x100);
    ffi::store_u64(info + 80, stdin);
    ffi::store_u64(info + 88, stdout);
    ffi::store_u64(info + 96, stderr);
    ffi::store_u64(info + 104, attrs);
    endpoint.group = CreateJobObjectW(0, 0);
    if endpoint.group == 0 { return false; }
    let limits = mem + 160;
    ffi::store_u32(limits + 16, 0x2000);
    if SetInformationJobObject(endpoint.group, 9, limits, 144) == 0 { return false; }
    var child = Child { process: 0, thread: 0, pid: 0, tid: 0 };
    if CreateProcessW(app, command, 0, 0, 1, flags, environment, directory, info, child) == 0 { return false; }
    defer filelock::CloseHandle(child.thread);
    if AssignProcessToJobObject(endpoint.group, child.process) == 0 || ResumeThread(child.thread) == 0xffffffff {
        TerminateProcess(child.process, 1);
        filelock::CloseHandle(child.process);
        return false;
    }
    endpoint.process = child.process;
    return true;
}

fn executable_file(path: const u8[:]) -> bool {
    return path.len > 0 && !contains(path, 0) && file_exists(path);
}

fn copy_stream(key: i32, duplicate: u64&) -> bool {
    let current = GetCurrentProcess();
    let original = GetStdHandle(key);
    return original != 0 && original != INVALID &&
        DuplicateHandle(current, original, current, duplicate, 0, 1, 2) != 0;
}

// Inherit the console group for Ctrl+C. The job and the explicit handle
// list are shared with the ACP process launcher.
fn inherit(argv: const u8[:], count: i64) -> i32 {
    let command = wide(winargv::line(argv, false, count));
    if count <= 0 || command.len < 6 || command.len > 65534 { return -1; }
    let application = wide(argv[..find(argv, "\0")]);
    let mem = ffi::alloc(304);
    if mem == 0 { return -1; }
    defer ffi::free(mem);
    let empty: u8[304] = [0; 304];
    if !ffi::write_bytes(mem, empty[..]) { return -1; }
    var stdin: u64 = 0;
    var stdout: u64 = 0;
    var stderr: u64 = 0;
    if !copy_stream(-10, stdin) { return -1; }
    defer filelock::CloseHandle(stdin);
    if !copy_stream(-11, stdout) { return -1; }
    defer filelock::CloseHandle(stdout);
    if !copy_stream(-12, stderr) { return -1; }
    defer filelock::CloseHandle(stderr);
    var endpoint = Endpoint { .. };
    defer close(endpoint);
    if !launch(endpoint, mem, stdin, stdout, stderr, ffi::slice_ptr(application),
               ffi::slice_ptr(command), 0x00080004, 0, 0) { return -1; }
    var status: u32 = 0;
    if WaitForSingleObject(endpoint.process, 0xffffffff) != 0 ||
       GetExitCodeProcess(endpoint.process, status) == 0 { return -1; }
    exit(status as! i32);
}

fn path_bytes(name: const u8[:]) -> u8[>..] {
    var raw = wide(name);
    raw.pop();
    raw.pop();
    return raw;
}

fn decode_path(bytes: const u8[:], name: u8[>..]&) -> bool {
    if bytes.len % 2 != 0 { return false; }
    var i = 0;
    while i < bytes.len {
        var cp = bytes[i] | ((bytes[i+1] as u32) << 8);
        i += 2;
        if cp >= 0xd800 && cp < 0xdc00 {
            if i >= bytes.len { return false; }
            let next = bytes[i] | ((bytes[i+1] as u32) << 8);
            if next < 0xdc00 || next >= 0xe000 { return false; }
            cp = 65536 + ((cp - 0xd800) << 10) + next - 0xdc00;
            i += 2;
        }
        if !unicode::encode_rune(cp, name) { return false; }
    }
    return true;
}

extern "kernel32" {
    fn GetNamedPipeServerProcessId(handle: u64, pid: u32&) -> i32;
}

fn peer_pid(endpoint: const Endpoint&) -> i64 {
    var pid: u32 = 0;
    return if GetNamedPipeServerProcessId(endpoint.input, pid) != 0 { pid } else { -1 };
}

fn connect_local(endpoint: Endpoint&, path: const u8[:]) -> bool {
    let pipe_name = wide(leaderpipe::name(path));
    let handle = filelock::CreateFileW(ffi::slice_ptr(pipe_name), 0xc0000000, 0, 0, 3, 0, 0);
    if handle == INVALID { return false; }
    endpoint.input = handle;
    endpoint.output = handle;
    return true;
}

fn close(endpoint: Endpoint&) {
    if endpoint.input != 0 { filelock::CloseHandle(endpoint.input); }
    if endpoint.process != 0 { WaitForSingleObject(endpoint.process, 50); }
    if endpoint.group != 0 { filelock::CloseHandle(endpoint.group); }
    if endpoint.output != 0 && endpoint.output != endpoint.input { filelock::CloseHandle(endpoint.output); }
    if endpoint.errors != 0 { filelock::CloseHandle(endpoint.errors); }
    if endpoint.process != 0 { filelock::CloseHandle(endpoint.process); }
    endpoint = Endpoint { .. };
}

fn push(endpoint: const Endpoint&, data: const u8[:], timeout: i32) -> i64 {
    if data.len == 0 { return 0; }
    var n: u32 = 0;
    if WriteFile(endpoint.input, data[0], min(8192, data.len) as u32, n, 0) == 0 && GetLastError() != 232 { return -1; }
    if n == 0 { sleep_ms(timeout); }
    return n;
}

fn pull(endpoint: const Endpoint&, out: u8[>..]&, timeout: i32) -> i64 {
    var available: u32 = 0;
    if PeekNamedPipe(endpoint.output, 0, 0, 0, available, 0) == 0 { return -1; }
    if available == 0 { sleep_ms(timeout); return 0; }
    var buf: u8[16384] = [0; 16384];
    var n: u32 = 0;
    if ReadFile(endpoint.output, buf[0], min(16384, available), n, 0) == 0 || n == 0 { return -1; }
    out.append(buf[..n]);
    return n;
}

fn stdin_chunk(dst: u8[:]) -> i64 {
    if dst.len == 0 || dst.len > 4294967295 { return -1; }
    let handle = GetStdHandle(-10);
    if handle == INVALID || handle == 0 { return -1; }
    var got: u32 = 0;
    if ReadFile(handle, dst[0], dst.len as u32, got, 0) == 0 {
        let error = GetLastError();
        if error == 109 { return 0; } // ERROR_BROKEN_PIPE
        if error != 234 || got == 0 { return -1; } // ERROR_MORE_DATA
    }
    return got as i64;
}

fn prepare_output() -> bool {
    install_cancel_handlers();
    return true;
}

fn write_stream(bytes: const u8[:]) -> i32 {
    let handle = GetStdHandle(-11);
    if handle == INVALID || handle == 0 { return 1; }
    var pos = 0;
    while pos < bytes.len {
        if is_cancelled() { return 130; }
        var n: u32 = 0;
        if WriteFile(handle, bytes[pos], min(4096, bytes.len - pos) as u32, n, 0) == 0 {
            let error = GetLastError();
            if error == 109 || error == 232 || error == 233 { return -1; }
            if error == 995 && is_cancelled() { return 130; }
            return 1;
        }
        if n == 0 { return 1; }
        pos += n;
    }
    return 0;
}
