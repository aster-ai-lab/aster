namespace tui;
import std;
import text.unicode;
import ktui;
import aster_acp_client.policy;
import .terminal;

struct InputWindow {
    used: i64 = 0,
    typing: bool = false,
    framed: bool = false,
    quiet: i64 = 0,
    limit: i64 = 0,
    resize: i64 = 0,
}

fn typing_event(window: InputWindow&, now: i64) {
    window.typing = true;
    if window.quiet > 0 {
        // Only a new pasteable press can extend detection into continuation.
        if window.limit == 0 { window.limit = now + 80000000; }
        window.quiet = now + 10000000;
    }
}

// Called after draining already available input. Deadlines are monotonic ns,
// and KTUI polls in whole ms. Never round a positive wait down to poll(0).
fn wait_for_input(window: InputWindow&, now: i64) -> i64 {
    if window.typing && !window.framed {
        if window.quiet == 0 { window.quiet = now + 10000000; }
        let until = if window.limit > 0 { window.limit } else { window.quiet };
        let ns = tuipolicy::input_wait(window.used, window.quiet - now, until - now);
        return (ns + 999999) / 1000000;
    }
    let left = window.resize - now;
    return (tuipolicy::input_wait(window.used, left, left) + 999999) / 1000000;
}

fn altgr_input(key: ktui::KeyEvent) -> bool {
    let both = ktui::CONTROL | ktui::ALT;
    return terminal_altgr() && (key.modifiers & both) == both;
}

fn alt_text(key: ktui::KeyEvent) -> bool {
    if key.kind != ktui::KeyEventKind.Press || (key.modifiers != ktui::ALT && key.modifiers != (ktui::SHIFT | ktui::ALT)) {
        return false;
    }
    match key.code { Char c => { return !ktui::is_control(c.ch); }, _ => { return false; } }
}

fn plain_text(key: ktui::KeyEvent) -> bool {
    if key.modifiers != 0 && key.modifiers != ktui::SHIFT { return false; }
    match key.code { Char c => { return !ktui::is_control(c.ch); }, _ => { return false; } }
}

fn pasteable(key: ktui::KeyEvent) -> bool {
    if key.kind != ktui::KeyEventKind.Press { return false; }
    match key.code {
        Char c => { return key.modifiers == 0 || key.modifiers == ktui::SHIFT || altgr_input(key); },
        _ => { return key.modifiers == 0 && (key.code == ktui::KeyCode.Tab || key.code == ktui::KeyCode.Enter); },
    }
}

fn paste_lf(keys: const ktui::KeyEvent[:], key: ktui::KeyEvent) -> bool {
    return keys.len > 0 && keys[keys.len - 1].code == ktui::KeyCode.Enter &&
        key.kind == ktui::KeyEventKind.Press && key.modifiers == ktui::CONTROL && key.code.is_char('j');
}

// A trailing Enter normally submits. Text after it, or a CR/LF pair,
// identifies a literal multi-line paste even without bracketed-paste mode.
fn multiline_keys(keys: const ktui::KeyEvent[:]) -> bool {
    var entered = false;
    var text = false;
    var crlf = false;
    for key in keys {
        if key.code == ktui::KeyCode.Enter { entered = true; }
        else if key.modifiers == ktui::CONTROL { crlf = true; }
        else if entered { text = true; }
    }
    return tuipolicy::multiline_input(keys.len, text, crlf);
}

fn paste_text(keys: const ktui::KeyEvent[:], bytes: u8[>..]&) -> bool {
    for key in keys {
        if key.modifiers == ktui::CONTROL { continue; }
        match key.code {
            Char c => { if !unicode::encode_rune(c.ch, bytes) { return false; } },
            Enter => { bytes.push(10); },
            Tab => { bytes.push(9); },
            _ => { return false; },
        }
    }
    return true;
}

fn permission_number(key: ktui::KeyEvent, count: i64) -> i64 {
    if key.kind != ktui::KeyEventKind.Press || key.modifiers != 0 { return -1; }
    match key.code {
        Char c => {
            if c.ch >= '1' && c.ch <= '9' {
                let index = (c.ch - '1') as i64;
                if index < count { return index; }
            }
        },
        _ => {},
    }
    return -1;
}
