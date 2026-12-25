// One owner drives polling, stream draining, waiting and closing on the
// spawning thread. The K process registry is thread local on POSIX.
namespace owned_child;
import std;
import os;

struct Handle { id: i64 = -1, exited: bool = false }

fn start(child: Handle&, argv: const u8[:], cwd: const u8[:], envp: const u8[:], input: const u8[:]) -> bool {
    child.id = proc_spawn_ex(argv, cwd, envp, false, input, true, true);
    return child.id > 0;
}

fn poll(child: Handle&, input: const u8[:], timeout: i32) -> i32 {
    let mask = proc_poll(child.id, timeout);
    child.exited = mask >= 0 && mask & 4 != 0;
    return mask;
}

fn read_stream(child: const Handle&, error: bool, data: u8[>..]&, limit: i64) -> i64 {
    if error { return proc_read_err(child.id, data, limit); }
    return proc_read_out(child.id, data, limit);
}

fn wait(child: const Handle&) -> i64 { return proc_wait(child.id); }

fn stop(child: const Handle&) -> bool {
    let sent = proc_kill(child.id, 9);
    return proc_wait(child.id) >= 0 && (sent || child.exited);
}

fn close(child: Handle&) {
    if child.id > 0 { proc_close(child.id); }
    child.id = -1;
}
