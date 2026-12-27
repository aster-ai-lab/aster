namespace tui;
import std;
import math;
import os;
import ktui;
import .editor;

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

fn render_welcome(frame: ktui::Frame&, location: const u8[:], version: const u8[:],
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
        draft_hints(frame.buffer, w, bottom - 1, compact, false, multiline);
        if !compact && h <= 28 {
            let y = prompt - 3;
            frame.buffer.set_style(ktui::rect(1, y, width, 1), gray(245));
            frame.buffer.set_string(1, y, " ", ktui::styled(base_color()));
            let next = frame.buffer.set_stringn(2, y, "Tight on space? Try ", width - 1, gray(108));
            frame.buffer.set_stringn(next, y, "/minimal", w - next - 1, gray(200).bold());
        }
    } else { welcome_content(frame.buffer, w, top + 2, h - 3, margin, version, tick); }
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
            else { "Type a message... (/help · /session-info)" }, width - 5, gray(108));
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

fn draft_hints(buf: ktui::Buffer&, width: i64, y: i64, compact: bool, active: bool, multiline: bool) {
    var system: u8[>..] = [];
    let newline = if multiline { "Enter" } else if host_os(system) && system[..] == "darwin" { "Opt+Enter" } else { "Alt+Enter" };
    let keys: const u8[:][5] = [if multiline { "Shift+Enter" } else { "Enter" }, if active { "Ctrl+Enter" } else { "Ctrl+c" },
                                newline, if active { "Ctrl+c" } else { "Ctrl+p" }, "Ctrl+x"];
    let labels: const u8[:][5] = [if active { ":queue" } else { ":send" },
                                  if active { ":send now" } else { ":clear" }, ":newline",
                                  if active { ":clear" } else { ":commands" }, ":shortcuts"];
    buf.set_style(ktui::rect(1, y, width - 2, 1), gray(108));
    var x = 1;
    for key, i in keys {
        if (compact && i >= 2) || (active && i == 4) { break; }
        let gap = if i > 0 { 5 } else { 0 };
        if x + gap + key.len + labels[i].len >= width { break; }
        if gap > 0 { x = buf.set_string(x, y, "  │  ", gray(108).dim()); }
        x = buf.set_string(x, y, key, gray(200).bold());
        x = buf.set_string(x, y, labels[i], gray(108));
    }
}

fn welcome_content(buf: ktui::Buffer&, w: i64, y: i64, h: i64, margin: i64,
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
    let labels: const u8[:][4] = ["New session", "Session info", "Minimal mode", "Quit"];
    let keys: const u8[:][4] = ["/new", "/session-info", "/minimal", "ctrl+q"];
    for label, i in labels {
        if menu_y + i >= y + h - 6 { break; }
        buf.set_stringn(menu_x, menu_y + i, label, menu_w, gray(245).bold());
        if keys[i].len > 0 && label.len + keys[i].len < menu_w {
            buf.set_string(menu_x + menu_w - keys[i].len, menu_y + i, keys[i], gray(120));
        }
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
