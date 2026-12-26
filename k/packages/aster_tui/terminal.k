namespace tui;
import os;
import term;
import ktui;
import .terminal_posix;

enum ScreenMode { Fullscreen, Inline, Minimal }

// The main thread owns this pair until close. Enter after starting the
// companion so it never inherits the borrowed terminal output descriptor.
fn terminal_open(screen: ktui::Terminal&, output: TerminalOutput&, mode: ScreenMode) -> bool {
    if screen.active || !is_tty(0) || !is_tty(2) || !bind_terminal_output(output) { return false; }
    let size, ok = ktui::terminal_size();
    let options = match mode {
        Fullscreen => ktui::fullscreen_options(),
        Inline => ktui::inline_options(size.height),
        Minimal => ktui::inline_options(5),
    };
    if !ok || !ktui::init_with_options(screen, options) {
        restore_terminal_output(output);
        return false;
    }
    if mode == .Minimal && (!screen.set_mouse_capture(false) || !terminal_selection(false)) {
        terminal_close(screen, output);
        return false;
    }
    if mode != .Minimal && (!screen.set_mouse_motion(true) || !term::write("\x1b]0;aster\x07")) {
        terminal_close(screen, output);
        return false;
    }
    return true;
}

fn terminal_close(screen: ktui::Terminal&, output: TerminalOutput&) -> bool {
    if !screen.active { return true; }
    let restored = screen.try_restore();
    return restore_terminal_output(output) && restored;
}
