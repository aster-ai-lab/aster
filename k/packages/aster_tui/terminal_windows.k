namespace tui;
import os;

fn foreground_exit(argv: const u8[:]) -> i64 {
    let child = spawn(argv, "", "", 0);
    if child < 0 { return -1; }
    defer child_close(child as u64);
    return wait(child as u64);
}

struct TerminalOutput { saved: u64 = 0 }

extern "kernel32" {
    fn GetStdHandle(name: i32) -> u64;
    fn SetStdHandle(name: i32, handle: u64) -> i32;
    fn GetConsoleMode(handle: u64, mode: u32&) -> i32;
    fn SetConsoleMode(handle: u64, mode: u32) -> i32;
}

fn bind_terminal_output(output: TerminalOutput&) -> bool {
    output.saved = GetStdHandle(-11);
    return SetStdHandle(-11, GetStdHandle(-12)) != 0;
}

fn restore_terminal_output(output: TerminalOutput&) -> bool {
    return SetStdHandle(-11, output.saved) != 0;
}

fn terminal_selection(capture: bool) -> bool {
    let input = GetStdHandle(-10);
    var mode: u32 = 0;
    if GetConsoleMode(input, mode) == 0 { return false; }
    // QuickEdit and terminal mouse reporting are mutually exclusive.
    if capture { return SetConsoleMode(input, (mode | 0x90) & 0xffffffbf) != 0; }
    return SetConsoleMode(input, (mode | 0xc0) & 0xffffffef) != 0;
}

fn terminal_continued(output: const TerminalOutput&) -> bool { return false; }

fn terminal_altgr() -> bool { return true; }
