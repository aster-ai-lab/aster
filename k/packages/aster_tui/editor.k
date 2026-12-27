namespace tui;
import std;
import text.unicode;
import ktui;

root struct Editor {
    text: u8[>..] = [],
    killed: u8[>..] = [],
    cursor: i64 = 0,
    preferred_col: i64 = -1,
    recall: i64 = -1,
}

fn edit_insert(draft: Editor&, text: const u8[:]) -> bool {
    // Match the per-paste and ACP prompt byte limits.
    if text.len > 4194304 || text.len > 67108864 - draft.text.len { return false; }
    var pos = 0;
    var cp: u32 = 0;
    var width = 0;
    while pos < text.len {
        if !unicode::decode_rune(text, pos, cp, width) ||
           (ktui::is_control(cp) && cp != 9 && cp != 10 && cp != 13) { return false; }
        pos += width;
    }
    if text.len == 0 { return true; }
    draft.preferred_col = -1;
    draft.recall = -1;
    if draft.cursor == draft.text.len {
        draft.text.append(text);
        draft.cursor = draft.text.len;
    } else {
        let last = draft.cursor + text.len - 1;
        // Writing directly into draft.text would overwrite the borrowed suffix.
        let suffix = str(draft.text[draft.cursor..]);
        while draft.text.len > draft.cursor { draft.text.pop(); }
        draft.text.append(text);
        draft.text.append(suffix[..]);
        // The insertion can join both adjacent clusters, for example with ZWJ.
        let _, end = edit_cluster(draft.text, last);
        draft.cursor = end;
    }
    return true;
}

fn edit_backspace(draft: Editor&) {
    if draft.cursor == 0 { return; }
    let old = draft.cursor;
    edit_left(draft);
    erase_range(draft, draft.cursor, old);
}

fn erase_range(draft: Editor&, start: i64, end: i64) {
    draft.preferred_col = -1;
    draft.recall = -1;
    draft.cursor = start;
    if end == draft.text.len {
        while draft.text.len > start { draft.text.pop(); }
    } else {
        let suffix = str(draft.text[end..]);
        while draft.text.len > start { draft.text.pop(); }
        draft.text.append(suffix[..]);
        if start > 0 {
            let _, next = edit_cluster(draft.text, start - 1);
            draft.cursor = next;
        }
    }
}

// At a logical line boundary the entire line ending is one edit, including CRLF.
fn kill_line(draft: Editor&, backward: bool) {
    var start = draft.cursor;
    var end = draft.cursor;
    if backward {
        start = line_start(draft.text, end);
        if start == end && start > 0 {
            let previous, _ = edit_cluster(draft.text, start - 1);
            start = previous;
        }
    } else {
        end = line_end(draft.text, start);
        if end == start && start < draft.text.len {
            let next, _ = ktui::next_grapheme(draft.text, start);
            end = next;
        }
    }
    if start == end { return; }
    draft.killed.clear();
    draft.killed.append(draft.text[start..end]);
    erase_range(draft, start, end);
}

fn edit_left(draft: Editor&) {
    draft.preferred_col = -1;
    if draft.cursor == 0 { return; }
    let start, _ = edit_cluster(draft.text, draft.cursor - 1);
    draft.cursor = start;
}

fn edit_right(draft: Editor&) {
    draft.preferred_col = -1;
    if draft.cursor == draft.text.len { return; }
    let end, _ = ktui::next_grapheme(draft.text, draft.cursor);
    draft.cursor = end;
}

fn edit_delete(draft: Editor&) {
    if draft.cursor == draft.text.len { return; }
    edit_right(draft);
    edit_backspace(draft);
}

fn line_start(text: const u8[:], cursor: i64) -> i64 {
    var at = cursor;
    while at > 0 && text[at - 1] != '\n' { at--; }
    return at;
}

fn line_end(text: const u8[:], cursor: i64) -> i64 {
    var at = cursor;
    while at < text.len && text[at] != '\n' { at++; }
    if at < text.len && at > cursor && text[at - 1] == '\r' { at--; }
    return at;
}

// Keep the requested display column through a shorter intermediate row.
fn edit_vertical(draft: Editor&, up: bool) {
    let start = line_start(draft.text, draft.cursor);
    if draft.preferred_col < 0 { draft.preferred_col = ktui::string_width(draft.text[start..draft.cursor]); }
    var target = 0;
    if up {
        if start == 0 {
            draft.cursor = 0;
            draft.preferred_col = -1;
            return;
        }
        target = line_start(draft.text, start - 1);
    } else {
        target = line_end(draft.text, draft.cursor);
        if target == draft.text.len {
            draft.cursor = target;
            draft.preferred_col = -1;
            return;
        }
        if draft.text[target] == '\r' { target++; }
        target++;
    }
    let end = line_end(draft.text, target);
    var col = 0;
    while target < end {
        let next, cells = ktui::next_grapheme(draft.text, target);
        if col + cells > draft.preferred_col { break; }
        col += cells;
        target = next;
    }
    draft.cursor = target;
}

// Search from a known break. Adjacent ASCII scalars always break except CRLF.
fn edit_cluster(text: const u8[:], byte: i64) -> i64, i64 {
    var i = byte;
    while i > 0 {
        if text[i - 1] == 10 || (text[i - 1] < 128 && text[i] < 128 &&
            (text[i - 1] != 13 || text[i] != 10)) { break; }
        i--;
    }
    while true {
        let end, _ = ktui::next_grapheme(text, i);
        if end > byte { return i, end; }
        i = end;
    }
}

fn editor_key(draft: Editor&, key: ktui::KeyEvent, note: u8[..128]&) {
    let code = key.code;
    let ctrl = (key.modifiers & ktui::CONTROL) != 0;
    if key.modifiers == ktui::CONTROL && (code.is_char('u') || code.is_char('k')) {
        kill_line(draft, code.is_char('u'));
    } else if key.modifiers == ktui::CONTROL && code.is_char('y') {
        if !edit_insert(draft, draft.killed[..]) { note = "Paste rejected"; }
    } else if key.modifiers == ktui::CONTROL && code.is_char('a') { draft.cursor = line_start(draft.text, draft.cursor); }
    else if key.modifiers == ktui::CONTROL && code.is_char('e') { draft.cursor = line_end(draft.text, draft.cursor); }
    else if key.modifiers == ktui::CONTROL && code.is_char('f') { edit_right(draft); }
    else if key.modifiers == ktui::CONTROL && code.is_char('b') { edit_left(draft); }
    else if code == ktui::KeyCode.Backspace || (key.modifiers == ktui::CONTROL && code.is_char('h')) { edit_backspace(draft); }
    else if code == ktui::KeyCode.Delete && key.modifiers == 0 { edit_delete(draft); }
    else if key.modifiers == 0 && (code == ktui::KeyCode.Up || code == ktui::KeyCode.Down) {
        edit_vertical(draft, code == ktui::KeyCode.Up);
    }
    else if code == ktui::KeyCode.Left { edit_left(draft); }
    else if code == ktui::KeyCode.Right { edit_right(draft); }
    else if code == ktui::KeyCode.Home { draft.cursor = if ctrl { 0 } else { line_start(draft.text, draft.cursor) }; }
    else if code == ktui::KeyCode.End { draft.cursor = if ctrl { draft.text.len } else { line_end(draft.text, draft.cursor) }; }
    else if !ctrl && (key.modifiers & (ktui::ALT | ktui::SUPER | ktui::META)) == 0 {
        match code {
            Char c => {
                var bytes: u8[>..] = [];
                if !unicode::encode_rune(c.ch, bytes) || !edit_insert(draft, bytes) { note = "Input rejected"; }
            },
            _ => {},
        }
    }
}
