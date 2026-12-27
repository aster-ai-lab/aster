namespace tui;
import std;
import os;
import aster_os;

// Keep all three inherited descriptors attached to the foreground terminal.
// A blocking wait would leave the editor running when the parent gets SIGTERM.
fn foreground_exit(argv: const u8[:]) -> i64 {
    install_cancel_handlers();
    let child = proc_spawn_ex(argv, "", "", true, "", false, false);
    if child < 0 { return -1; }
    defer proc_close(child);
    loop {
        let ready = proc_poll(child, 25);
        if ready >= 0 && ready & 4 != 0 { return proc_wait(child); }
        if ready < 0 || is_cancelled() {
            proc_kill(child, 9);
            proc_wait(child);
            return 130;
        }
    }
}

struct TerminalOutput {
    saved: i32 = -1,
    resume_signal: i32 = 0,
    watched: u64[16] = [0; 16],
    previous: u64[16] = [0; 16],
}

// Consume SIGCONT synchronously in the event loop. Linux sigset_t uses
// 128 bytes, Darwin uses four. Only libc interprets the aligned storage.
extern fn signals_has(mask: const u64&, number: i32) -> i32 = "sigismember";
extern fn signals_pending(mask: u64&) -> i32 = "sigpending";
extern fn signals_take(mask: const u64&, number: i32&) -> i32 = "sigwait";

fn watch_continue(output: TerminalOutput&) -> bool {
    var system: u8[>..] = [];
    if !host_os(system) { return false; }
    let mac = system[..] == "darwin";
    output.resume_signal = if mac { 19 } else { 18 };
    return duplex::signals_empty(output.watched[0]) == 0 && duplex::signals_add(output.watched[0], output.resume_signal) == 0 &&
        duplex::signals_set(if mac { 1 } else { 0 }, output.watched[0], output.previous[0]) == 0;
}

fn terminal_continued(output: const TerminalOutput&) -> bool {
    var pending: u64[16] = [0; 16];
    if output.resume_signal == 0 || signals_pending(pending[0]) != 0 ||
       signals_has(pending[0], output.resume_signal) != 1 { return false; }
    var signal: i32 = 0;
    return signals_take(output.watched[0], signal) == 0 && signal == output.resume_signal;
}

fn restore_signals(output: TerminalOutput&) -> bool {
    if output.resume_signal == 0 { return true; }
    let how: i32 = if output.resume_signal == 19 { 3 } else { 2 };
    output.resume_signal = 0;
    return duplex::signals_set(how, output.previous[0], output.watched[0]) == 0;
}

extern fn duplicate_fd(fd: i32) -> i32 = "dup";
extern fn redirect_fd(fd: i32, target: i32) -> i32 = "dup2";
extern fn close_fd(fd: i32) -> i32 = "close";

// K's raw-mode signal handlers, resize queries and cursor writes all use fd 1.
// Route that descriptor to the actual UI stream for the entire raw session.
fn bind_terminal_output(output: TerminalOutput&) -> bool {
    let saved = duplicate_fd(1);
    if saved < 0 { return false; }
    if redirect_fd(2, 1) < 0 {
        close_fd(saved);
        return false;
    }
    if !watch_continue(output) {
        redirect_fd(saved, 1);
        close_fd(saved);
        return false;
    }
    output.saved = saved;
    return true;
}

fn restore_terminal_output(output: TerminalOutput&) -> bool {
    let restored = redirect_fd(output.saved, 1) == 1;
    let closed = close_fd(output.saved) == 0;
    output.saved = -1;
    return restore_signals(output) && restored && closed;
}

fn terminal_selection(fullscreen: bool) -> bool { return true; }

fn terminal_altgr() -> bool { return false; }
