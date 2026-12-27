namespace tui;
import std;
import ktui;
import aster_cli.dictation;
import .welcome;

fn voice_shortcut(key: ktui::KeyEvent) -> bool {
    if key.kind != ktui::KeyEventKind.Press { return false; }
    if key.modifiers == ktui::CONTROL && key.code.is_char(' ') { return true; }
    match key.code {
        F f => { return key.modifiers == 0 && f.number == 8; },
        _ => { return false; },
    }
}

fn voice_key(state: voice::State&, key: ktui::KeyEvent) {
    if key.kind != ktui::KeyEventKind.Press { return; }
    let cancel = key.modifiers == ktui::CONTROL && key.code.is_char('c');
    if !cancel && !voice_shortcut(key) && key.code != ktui::KeyCode.Esc && key.code != ktui::KeyCode.Enter { return; }
    if cancel || state.phase != .Listen { state.phase = .Discard; }
    else { state.phase = .Stop; }
}

fn voice_render(frame: ktui::Frame&, state: const voice::State&) {
    let area = frame.area();
    let w = area.width as i64;
    let h = area.height as i64;
    let top = area.y as i64;
    frame.buffer.set_stringn(0, top, "Voice dictation", w, gray(245).bold());
    let text = if state.phase == .Notice { str(state.notice[..]) }
        else if state.phase == .Listen { str("Listening…\n", state.transcript[..], state.interim[..]) }
        else if state.phase == .Finalize { str("Finishing dictation…") } else { str("Connecting to speech recognition…") };
    let pane = ktui::paragraph(text).with_wrap();
    frame.render_widget(pane.with_scroll(0, max(0, pane.line_count(w) - (h - 2))), ktui::rect(0, top + 1, w, h - 2));
    let hint = if state.phase == .Listen { "Esc / Enter stop   Ctrl+Space / F8 toggle   Ctrl+C discard" }
        else if state.phase == .Notice { "Esc close" } else { "Esc cancel" };
    frame.buffer.set_stringn(0, top + h - 1, hint, w, gray(200));
}
