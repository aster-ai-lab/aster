namespace tui;
import std;
import os;
import path;
import text.unicode;
import ktui;
import aster_os;
import aster_core.config_paths;
import aster_core.ignore;
import aster_core.store_files;
import .editor;
import .welcome;

struct FileToken { at: i64 = -1, end: i64 = 0, hidden: bool = false }

struct FileSelection {
    open: bool = false,
    dismissed: bool = false,
    row: i64 = 0,
    count: i64 = 0,
    query: u8[..4096] = "",
    selected: u8[..4096] = "",
    drill: u8[..4096] = "",
    directory: bool = false,
    dirs_only: bool = false,
}

struct FileEntry { start: i64, end: i64, directory: bool }
struct FileHit { index: i64, score: i64 }

root struct FileIndex {
    scanning: bool = false,
    hidden: bool = false,
    cursor: i64 = 0,
    names: u8[>..] = [],
    entries: FileEntry[>..] = [],
    hits: FileHit[>..] = [],
    preview: u8[>..] = [],
}

fn file_token(text: const u8[:], cursor: i64, drill: const u8[:]) -> FileToken {
    var at = cursor;
    while at > 0 && text[at - 1] != '@' && cursor - at <= 4096 { at--; }
    if at == 0 || cursor - at > 4096 { return FileToken { .. }; }
    if at > 1 {
        let c = text[at - 2];
        if c == '_' || (c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') ||
           (c >= 'A' && c <= 'Z') || c >= 128 { return FileToken { .. }; }
    }
    let hidden = at < text.len && text[at] == '!';
    var end = at + (if hidden { 1 } else { 0 });
    if starts_with(text[end..], drill) { end += drill.len; }
    while end < text.len && !is_space(text[end]) && text[end] != ',' && text[end] != ';' {
        if end - at >= 4096 { return FileToken { .. }; }
        end++;
    }
    if cursor > end { return FileToken { .. }; }
    return FileToken { at: at - 1, end: end, hidden: hidden };
}

fn file_score(name: const u8[:], query: const u8[:]) -> i64 {
    if query.len == 0 { return name.len; }
    var matched = 0;
    var score = name.len;
    var previous = -1;
    for c, i in name {
        let q = query[matched];
        if c != q && !(q >= 'a' && q <= 'z' && c == q - 32) { continue; }
        if matched == 0 {
            if i > 0 && name[i - 1] != '/' { score += 32; }
        } else if i != previous + 1 { score += 32 + i - previous; }
        previous = i;
        matched++;
        if matched == query.len { return score; }
    }
    return -1;
}

fn visible_file(leaf: const u8[:]) -> bool {
    var i = 0;
    var cp: u32 = 0;
    var width = 0;
    while i < leaf.len {
        if !unicode::decode_rune(leaf, i, cp, width) || ktui::is_control(cp) { return false; }
        i += width;
    }
    return i > 0;
}

fn file_directory(index: FileIndex&, walker: retrieval::Scanner&, root: const u8[:]) {
    let active = index.cursor;
    let dir = walker.dirs[active];
    index.cursor++;
    let base = str(walker.paths[dir.offset..dir.offset + dir.length]);
    let full = config::join_path(root, base);
    var entries: dirscan::Entry[>..] = [];
    if !dirscan::read(full, entries) { return; }
    if !index.hidden && walker.rules.len < 4194304 {
        var rules: u8[>..] = [];
        if store::read_bounded(config::join_path(full, ".gitignore"), 65536, rules) {
            walker.dirs[active].ignore_at = walker.rules.len;
            walker.dirs[active].ignore_len = rules.len;
            walker.rules.append(rules[..]);
        }
    }
    sort(entries[..]) { a, b => compare(a.name[..], b.name[..]) < 0 }
    for entry in entries {
        if index.entries.len >= 100000 || index.names.len + walker.paths.len >= 33554432 {
            index.scanning = false;
            return;
        }
        let leaf = entry.name[..];
        if (entry.kind != 1 && entry.kind != 2) || !visible_file(leaf) || (!index.hidden && leaf[0] == '.') { continue; }
        let name = if base.len == 0 { str(leaf) } else { str(base[..], "/", leaf) };
        if name.len > 4094 { continue; }
        var parent = active;
        var ignored = false;
        while !index.hidden && !ignored && parent >= 0 {
            let rule = walker.dirs[parent];
            let begin = if rule.length == 0 { 0 } else { rule.length + 1 };
            if rule.ignore_len > 0 {
                ignored = retrieval::ignored(walker.rules[rule.ignore_at..rule.ignore_at + rule.ignore_len], name[begin..], leaf);
            }
            parent = rule.parent;
        }
        if ignored { continue; }
        if entry.kind == 2 && dir.depth < 48 {
            walker.dirs.push(retrieval::Directory { offset: walker.paths.len, length: name.len,
                depth: dir.depth + 1, parent: active, .. });
            walker.paths.append(name[..]);
        }
        index.entries.push(FileEntry { start: index.names.len, end: index.names.len + name.len, directory: entry.kind == 2 });
        index.names.append(name[..]);
    }
}

// Read only the prefix. Reject binary data and leave off a split UTF-8 scalar at the byte limit.
fn file_preview(root: const u8[:], relative: const u8[:], out: u8[>..]&) {
    out.clear();
    var file = str(root);
    for part in split(relative, '/') {
        if part.len == 0 || part == ".." || part == "." { return; }
        let next = config::join_path(file, part);
        file = copy(next);
        if stat_kind(file, false) == 3 { return; }
    }
    if stat_kind(file, false) != 1 { return; }
    let fd = os_reader::open(file);
    if fd == 0 { return; }
    defer os_reader::close(fd);
    var bytes: u8[>..] = [];
    while bytes.len < 4096 {
        let amount = os_reader::read(fd, bytes, 4096 - bytes.len);
        if amount < 0 { return; }
        if amount == 0 { break; }
    }
    if contains(bytes, 0) { return; }
    var i = 0;
    var cp: u32 = 0;
    var width = 0;
    while i < bytes.len {
        if !unicode::decode_rune(bytes, i, cp, width) { break; }
        if cp == 9 { out.append("  "); }
        else if cp == 10 || !ktui::is_control(cp) { out.append(bytes[i..i + width]); }
        i += width;
    }
}

fn update_files(selection: FileSelection&, index: FileIndex&, walker: retrieval::Scanner&,
                draft: const Editor&, root: const u8[:]) -> bool {
    let token = file_token(draft.text, draft.cursor, selection.drill);
    if token.at < 0 {
        let open = selection.open;
        selection = FileSelection { .. };
        index.scanning = false;
        return open;
    }
    let raw = draft.text[token.at + 1..draft.cursor];
    let query = if token.hidden && raw.len > 0 { raw[1..] } else { raw };
    if selection.dismissed && raw == selection.query[..] { return false; }
    let restart = !selection.open || index.hidden != token.hidden;
    let changed = restart || raw != selection.query[..];
    if changed {
        selection.open = true;
        selection.dismissed = false;
        selection.query = raw;
        selection.dirs_only = ends_with(query, "/");
        selection.row = 0;
    }
    if restart {
        index.names.clear();
        index.entries.clear();
        index.cursor = 0;
        index.hidden = token.hidden;
        walker.rules.clear();
        walker.paths.clear();
        walker.dirs.clear();
        walker.dirs.push(retrieval::Directory { offset: 0, length: 0, depth: 0, parent: -1, .. });
        index.scanning = true;
    }
    let first = if changed { 0 } else { index.entries.len };
    let until = clock_ns() + 3000000;
    while index.scanning && index.cursor < walker.dirs.len {
        file_directory(index, walker, root);
        if clock_ns() >= until { break; }
    }
    if index.cursor == walker.dirs.len { index.scanning = false; }
    if changed { index.hits.clear(); }
    let before = index.hits.len;
    let filter = if selection.dirs_only { query[..query.len - 1] } else { query };
    for i in first..index.entries.len {
        let item = index.entries[i];
        if selection.dirs_only && !item.directory { continue; }
        let score = file_score(index.names[item.start..item.end], filter);
        if score >= 0 { index.hits.push(FileHit { index: i, score: score }); }
    }
    let added = before != index.hits.len;
    if added {
        sort(index.hits[..]) { a, b => a.score < b.score || (a.score == b.score && a.index < b.index) }
        while index.hits.len > 1000 { index.hits.pop(); }
    }
    selection.count = index.hits.len;
    if selection.count == 0 {
        selection.selected.clear();
        index.preview.clear();
        return changed;
    }
    selection.row = min(selection.row, selection.count - 1);
    let selected = index.entries[index.hits[selection.row].index];
    let name = index.names[selected.start..selected.end];
    if selection.selected[..] != name || restart {
        selection.selected = name;
        selection.directory = selected.directory;
        index.preview.clear();
        if !selected.directory { file_preview(root, name, index.preview); }
        return true;
    }
    return added || changed;
}

fn file_key(selection: FileSelection&, draft: Editor&, key: ktui::KeyEvent) -> bool {
    if !selection.open || key.modifiers != 0 { return false; }
    let token = file_token(draft.text, draft.cursor, selection.drill);
    if token.at < 0 || draft.text[token.at + 1..draft.cursor] != selection.query[..] { return false; }
    let code = key.code;
    if code == ktui::KeyCode.Esc {
        selection.dismissed = true;
        selection.open = false;
        return true;
    }
    if selection.count == 0 { return false; }
    let up = code == ktui::KeyCode.Up || code == ktui::KeyCode.PageUp;
    if up || code == ktui::KeyCode.Down || code == ktui::KeyCode.PageDown {
        let step = if code == ktui::KeyCode.PageUp || code == ktui::KeyCode.PageDown { 8 } else { 1 };
        selection.row = max(0, min(selection.count - 1, selection.row + (if up { -step } else { step })));
        return true;
    }
    if code != ktui::KeyCode.Enter && code != ktui::KeyCode.Tab { return false; }
    let drill = selection.directory && (selection.dirs_only || code == ktui::KeyCode.Tab);
    let start = token.at + 1 + (if drill && token.hidden { 1 } else { 0 });
    let path = str(selection.selected[..], if drill && selection.dirs_only { "/" } else { "" });
    let commit = !drill || draft.text[start..token.end] == path[..];
    let replacement = str(path[..], if commit && (!drill || token.end == draft.text.len) { " " } else { "" });
    if replacement.len > 67108864 - (draft.text.len - (token.end - start)) { return true; }
    let advance = drill && commit && token.end < draft.text.len;
    erase_range(draft, start, token.end);
    if !edit_insert(draft, replacement) { return false; }
    if advance { edit_right(draft); }
    selection.open = false;
    if !commit { selection.drill = path[..]; } else { selection.drill.clear(); }
    return true;
}

fn render_files(frame: ktui::Frame&, selection: const FileSelection&, index: const FileIndex&) {
    let area = frame.area();
    let w = area.width as i64;
    let h = area.height as i64;
    if w < 8 || h < 9 || selection.count == 0 { return; }
    let preview = w >= 92 && h >= 12 && index.preview.len > 0;
    let rows = min(h - 7, if preview { 8 } else { min(8, selection.count) });
    let y = area.y + h - 6 - rows;
    let left = if preview { min(w - 32, max(36, w * 52 / 100)) } else { w };
    let box = ktui::rect(0, y, w, rows);
    frame.render_widget(ktui::Clear { }, box);
    frame.buffer.set_style(box, ktui::style().bg(ktui::Color.Rgb { r: 26, g: 26, b: 28 }));
    let first = max(0, selection.row + 1 - rows);
    for i in min(rows, selection.count - first) {
        let item = index.entries[index.hits[first + i].index];
        let label = str(index.names[item.start..item.end], if item.directory { "/" } else { "" });
        let current = first + i == selection.row;
        if current { frame.buffer.set_string(1, y + i, "❯ ", gray(245).bold()); }
        frame.buffer.set_stringn(3, y + i, label, left - 4, if current { gray(245).bold() } else { gray(180) });
    }
    if !preview { return; }
    for i in rows { frame.buffer.set_string(left, y + i, "│", gray(116)); }
    let x = left + 2;
    frame.buffer.set_stringn(x, y, path::base(selection.selected), w - x, gray(245).bold());
    var line = 1;
    for text in split(index.preview[..], '\n') {
        if line >= rows { break; }
        frame.buffer.set_string(x, y + line, str("  ", line, " "), gray(117));
        frame.buffer.set_stringn(x + 4, y + line, text, w - x - 5, gray(190));
        line++;
    }
}
