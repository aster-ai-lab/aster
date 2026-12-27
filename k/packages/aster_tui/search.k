namespace tui;
import std;
import ktui;
import text.unicode;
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

fn search_insert(search: Search&, text: const u8[:]) -> bool {
    if text.len + search.query.len > 4096 || contains(text, '\n') || contains(text, '\r') ||
        contains(text, '\t') { return false; }
    var input = Editor { .. };
    if !edit_insert(input, text) { return false; }
    search.query.append(input.text[..]);
    return true;
}

fn search_edit(search: Search&, key: ktui::KeyEvent) -> bool {
    let code = key.code;
    let last = max(0, search.hits.len - 1);
    if code == ktui::KeyCode.Up { search.selected = max(0, search.selected - 1); }
    else if code == ktui::KeyCode.Down { search.selected = min(last, search.selected + 1); }
    else if code == ktui::KeyCode.PageUp { search.selected = max(0, search.selected - 8); }
    else if code == ktui::KeyCode.PageDown { search.selected = min(last, search.selected + 8); }
    else if code == ktui::KeyCode.Backspace && search.query.len > 0 {
        let at, _ = edit_cluster(search.query, search.query.len - 1);
        while search.query.len > at { search.query.pop(); }
        return true;
    }
    else if key.modifiers == ktui::CONTROL && code.is_char('u') {
        search.query.clear();
        return true;
    } else if key.modifiers == 0 || key.modifiers == ktui::SHIFT {
        match code {
            Char c => {
                var bytes: u8[>..] = [];
                return unicode::encode_rune(c.ch, bytes) && search_insert(search, bytes);
            },
            _ => {},
        }
    }
    return false;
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
    var cells = ktui::string_width(query);
    while start < query.len && cells >= width - 2 {
        let next, advance = ktui::next_grapheme(query, start);
        start = next;
        cells -= advance;
    }
    frame.buffer.set_stringn(0, top + 1, str("› ", query[start..]), width, gray(245));
    frame.set_cursor_position(ktui::Position { x: (2 + cells) as u16, y: (top + 1) as u16 });
    let rows = height - 3;
    let first = max(0, min(search.selected - rows / 2, total - rows));
    if total == 0 {
        let message = if sessions { "No matching sessions." } else { "No matching messages." };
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
