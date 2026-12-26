namespace tui;

struct TerminalOutput { saved: i32 = -1 }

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
    output.saved = saved;
    return true;
}

fn restore_terminal_output(output: TerminalOutput&) -> bool {
    let restored = redirect_fd(output.saved, 1) == 1;
    let closed = close_fd(output.saved) == 0;
    output.saved = -1;
    return restored && closed;
}

fn terminal_selection(fullscreen: bool) -> bool { return true; }

fn terminal_altgr() -> bool { return false; }
