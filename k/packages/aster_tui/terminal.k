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
        Minimal => ktui::inline_options(3),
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

// A resized or resumed emulator may have forgotten modes even though KTUI
// still owns the same terminal. Invalidate its diff without erasing scrollback.
fn terminal_repaint(screen: ktui::Terminal&, mode: ScreenMode, mouse: bool, resumed: bool) -> bool {
    if mode == .Minimal {
        let offset = max(0, (screen.cursor_position.y as i64) - screen.current.area.y);
        let position, found = ktui::cursor_position();
        screen.autoresize();
        if found {
            let area, _, _ = ktui::inline_reservation(screen.last_known_size, position, screen.current.area.height, offset);
            screen.resize_viewport(area);
        }
        screen.previous.valid = false;
        return true;
    }
    if resumed && mode == .Fullscreen && !term::write("\x1b[?1049h") { return false; }
    if mouse && !term::write("\x1b[?1000h\x1b[?1002h\x1b[?1006h\x1b[?1003h") { return false; }
    if resumed && !term::write("\x1b[?2004h\x1b[?1004h") { return false; }
    screen.previous.valid = false;
    return true;
}

// KTUI requests ED 2 on a fullscreen resize. Clearing from home keeps the
// previous frame out of emulator scrollback. KTUI still owns the complete
// frame diff, its write result, and the cursor and capture state.
fn terminal_draw<F>(screen: ktui::Terminal&) -> bool {
    if !screen.active { return false; }
    screen.autoresize();
    var frame = screen.get_frame();
    frame.cursor_visible = false;
    F(frame);
    if screen.is_fullscreen() && screen.clear_requested {
        if !term::write("\x1b[0m\x1b[1;1H\x1b[J") { return false; }
        screen.clear_requested = false;
    }
    return screen.apply_buffer_with_cursor(frame.cursor_position, frame.cursor_visible);
}

fn terminal_close(screen: ktui::Terminal&, output: TerminalOutput&) -> bool {
    if !screen.active { return true; }
    let restored = screen.try_restore();
    return restore_terminal_output(output) && restored;
}
