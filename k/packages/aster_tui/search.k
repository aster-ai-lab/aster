namespace tui;
import std;
import ktui;
import regex;
import .editor;
import .welcome;
import .turn;

struct PromptRange { start: i64, end: i64 }
enum SearchKind { Off, History, Jump, Find, Dashboard, Resume }
struct SessionRow {
    id: u8[..128] = "",
    start: i64, end: i64,
}
struct SearchHit {
    start: i64, end: i64, entry: i64, offset: i64,
}
struct Search {
    kind: SearchKind = .Off,
    query: u8[..4096] = "",
    remote: bool = false,
    prompt_search: bool = false,
    refresh: bool = false,
    unavailable: bool = false,
    killed: u8[..4096] = "",
    cursor: i64 = 0,
    browsing: bool = false,
    scanned: i64 = -1,
    invalid: bool = false,
    limited: bool = false,
    saved_scroll: i64 = 0,
    selected: i64 = 0,
    hits: SearchHit[>..] = [],
}

// The history buffer is append-only. Keep ranges instead of copying messages.
fn match_row(search: Search&, history: const u8[:], start: i64, end: i64, entry: i64) {
    let at = if search.query.len > 0 { find(history[start..end], search.query[..]) } else { 0 };
    if at >= 0 {
        search.hits.push(SearchHit { start: start, end: end, entry: entry, offset: at });
    }
}

fn refresh_search(search: Search&, prompts: const PromptRange[:], entries: const TurnBlock[:], history: const u8[:]) {
    search.hits.clear();
    search.selected = 0;
    if search.kind == .Find {
        search_entries(search, entries, history);
        return;
    }
    if search.kind == .History {
        var next = prompts.len;
        while next > 0 {
            next--;
            let row = prompts[next];
            match_row(search, history, row.start, row.end, next);
        }
    } else {
        var next = entries.len;
        while next > 0 {
            next--;
            let row = entries[next];
            if search.kind == .Jump && row.role != .User { continue; }
            if row.end <= row.start || row.elapsed >= 0 { continue; }
            match_row(search, history, row.start, row.end, next);
        }
    }
}

fn search_entries(search: Search&, entries: const TurnBlock[:], history: const u8[:]) {
    search.selected = 0;
    search.hits.clear();
    search.scanned = history.len;
    search.invalid = false;
    search.limited = false;
    if search.query.len == 0 { return; }
    var smart = true;
    for c in search.query { if c >= 'A' && c <= 'Z' { smart = false; break; } }
    var expression = str(if smart { "(?i)" } else { "" }, search.query[..]);
    var error: u8[>..] = [];
    var re = regex::compile(expression, error);
    if error.len > 0 { search.invalid = true; return; }
    for item, index in entries {
        if item.end == item.start || item.elapsed >= 0 { continue; }
        var text = str(history[item.start..item.end]);
        regex::each_match(re, text) { start, end =>
            if search.hits.len >= 100000 { search.limited = true; return; }
            if start < end && (text[start] & 192) != 128 && (end == text.len || (text[end] & 192) != 128) {
                search.hits.push(SearchHit { start: item.start + start, end: item.start + end, entry: index, offset: start });
            }
        }
    }
    search.selected = max(0, search.hits.len - 1);
}

fn search_insert(search: Search&, text: const u8[:]) -> bool {
    if search.browsing || text.len + search.query.len > search.query.cap ||
       contains(text, '\n') || contains(text, '\r') || contains(text, '\t') { return false; }
    var input = Editor { cursor: search.cursor, .. };
    input.text.append(search.query[..]);
    if !edit_insert(input, text) { return false; }
    search.query = input.text[..];
    search.cursor = input.cursor;
    return true;
}

fn search_edit(search: Search&, key: ktui::KeyEvent) -> bool {
    let code = key.code;
    let count = search.hits.len;
    let find = search.kind == .Find || search.browsing;
    let jump = search.kind == .Jump && search.query.len == 0 && key.modifiers == 0;
    let next = code == ktui::KeyCode.Down || (search.browsing && code.is_char('n')) || (jump && code.is_char('j'));
    let prev = code == ktui::KeyCode.Up || (search.browsing && code.is_char('N')) || (jump && code.is_char('k'));
    if next || prev {
        if count > 0 {
            let row = search.selected + (if next { 1 } else { -1 });
            search.selected = if find { (row + count) % count } else { min(count - 1, max(0, row)) };
        }
        return false;
    }
    if code == ktui::KeyCode.PageUp { search.selected = max(0, search.selected - 8); return false; }
    if code == ktui::KeyCode.PageDown { search.selected = min(max(0, count - 1), search.selected + 8); return false; }
    if search.browsing { return false; }
    var draft = Editor { cursor: search.cursor, .. };
    draft.text.append(search.query[..]);
    draft.killed.append(search.killed[..]);
    var note: u8[..128] = "";
    editor_key(draft, key, note);
    if draft.text.len > search.query.cap { search.limited = true; return false; }
    let changed = draft.text[..] != search.query[..];
    search.query = draft.text[..];
    search.killed = draft.killed[..];
    search.cursor = draft.cursor;
    return changed;
}

fn render_find(frame: ktui::Frame&, search: const Search&) {
    let area = frame.area();
    let width = area.width as i64;
    if width < 14 || area.height < 1 { return; }
    let y = area.y + (area.height as i64) - 1;
    let count = search.hits.len;
    let counter = if search.invalid { str("bad pattern") }
        else if search.limited { str("search limit reached") }
        else if count == 0 { str(if search.query.len > 0 { "no matches" } else { "" }) } else { str(search.selected + 1, "/", count) };
    let right = max(10, width - counter.len - 1);
    frame.render_widget(ktui::Clear { }, ktui::rect(0, y, width, 1));
    frame.buffer.set_style(ktui::rect(0, y, width, 1), gray(235).bg(base_color()));
    frame.buffer.set_string(1, y, "search: ", gray(200));
    var first = 0;
    var cells = ktui::string_width(search.query[..search.cursor]);
    while first < search.cursor && 9 + cells >= right {
        let next, columns = ktui::next_grapheme(search.query, first);
        first = next;
        cells -= columns;
    }
    frame.buffer.set_stringn(9, y, search.query[first..], right - 9, gray(245));
    frame.buffer.set_stringn(right, y, counter, width - right, gray(200));
    if search.browsing { return; }
    frame.set_cursor_position(ktui::Position { x: (9 + cells) as u16, y: y as u16 });
}

fn render_search(frame: ktui::Frame&, search: const Search&, history: const u8[:]) {
    let area = frame.area();
    let width = area.width as i64;
    let height = area.height as i64;
    let top = area.y as i64;
    if height < 4 || width < 6 { frame.render_widget("Esc"); return; }
    let sessions = search.kind == .Dashboard || search.kind == .Resume;
    let title = if search.kind == .Dashboard { "Agent Dashboard" } else if search.kind == .Resume { "Resume session" }
        else if search.kind == .History { "Prompt history" }
        else if search.kind == .Jump { "Jump to turn" } else { "Find in conversation" };
    let total = search.hits.len;
    frame.buffer.set_stringn(0, top, str(title, "   ", total, " matches"), width, gray(245).bold());
    let query = search.query[..];
    var start = 0;
    var cells = ktui::string_width(query[..search.cursor]);
    let prefix = if (search.remote || search.prompt_search) && width > 10 { "search: " }
        else if search.kind == .Jump && query.len == 0 && width > 22 { "Jump to which turn? " }
        else { "› " };
    let left = ktui::string_width(prefix);
    while start < query.len && cells >= width - left {
        let next, advance = ktui::next_grapheme(query, start);
        start = next;
        cells -= advance;
    }
    frame.buffer.set_stringn(0, top + 1, str(prefix, query[start..]), width, gray(245));
    frame.set_cursor_position(ktui::Position { x: (left + cells) as u16, y: (top + 1) as u16 });
    let rows = height - 3;
    let first = max(0, min(search.selected - rows / 2, total - rows));
    if total == 0 {
        let message = if search.unavailable { "Couldn't list sessions" } else if sessions { "No matching sessions." } else { "No matching messages." };
        frame.buffer.set_stringn(0, top + 2, message, width, gray(127));
    }
    for i in first..min(first + rows, total) {
        let row = search.hits[i];
        let text = history[row.start..row.end];
        let active = search.selected == i;
        let color = if active { gray(245).bold() } else { gray(180) };
        let y = top + 2 + i - first;
        let line = line_start(text, row.offset);
        let cut = if row.offset - line > width / 2 { row.offset } else { line };
        let end = line_end(text, row.offset);
        frame.buffer.set_stringn(0, y, if active { "› " } else { "  " }, 2, color);
        frame.buffer.set_stringn(2, y, text[cut..end], width - 2, color);
    }
    let hint = if sessions { "Esc close   Enter resume   ↑↓ select   Type to filter" }
        else if search.kind == .History { "Esc close   Enter restore draft   ↑↓ select   Ctrl+u clear" }
        else { "Esc close   Enter jump   ↑↓ select   Ctrl+u clear" };
    frame.buffer.set_stringn(0, top + height - 1, hint, width, gray(200));
}
