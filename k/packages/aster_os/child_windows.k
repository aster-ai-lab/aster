// No ACP handles inherited. The endpoint starts suspended, belongs to a
// kill-on-close Job Object before resuming, and has independent output pipes.
namespace owned_child;
import std;
import os;
import .duplex_windows;
import .windows;

struct Handle { endpoint: duplex::Endpoint = duplex::Endpoint { .. }, written: i64 = 0 }

struct Accounting {
    times: u64[4] = [0; 4],
    page_faults: u32 = 0,
    total: u32 = 0,
    active: u32 = 0,
    terminated: u32 = 0,
}

extern "kernel32" {
    fn GetExitCodeProcess(process: u64, code: u32&) -> i32;
    fn TerminateJobObject(group: u64, exit_code: u32) -> i32;
    fn QueryInformationJobObject(group: u64, kind: u32, data: Accounting&, size: u32, written: u32&) -> i32;
}

fn start(child: Handle&, argv: const u8[:], cwd: const u8[:], envp: const u8[:], input: const u8[:]) -> bool {
    return duplex::create(child.endpoint, argv, cwd, envp, true);
}

fn closed(error: u32) -> bool {
    return error == 109 || error == 232 || error == 233;
}

fn available(pipe: u64) -> i64 {
    var count: u32 = 0;
    if duplex::PeekNamedPipe(pipe, 0, 0, 0, count, 0) != 0 { return count; }
    return if closed(duplex::GetLastError()) { 0 } else { -1 };
}

fn poll(child: Handle&, input: const u8[:], timeout: i32) -> i32 {
    // PIPE_NOWAIT permits a child to write both streams before it reads.
    // Large stdin payloads must not block deadline or cancellation checks.
    let endpoint: duplex::Endpoint& = child.endpoint;
    if endpoint.input != 0 {
        var n: u32 = 0;
        if child.written < input.len {
            let count = min(8192, input.len - child.written);
            if duplex::WriteFile(endpoint.input, input[child.written], count as u32, n, 0) == 0 {
                let err = duplex::GetLastError();
                if !closed(err) { return -1; }
                if err != 232 { child.written = input.len; }
            }
            child.written += n;
        }
        if child.written >= input.len {
            filelock::CloseHandle(endpoint.input);
            endpoint.input = 0;
        }
    }
    let a = available(endpoint.output);
    let b = available(endpoint.errors);
    if a < 0 || b < 0 { return -1; }
    let delay = if a + b > 0 { 0 } else if endpoint.input != 0 { 1 } else { timeout };
    let status = duplex::WaitForSingleObject(endpoint.process, delay as u32);
    if status == 0 { return 4; }
    if status == 258 { return 0; }
    return -1;
}

fn read_stream(child: const Handle&, error: bool, data: u8[>..]&, limit: i64) -> i64 {
    if limit <= 0 { return 0; }
    let pipe = if error { child.endpoint.errors } else { child.endpoint.output };
    let count = available(pipe);
    if count <= 0 { return count; }
    var buf: u8[32768] = [0; 32768];
    var n: u32 = 0;
    let size = min(min(limit, buf.len), count);
    if duplex::ReadFile(pipe, buf[0], size as u32, n, 0) == 0 {
        return if closed(duplex::GetLastError()) { 0 } else { -1 };
    }
    data.append(buf[..n]);
    return n;
}

fn active(group: u64) -> i64 {
    var info = Accounting { .. };
    var n: u32 = 0;
    if QueryInformationJobObject(group, 1, info, 48, n) == 0 || n != 48 { return -1; }
    return info.active;
}

fn stop(child: const Handle&) -> bool {
    let group = child.endpoint.group;
    if active(group) != 0 && TerminateJobObject(group, 137) == 0 && active(group) != 0 { return false; }
    if duplex::WaitForSingleObject(child.endpoint.process, 2000) != 0 { return false; }
    // TerminateJobObject can return while descendants are still exiting.
    // Closing the job is a fallback, never proof that effects have settled.
    for _ in 200 {
        let remaining = active(group);
        if remaining == 0 { return true; }
        if remaining < 0 { return false; }
        sleep_ms(5);
    }
    return false;
}

fn wait(child: const Handle&) -> i64 {
    var status: u32 = 0;
    if duplex::WaitForSingleObject(child.endpoint.process, 0) != 0 ||
        GetExitCodeProcess(child.endpoint.process, status) == 0 || !stop(child) { return -1; }
    return status;
}

fn close(child: Handle&) { duplex::close(child.endpoint); }
