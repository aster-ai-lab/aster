namespace tui;
import std;
import math;
import os;
import ktui;
import .editor;
import text.unicode;

struct ClickArea { x: i64 = 0, y: i64 = -1, width: i64 = 0 }

fn hit(area: ClickArea, x: i64, y: i64) -> bool {
    return y == area.y && x >= area.x && x < area.x + area.width;
}

struct TurnTargets {
    send: ClickArea = ClickArea { .. },
    immediate: ClickArea = ClickArea { .. },
    newline: ClickArea = ClickArea { .. },
    cancel: ClickArea = ClickArea { .. },
    mode: ClickArea = ClickArea { .. },
    commands: ClickArea = ClickArea { .. },
    shortcuts: ClickArea = ClickArea { .. },
    context: ClickArea = ClickArea { .. },
    follow: ClickArea = ClickArea { .. },
    gutter: i64 = -1,
    track_top: i64 = 0,
    track_end: i64 = 0,
}

fn base_color() -> ktui::Color { return ktui::Color.Rgb { r: 17, g: 17, b: 18 }; }
fn gray(level: u8) -> ktui::Style {
    return ktui::styled(ktui::Color.Rgb { r: level, g: level, b: level });
}

// Display-only abbreviation. Retain the last two components and leading dots.
fn welcome_location(directory: const u8[:]) -> u8[>..] {
    var canonical: u8[>..] = [];
    if !realpath(directory, canonical) { return str(directory); }
    var display: u8[>..] = [];
    var system: u8[>..] = [];
    let windows = host_os(system) && system[..] == "windows";
    let sep: u8 = if windows { '\\' } else { '/' };
    var home: u8[>..] = [];
    var start = 0;
    if env(if windows { "USERPROFILE" } else { "HOME" }, home) && home.len > 0 &&
        starts_with(canonical[..], home[..]) && (home.len == canonical.len || canonical[home.len] == sep) {
        display.push('~');
        start = home.len;
    } else if windows && canonical.len >= 2 && canonical[1] == ':' {
        display.append(canonical[..2]);
        start = 2;
    }
    let parts = split(canonical[start..], sep);
    let unc = windows && starts_with(canonical[..], "\\\\");
    for part, i in parts {
        if i > 0 { display.push(sep); }
        var end = 0;
        while end < part.len && part[end] == '.' { end++; }
        if i + 2 < parts.len && end < part.len && (!unc || i >= 4) {
            let next, _ = ktui::next_grapheme(part, end);
            display.append(part[..next]);
        } else { display.append(part); }
    }
    return display;
}

struct WelcomeMenu {
    selected: i64 = -1,
    x: i64 = 0,
    y: i64 = 0,
    width: i64 = 0,
    first: i64 = 0,
    rows: i64 = 0,
}

fn render_welcome(frame: ktui::Frame&, menu: WelcomeMenu&, targets: TurnTargets&, location: const u8[:], version: const u8[:],
                  model: const u8[:], draft: const Editor&, tick: i64, dense: bool, multiline: bool) {
    let area = frame.area();
    let w = area.width as i64;
    let h = area.height as i64;
    let top = area.y as i64;
    let bottom = top + h;
    let compact = dense || h <= 20;
    let typing = draft.text.len > 0;
    let margin = if compact || typing { 1 } else { 2 };
    let width = w - 2 * margin;
    frame.buffer.set_stringn(margin, if typing { top } else { top + 1 }, location, width,
                             if typing { gray(200) } else { gray(88) });
    let padding = if dense || (typing && h <= 16) { 0 } else { 1 };
    let status = bottom - (if typing { 2 } else { 4 });
    let prompt = status - padding - 1;
    if typing {
        prompt_hints(frame.buffer, targets, w, bottom - 1, trim(draft.text[..]).len > 0, false, multiline);
    } else { welcome_content(frame.buffer, menu, w, top + 2, h - 3, margin, version, tick); }
    frame.buffer.set_style(ktui::rect(margin, status, width, 1), gray(245));
    if typing { frame.buffer.set_stringn(margin, status, "Σ 0 tokens", width, gray(127)); }
    frame.buffer.set_stringn(max(margin, w - margin - 1 - ktui::string_width(model)), status,
                             model, width - 1, gray(127));
    frame.buffer.set_style(ktui::rect(margin, prompt - padding, width, 2 * padding + 1),
                           gray(245).bg(ktui::Color.Rgb { r: 36, g: 36, b: 36 }));
    frame.buffer.set_string(margin + 1, prompt, "→ ", gray(200));
    var cursor = margin + 3;
    if !typing {
        frame.buffer.set_stringn(cursor + 1, prompt, if multiline { "Type a message... (Shift+Enter: send)" }
            else { "Type a message... (/goal · @file · /)" }, width - 5, gray(108));
    } else {
        var start = 0;
        for byte, i in draft.text[..draft.cursor] { if byte == 10 { start = i + 1; } }
        var cells = ktui::string_width(draft.text[start..draft.cursor]);
        while cells >= width - 3 && start < draft.cursor {
            let next, count = ktui::next_grapheme(draft.text, start);
            start = next;
            cells -= count;
        }
        var end = draft.cursor;
        while end < draft.text.len && draft.text[end] != 10 { end++; }
        frame.buffer.set_stringn(cursor, prompt, draft.text[start..end], width - 3, gray(245));
        cursor += cells;
    }
    frame.set_cursor_position(ktui::Position { x: cursor as u16, y: prompt as u16 });
}

fn prompt_hints(buf: ktui::Buffer&, targets: TurnTargets&, width: i64, y: i64, typing: bool, active: bool, multiline: bool) {
    var system: u8[>..] = [];
    let newline = if multiline { "Enter" } else if host_os(system) && system[..] == "darwin" { "Opt+Enter" } else { "Alt+Enter" };
    let commands_first = !typing && width >= 80;
    let keys: const u8[:][7] = [if multiline { "Shift+Enter" } else { "Enter" }, "Ctrl+Enter", newline,
        "Shift+Tab", if commands_first { "Ctrl+p" } else { "Ctrl+c" }, if commands_first { "Ctrl+c" } else { "Ctrl+p" }, "Ctrl+x"];
    let labels: const u8[:][7] = [if active { ":queue" } else { ":send" }, ":send now", ":newline", ":mode",
        if commands_first { ":commands" } else { ":cancel" }, if commands_first { ":cancel" } else { ":commands" }, ":shortcuts"];
    let limit = if width >= 110 { 6 } else if width >= 80 { 4 } else { 2 };
    buf.set_style(ktui::rect(1, y, width - 2, 1), gray(108));
    var x = 1;
    var visible = 0;
    for key, i in keys {
        if (i < 3 && !typing) || (i == 1 && !active) || (key == "Ctrl+c" && !active) { continue; }
        // The shortcuts entry follows the budgeted hints and still has to fit.
        if visible >= limit && i != 6 { continue; }
        let gap = if visible > 0 { 5 } else { 0 };
        if x + gap + key.len + labels[i].len > width - 1 { break; }
        if gap > 0 { x = buf.set_string(x, y, "  │  ", gray(108).dim()); }
        let start = x;
        x = buf.set_string(x, y, key, gray(200).bold());
        x = buf.set_string(x, y, labels[i], gray(108));
        let area = ClickArea { x: start, y: y, width: x - start };
        if i == 0 { targets.send = area; }
        else if i == 1 { targets.immediate = area; }
        else if i == 2 { targets.newline = area; }
        else if i == 3 { targets.mode = area; }
        else if i == 6 { targets.shortcuts = area; }
        else if key == "Ctrl+c" { targets.cancel = area; }
        else { targets.commands = area; }
        visible++;
    }
}

fn welcome_content(buf: ktui::Buffer&, menu: WelcomeMenu&, w: i64, y: i64, h: i64, margin: i64,
                   version: const u8[:], tick: i64) {
    let full = embed_file("../../../crates/terminal/crates/codegen/aster-pager/assets/logo/aster.txt");
    let small = embed_file("../../../crates/terminal/crates/codegen/aster-pager/assets/logo/aster-small.txt");
    let full_w, full_h = art_size(full);
    let small_w, small_h = art_size(small);
    let box_h = full_h + 4;
    let hero = w >= 90 && h >= box_h + 7;
    var menu_w = min(51, w);
    var menu_x = (w - menu_w + 1) / 2;
    var menu_y = y;
    var title_x = max(0, w - margin - 7 - ktui::string_width(version));
    var title_y = y + h - 1;
    if hero {
        let box_w = min(min(full_w + 8 + 56 + 2, 120), w - 6);
        let left = (w - box_w + 1) / 2;
        let top = y + (h - box_h - 6) / 3;
        let border = ktui::styled(ktui::Color.Rgb { r: 49, g: 49, b: 50 });
        var rule: u8[>..] = [];
        for _ in (box_w - 2) { rule.append("─"); }
        buf.set_string(left, top, str("╭", rule[..], "╮"), border);
        buf.set_string(left, top + box_h - 1, str("╰", rule[..], "╯"), border);
        for row in 1..(box_h - 1) {
            buf.set_string(left, top + row, "│", border);
            buf.set_string(left + box_w - 1, top + row, "│", border);
        }
        draw_logo(buf, left + 5, top + 2, full, full_w, full_h, tick);
        title_x = left + 1 + full_w + 8;
        title_y = top + 2;
        buf.set_string(title_x, title_y + 1, "Describe your task", gray(108));
        menu_x = title_x;
        menu_y = title_y + 3;
        menu_w = left + box_w - 3 - menu_x;
    } else {
        let large = h >= 26 && w >= full_w;
        let visible = h >= 20 && w >= small_w;
        let cols = if large { full_w } else { small_w };
        let rows = if large { full_h } else if visible { small_h } else { 0 };
        let top = y + max(0, (h - rows - 1 - 4 - 6) / 3);
        if visible { draw_logo(buf, (w - cols) / 2, top, if large { full } else { small }, cols, rows, tick); }
        menu_y = top + rows + 1;
    }
    buf.set_string(title_x, title_y, "Aster  ", gray(245).bold());
    buf.set_string(title_x + 7, title_y, version, gray(108));
    let labels: const u8[:][4] = ["New worktree", "Resume session", "Changelog", "Quit"];
    let keys: const u8[:][4] = ["ctrl+w", "ctrl+r", "", "ctrl+q"];
    menu.x = menu_x;
    menu.y = menu_y;
    menu.width = menu_w;
    let page = clamp(y + h - 6 - menu_y, 1, labels.len);
    menu.first = max(0, menu.selected) / page * page;
    menu.rows = min(page, labels.len - menu.first);
    for row in menu.rows {
        let i = menu.first + row;
        let pos = menu_y + row;
        if i == menu.selected {
            buf.set_style(ktui::rect(menu_x, pos, menu_w, 1), ktui::style().bg(ktui::Color.Rgb { r: 36, g: 36, b: 36 }));
        }
        let key = if keys[i].len + 5 <= menu_w { keys[i] } else { "" };
        let budget = menu_w - key.len - (if key.len > 0 { 1 } else { 0 });
        let label = labels[i];
        if label.len > budget {
            buf.set_string(menu_x, pos, str(label[..budget - 1], "…"), gray(245).bold());
        } else { buf.set_string(menu_x, pos, label, gray(245).bold()); }
        if key.len > 0 { buf.set_string(menu_x + menu_w - key.len, pos, key, gray(120)); }
    }
}

fn art_size(art: const u8[:]) -> i64, i64 {
    var width = 0;
    var height = 0;
    for line in split(art, '\n') {
        if line.len == 0 { continue; }
        width = max(width, line.len);
        height++;
    }
    return width, height;
}

struct OrbitCell { glyph: u8 = 0, opacity: f32 = 0.0 }

fn draw_logo(buf: ktui::Buffer&, x: i64, y: i64, art: const u8[:], cols: i64, rows: i64, tick: i64) {
    let frame = (tick % 96) as f32;
    let tau = TAU as f32;
    let phase = frame / 96.0 * tau;
    let cx = ((cols - 1) as f32) / 2.0;
    let cy = ((rows - 1) as f32) / 2.0;
    let tilt = -0.19 + 0.10 * sin(phase);
    let depth = cy * (0.35 + 0.12 * cos(phase));
    var cells: OrbitCell[>..] = [];
    for _ in (cols * rows) { cells.push(OrbitCell { .. }); }
    // Back half of the orbit, then the star, then the foreground comet.
    for layer in 2 {
        for step in 192 {
            let angle = step / 192.0 * tau;
            if (sin(angle) > 0.0) != (layer == 1) { continue; }
            let dx = (cx - 1.0) * cos(angle);
            let col = round(cx + dx) as i64;
            let row = clamp(round(cy + depth * sin(angle) + tilt * dx) as i64, 0, rows - 1);
            let index = row * cols + col;
            var distance = phase - angle;
            if distance < 0.0 { distance += tau; }
            let trail: f32 = max(0.0, 1.0 - distance / 0.9);
            let opacity: f32 = 0.10 + 0.85 * trail * trail;
            let old = cells[index].glyph;
            if layer == 1 && trail < 0.65 && (old == '+' || old == '*' || old == '#' || old == '@') { continue; }
            if old == 0 || opacity > cells[index].opacity {
                let glyph: u8 = if trail > 0.9 { 'o' } else if trail > 0.55 { '*' }
                    else if layer == 1 { ':' } else { '.' };
                cells[index] = OrbitCell { glyph: glyph, opacity: opacity };
            }
        }
        if layer == 0 {
            let secs = frame / 12.0;
            let band = -0.38 + min((secs % 4.0) / 4.0 / 0.32, 1.0) * 1.76;
            let pulse = 0.06 * (0.5 - 0.5 * cos(tau * secs / 4.0));
            var row = 0;
            for line in split(art, '\n') {
                if line.len == 0 { continue; }
                for ch, col in line {
                    if ch != '+' && ch != '*' && ch != '#' { continue; }
                    let diag = ((col + rows - 1 - row) as f32) / (cols + rows);
                    let d = abs(diag - band);
                    let shine: f32 = if d < 0.38 { 0.5 * (1.0 + cos(PI * d / 0.38)) } else { 0.0 };
                    let opacity: f32 = pulse + 0.33 * shine;
                    let glyph: u8 = if ch == '#' && opacity > 0.25 { '@' }
                        else if ch == '*' && opacity > 0.25 { '#' } else { ch };
                    cells[row * cols + col] = OrbitCell { glyph: glyph, opacity: opacity };
                }
                row++;
            }
        }
    }
    for cell, i in cells {
        let ch = cell.glyph;
        if ch == 0 { continue; }
        let text = [ch];
        let color: u8 = if ch == '@' || ch == '#' || ch == '*' || ch == '+' { 245 }
            else { round(200.0 + 45.0 * cell.opacity) as u8 };
        buf.set_string(x + i % cols, y + i / cols, text[..], gray(color));
    }
}

struct WorktreeDialog {
    opened: bool = false,
    label: u8[..100] = "",
    cursor: i64 = 0,
}

fn worktree_paste(dialog: WorktreeDialog&, text: const u8[:]) {
    var input: u8[>..] = [];
    var offset = 0;
    var cp: u32 = 0;
    var size = 0;
    while offset < text.len && input.len + dialog.label.len < 100 {
        if !unicode::decode_rune(text, offset, cp, size) { return; }
        if cp != 10 && cp != 13 {
            if input.len + size + dialog.label.len > 100 { break; }
            input.append(text[offset..offset + size]);
        }
        offset += size;
    }
    var edit = Editor { cursor: dialog.cursor, .. };
    edit.text.append(dialog.label[..]);
    if edit_insert(edit, input) {
        dialog.label = edit.text[..];
        dialog.cursor = edit.cursor;
    }
}

fn worktree_key(dialog: WorktreeDialog&, key: ktui::KeyEvent) -> bool {
    let code = key.code;
    if code == ktui::KeyCode.Esc || ((key.modifiers & ktui::CONTROL) != 0 &&
        (key.modifiers & ktui::ALT) == 0 && (code.is_char('c') || code.is_char('d') || code.is_char('q'))) {
        dialog = WorktreeDialog { .. };
        return false;
    }
    if code == ktui::KeyCode.Enter { return key.modifiers == 0 && key.kind == ktui::KeyEventKind.Press; }
    var edit = Editor { cursor: dialog.cursor, .. };
    edit.text.append(dialog.label[..]);
    var note: u8[..128] = "";
    editor_key(edit, key, note);
    if edit.text.len <= 100 {
        dialog.label = edit.text[..];
        dialog.cursor = edit.cursor;
    }
    return false;
}

fn render_worktree(frame: ktui::Frame&, dialog: const WorktreeDialog&) {
    let area = frame.area();
    let w = area.width as i64;
    let h = area.height as i64;
    if w < 20 || h < 5 {
        frame.buffer.set_stringn(0, area.y, "[Esc] to close", w, gray(200));
        return;
    }
    let prefix = "Name (optional): ";
    let width = min(w - 4, max(50, prefix.len + ktui::string_width(dialog.label[..]) + 5));
    let x = (w - width) / 2;
    let y = area.y as i64 + (h - 5) / 2;
    let inner = width - 4;
    let bg = ktui::Color.Rgb { r: 36, g: 36, b: 36 };
    var rule = str("");
    for _ in (width - 2) { rule.append("─"); }
    frame.buffer.set_string(x, y, str("╭", rule[..], "╮"), gray(108).bg(bg));
    frame.buffer.set_string(x, y + 4, str("╰", rule[..], "╯"), gray(108).bg(bg));
    var spaces = str("");
    for _ in (width - 2) { spaces.push(' '); }
    for row in 1..4 { frame.buffer.set_string(x, y + row, str("│", spaces[..], "│"), gray(108).bg(bg)); }
    frame.buffer.set_stringn(x + 2, y + 1, "New Worktree", inner, gray(245).bold());
    frame.buffer.set_stringn(x + 2, y + 2, prefix, inner, gray(120));
    let room = inner - prefix.len;
    if room > 0 {
        var start = 0;
        var cells = ktui::string_width(dialog.label[..dialog.cursor]);
        while start < dialog.cursor && cells >= room {
            let next, count = ktui::next_grapheme(dialog.label[..], start);
            cells -= count;
            start = next;
        }
        let left = x + 2 + prefix.len;
        frame.buffer.set_stringn(left, y + 2, dialog.label[start..], room, gray(245));
        frame.buffer.set_style(ktui::rect(left + cells, y + 2, 1, 1), gray(36).bg(ktui::Color.Rgb { r: 245, g: 245, b: 245 }));
    }
    frame.buffer.set_stringn(x + 2, y + 3, "enter = create   esc = cancel", inner, gray(108));
}
