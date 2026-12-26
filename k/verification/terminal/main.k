import std;
import os;
import ktui;
import aster_tui;

fn main() {
    var mode: u8[>..] = [];
    arg(1, mode);
    var screen = ktui::Terminal { .. };
    var output = tui::TerminalOutput { .. };
    let target = if mode[..] == "full" { tui::ScreenMode.Fullscreen } else { tui::ScreenMode.Minimal };
    if !tui::terminal_open(screen, output, target) { exit(2); }
    defer tui::terminal_close(screen, output);
    assert(!tui::terminal_open(screen, output, .Minimal));
    let size, valid = ktui::terminal_size();
    assert(valid);
    let heading = str("ready ", size.width, "x", size.height);
    let drawn = screen.draw() { frame => frame.render_widget(heading[..]); };
    assert(drawn);
    loop {
        let event, status = ktui::poll_event_checked(1000);
        if status == ktui::ReadStatus.InputError { break; }
        if status == ktui::ReadStatus.Timeout { continue; }
        match event {
            Key k => {
                if k.key.code.is_char('c') && (k.key.modifiers & ktui::CONTROL) != 0 { break; }
            },
            Resize s => {
                let label = str("size ", s.width, "x", s.height);
                let painted = screen.draw() { frame => frame.render_widget(label[..]); };
                assert(painted);
            },
            Paste p => {
                let painted = screen.draw() { frame => frame.render_widget(ktui::paragraph(p.text)); };
                assert(painted);
            },
            _ => {},
        }
    }
    assert(tui::terminal_close(screen, output));
    write_stdout("restored\n");
}
