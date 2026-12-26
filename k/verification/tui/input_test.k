import std;
import ktui;
import aster_tui.input;

fn test_idle_and_paste_deadlines() {
    var batch = tui::InputWindow { .. };
    assert(tui::wait_for_input(batch, 0) == 0);
    batch.used = 1;
    tui::typing_event(batch, 55);
    assert(tui::wait_for_input(batch, 100) == 10);
    assert(tui::wait_for_input(batch, 10000099) == 1);
    assert(tui::wait_for_input(batch, 10000100) == 0);
    batch.framed = true;
    assert(tui::wait_for_input(batch, 200) == 0);
}

fn test_stream_yields_even_when_more_keys_arrive() {
    var batch = tui::InputWindow { used: 1, .. };
    tui::typing_event(batch, 0);
    assert(tui::wait_for_input(batch, 0) == 10);
    for i in 10 {
        let now = (i + 1) * 8000000;
        batch.used++;
        tui::typing_event(batch, now);
        let expected = if i == 9 { 8 } else { 10 };
        assert(tui::wait_for_input(batch, now) == expected);
    }
    assert(tui::wait_for_input(batch, 88000000) == 0);
    batch.used = 5000;
    assert(tui::wait_for_input(batch, 81000000) == 0);
}

fn test_resize_only_wait() {
    var batch = tui::InputWindow { used: 1, resize: 16000000, .. };
    assert(tui::wait_for_input(batch, 0) == 16);
    assert(tui::wait_for_input(batch, 9000000) == 7);
    assert(tui::wait_for_input(batch, 16000000) == 0);
}

fn test_native_multiline_versus_submit() {
    let enter = ktui::KeyEvent { code: ktui::KeyCode.Enter, .. };
    let tab = ktui::KeyEvent { code: ktui::KeyCode.Tab, .. };
    let text = ktui::KeyEvent { code: ktui::KeyCode.Char { ch: 0x4e2d }, .. };
    let lf = ktui::KeyEvent { code: ktui::KeyCode.Char { ch: 'j' }, modifiers: ktui::CONTROL, .. };
    assert(tui::pasteable(enter) && tui::pasteable(text) && tui::pasteable(tab) && !tui::pasteable(lf));
    var keys: ktui::KeyEvent[>..] = [];
    keys.push(text);
    assert(!tui::paste_lf(keys, lf));
    keys.push(text);
    keys.push(enter);
    assert(!tui::multiline_keys(keys));
    assert(tui::paste_lf(keys, lf));
    keys.push(lf);
    assert(tui::multiline_keys(keys));
    keys.push(tab);
    keys.push(text);
    var bytes: u8[>..] = [];
    assert(tui::paste_text(keys, bytes) && bytes[..] == "中中\n\t中");
    keys.clear();
    keys.push(text);
    keys.push(enter);
    keys.push(text);
    assert(tui::multiline_keys(keys));
    keys.clear();
    keys.push(enter);
    keys.push(lf);
    assert(tui::multiline_keys(keys));
}

fn test_repeats_and_shortcuts_do_not_extend_paste() {
    var key = ktui::KeyEvent { code: ktui::KeyCode.Char { ch: 'a' }, modifiers: ktui::SHIFT, .. };
    assert(tui::pasteable(key));
    key.kind = ktui::KeyEventKind.Repeat;
    assert(!tui::pasteable(key));
    key.kind = ktui::KeyEventKind.Release;
    assert(!tui::pasteable(key));
    key.kind = ktui::KeyEventKind.Press;
    key.modifiers = ktui::CONTROL;
    assert(!tui::pasteable(key));
    key.code = ktui::KeyCode.Enter;
    assert(!tui::pasteable(key));
}

fn test_permission_digit_is_one_unmodified_press_in_the_visible_range() {
    var key = ktui::KeyEvent { code: ktui::KeyCode.Char { ch: '2' }, .. };
    assert(tui::permission_number(key, 1) == -1 && tui::permission_number(key, 2) == 1);
    key.kind = ktui::KeyEventKind.Release;
    assert(tui::permission_number(key, 2) == -1);
    key.kind = ktui::KeyEventKind.Repeat;
    assert(tui::permission_number(key, 2) == -1);
    key.kind = ktui::KeyEventKind.Press;
    key.modifiers = ktui::CONTROL;
    assert(tui::permission_number(key, 2) == -1);
    key.modifiers = 0;
    key.code = ktui::KeyCode.Char { ch: '0' };
    assert(tui::permission_number(key, 10) == -1);
    key.code = ktui::KeyCode.Char { ch: '9' };
    assert(tui::permission_number(key, 10) == 8);
}
