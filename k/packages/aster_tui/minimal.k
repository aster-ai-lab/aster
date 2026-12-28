namespace tui;
import std;
import ktui;
import .editor;
import .welcome;
import .turn;

fn minimal_welcome(screen: ktui::Terminal&, version: const u8[:], directory: const u8[:], model: const u8[:]) -> bool {
    let art = embed_file("../../../crates/terminal/crates/codegen/aster-pager/assets/logo/aster-small.txt");
    let width, rows = art_size(art);
    if screen.last_known_size.width < 8 { return true; }
    let count = 7 + rows + (if model.len > 0 { 1 } else { 0 }) + (if directory.len > 0 { 1 } else { 0 });
    return screen.insert_before(count) { buf =>
        let w = buf.area.width as i64;
        if w >= 8 {
            let border = gray(66);
            var rule: u8[>..] = [];
            for _ in (w - 2) { rule.append("─"); }
            buf.set_string(0, 0, str("╭", rule[..], "╮"), border);
            buf.set_string(0, count - 1, str("╰", rule[..], "╯"), border);
            for row in 1..(count - 1) {
                buf.set_string(0, row, "│", border);
                buf.set_string(w - 1, row, "│", border);
            }
            if w >= width + 2 { draw_logo(buf, (w - width) / 2, 2, art, width, rows, 0); }
            var y = rows + 3;
            let x = buf.set_stringn(2, y, "Aster  ", w - 4, gray(245).bold());
            if x < w - 2 { buf.set_stringn(x, y, version, w - 2 - x, gray(108)); }
            if directory.len > 0 {
                y++;
                buf.set_stringn(2, y, directory, w - 4, gray(108));
            }
            if model.len > 0 {
                y++;
                buf.set_stringn(2, y, str("Model · ", model), w - 4, gray(108));
            }
            buf.set_stringn(2, y + 1, "/help for commands", w - 4, gray(108).dim());
        }
    };
}

fn minimal_commit(entries: const TurnBlock[:], history: const u8[:], from: i64, width: i64) -> u8[>..] {
    var text: u8[>..] = [];
    var first = entries.len;
    while first > 0 && (entries[first - 1].end > from || entries[first - 1].elapsed >= 0) { first--; }
    var at = first;
    while at < entries.len {
        let row = entries[at];
        if row.end > row.start {
            if text.len > 0 { text.push('\n'); }
            if row.role == .User { text.append("\n❯ "); }
            else if row.role == .Tool && row.command == .None { text.append("◆ "); }
            if row.command == .None { text.append(history[row.start..row.end]); }
            else { text.append(command_preview(row, history, width, true)); }
            if row.role == .User { text.push('\n'); }
        } else if row.elapsed >= 0 && text.len > 0 {
            format(text, "\nWorked for ", turn_time(row.elapsed)[..]);
        }
        at++;
    }
    if text.len == 0 { text.append(history[from..]); }
    return text;
}

fn minimal_input(frame: ktui::Frame&, model: const u8[:], draft: const Editor&, note: const u8[:],
                 active: bool, stopping: bool, live: const u8[:]) {
    let area = frame.area();
    let w = area.width as i64;
    let h = area.height as i64;
    let top = area.y as i64;
    let bottom = top + h;
    if h < 1 || w < 1 { return; }
    let y = if h > 1 { bottom - 2 } else { top };
    if h > 3 && live.len > 0 {
        let pane = ktui::paragraph(live).with_wrap();
        let offset = min(65535, max(0, pane.line_count(w) - h + 3));
        frame.render_widget(pane.with_scroll(0, offset), ktui::rect(0, top, w, h - 3));
    }
    if h > 2 {
        let status: u8[>..] = if note.len > 0 && w >= 32 { str(note, "   minimal · /help") } else if note.len > 0 { str(note) } else if stopping { str("Cancelling…") } else if active { str("Working…") } else if w >= 15 { str("minimal · /help") } else { str("/help") };
        frame.buffer.set_stringn(0, y - 1, status, w, gray(108));
    }
    if h > 1 {
        let hint = if active { "esc interrupt" } else { "ctrl+o transcript" };
        let info = str(model, " · ", hint);
        frame.buffer.set_stringn(0, y + 1, if ktui::string_width(info) <= w { info[..] } else { hint }, w, gray(108));
    }
    let prefix = if w >= 3 { 2 } else { 0 };
    if prefix > 0 { frame.buffer.set_string(0, y, "→ ", gray(200)); }
    var start = line_start(draft.text, draft.cursor);
    var cells = ktui::string_width(draft.text[start..draft.cursor]);
    while cells >= w - prefix && start < draft.cursor {
        let next, span = ktui::next_grapheme(draft.text, start);
        cells -= span;
        start = next;
    }
    let end = line_end(draft.text, draft.cursor);
    frame.buffer.set_stringn(prefix, y, draft.text[start..end], w - prefix, gray(245));
    frame.set_cursor_position(ktui::Position { x: (prefix + cells) as u16, y: y as u16 });
}
