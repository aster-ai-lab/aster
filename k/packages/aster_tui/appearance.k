namespace tui;
import std;
import ktui;
import .welcome;
import .turn;

struct SettingsLayout {
    minimal: bool = false,
    compact: bool = false,
    top: i64 = 0,
    count: i64 = 0,
    prev: ClickArea = ClickArea { .. },
    next: ClickArea = ClickArea { .. },
    close: ClickArea = ClickArea { .. },
}

fn setting_at(layout: SettingsLayout, index: i64) -> i64 {
    if !layout.compact { return index; }
    let order: i64[9] = [2, 8, 0, 1, 3, 4, 5, 6, 7];
    return order[index];
}

enum Theme { Dark, Light, Contrast }

fn theme_index(theme: Theme) -> i64 {
    return if theme == .Light { 1 } else if theme == .Contrast { 2 } else { 0 };
}

fn theme_name(index: i64) -> const u8[:] {
    return if index == 1 { "Light" } else if index == 2 { "High contrast" } else { "Dark" };
}

fn palette_color(original: ktui::Color, dark: bool, background: bool) -> ktui::Color {
    var level: i64 = if background { 17 } else { 245 };
    match original {
        Rgb c => { level = (c.r as i64 + c.g + c.b) / 3; },
        DarkGray => { level = 112; },
        _ => {},
    }
    if dark {
        if background {
            if level <= 20 { return ktui::Color.Rgb { r: 0, g: 0, b: 0 }; }
            return ktui::Color.Rgb { r: 25, g: 49, b: 81 };
        }
        if level < 155 { return ktui::Color.Rgb { r: 130, g: 226, b: 255 }; }
        return ktui::Color.Rgb { r: 255, g: 255, b: 255 };
    }
    if background {
        if level <= 20 { return ktui::Color.Rgb { r: 249, g: 249, b: 245 }; }
        return ktui::Color.Rgb { r: 224, g: 234, b: 244 };
    }
    if level < 155 { return ktui::Color.Rgb { r: 79, g: 89, b: 109 }; }
    if level < 220 { return ktui::Color.Rgb { r: 32, g: 62, b: 87 }; }
    return ktui::Color.Rgb { r: 16, g: 22, b: 30 };
}

// Apply the selected palette after widgets finish composing their text and styles.
fn apply_palette(buf: ktui::Buffer&, theme: Theme) {
    if theme == .Dark { return; }
    let count = (buf.area.width as i64) * buf.area.height;
    for i in min(count, buf.content.len) {
        let style = buf.content[i].style;
        buf.content[i].style = style.fg(palette_color(style.fg, theme == .Contrast, false))
                                     .bg(palette_color(style.bg, theme == .Contrast, true));
    }
}

fn render_options(frame: ktui::Frame&, title: const u8[:], choices: const u8[:][:], selected: i64) {
    let area = frame.area();
    let width = area.width as i64;
    let top = area.y as i64;
    let height = area.height as i64;
    if width < 5 || height < 3 { frame.render_widget("Esc"); return; }
    frame.buffer.set_stringn(0, top, title, width, gray(245).bold());
    let rows = height - 2;
    let first = max(0, min(selected - rows / 2, choices.len - rows));
    for i in first..min(first + rows, choices.len) {
        let y = top + i - first + 1;
        let active = selected == i;
        let color = if active { gray(245).bold() } else { gray(180) };
        frame.buffer.set_stringn(0, y, if active { "› " } else { "  " }, 2, color);
        frame.buffer.set_stringn(2, y, choices[i], width - 2, color);
    }
    frame.buffer.set_stringn(0, top + height - 1, "Esc close   ↑↓ select   Enter apply", width, gray(200));
}

fn render_burst(frame: ktui::Frame&, tick: i64) {
    let w = frame.area().width as i64;
    let h = frame.area().height as i64;
    let y = frame.area().y as i64;
    if w < 8 || h < 4 { frame.render_widget("Esc"); return; }
    let radius = max(2, min(w / 4, h / 2));
    let dx: i64[8] = [0, 1, 2, 1, 0, -1, -2, -1];
    let dy: i64[8] = [-1, -1, 0, 1, 1, 1, 0, -1];
    for trail in 3 {
        let distance = 1 + (tick + trail * 3) % radius;
        for i in 8 {
            let x = w / 2 + dx[i] * distance;
            let row = h / 2 + dy[i] * distance;
            if x >= 0 && x < w && row > 0 && row < h - 1 {
                frame.buffer.set_stringn(x, y + row, if trail == 0 { "*" } else { "." }, 1,
                    if trail == 0 { gray(245).bold() } else { gray(135) });
            }
        }
    }
    frame.buffer.set_stringn(w / 2 - 3, y + h / 2, "GBOOM!", 6, gray(245).bold());
    frame.buffer.set_stringn(0, y + h - 1, "Esc close", w, gray(180));
}
