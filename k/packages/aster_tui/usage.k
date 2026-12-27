namespace tui;
import std;
import ktui;
import .turn;
import .welcome;
import .editor;
import .exchange;

struct UsagePanel {
    tab: i64 = 2,
    scroll: i64 = 0,
    first: i64 = 0,
    count: i64 = 0,
    rows: i64 = 1,
    top: i64 = 0,
    left: i64 = 0,
    width: i64 = 0,
    anchor: i64 = -1,
    drag: i64 = -1,
    advance: ClickArea = ClickArea { .. },
    close: ClickArea = ClickArea { .. },
    header: ClickArea = ClickArea { .. },
    context: ClickArea = ClickArea { .. },
    limit: ClickArea = ClickArea { .. },
    session: ClickArea = ClickArea { .. },
    text: u8[>..] = [],
}

fn usage_label(tab: i64) -> const u8[:] {
    return if tab == 0 { "Context usage" } else if tab == 1 { "Usage limit" } else { "Session info" };
}

fn usage_tab(panel: UsagePanel&, tab: i64) {
    panel.tab = (tab + 3) % 3;
    panel.scroll = 0;
    panel.anchor = -1;
    panel.drag = -1;
    panel.text.clear();
}

fn usage_scroll(panel: UsagePanel&, delta: i64) {
    panel.scroll = min(max(0, panel.scroll + delta), max(0, panel.count - panel.rows));
}

fn usage_key(panel: UsagePanel&, key: ktui::KeyEvent, id: const u8[:], note: u8[..128]&) -> bool {
    let code = key.code;
    if code == ktui::KeyCode.Esc || (key.modifiers == ktui::CONTROL && code.is_char('c')) { return false; }
    if key.modifiers != 0 && key.modifiers != ktui::SHIFT { return true; }
    if code == ktui::KeyCode.BackTab || code == ktui::KeyCode.Left || code.is_char('h') ||
       (code == ktui::KeyCode.Tab && key.modifiers == ktui::SHIFT) { usage_tab(panel, panel.tab - 1); }
    else if code == ktui::KeyCode.Tab || code == ktui::KeyCode.Right || code.is_char('l') { usage_tab(panel, panel.tab + 1); }
    else if code.is_char('1') { usage_tab(panel, 0); }
    else if code.is_char('2') { usage_tab(panel, 1); }
    else if code.is_char('3') { usage_tab(panel, 2); }
    else if code == ktui::KeyCode.Up || code.is_char('k') { usage_scroll(panel, -1); }
    else if code == ktui::KeyCode.Down || code.is_char('j') { usage_scroll(panel, 1); }
    else if code == ktui::KeyCode.PageDown { usage_scroll(panel, min(10, panel.rows)); }
    else if code == ktui::KeyCode.PageUp { usage_scroll(panel, -min(10, panel.rows)); }
    else if code == ktui::KeyCode.Home { panel.scroll = 0; }
    else if code == ktui::KeyCode.End || code.is_char('G') { usage_scroll(panel, panel.count); }
    else if code.is_char('c') && id.len > 0 { note = save_text(id, "", ""); }
    else if code.is_char('y') && panel.tab == 2 && panel.text.len > 0 { note = save_text(panel.text, "", ""); }
    return true;
}

fn usage_offset(panel: const UsagePanel&, x: i64, y: i64) -> i64 {
    if panel.tab != 2 || y < panel.top || y >= panel.top + panel.rows || panel.text.len == 0 { return -1; }
    var at = panel.first;
    for _ in (y - panel.top) {
        let end = line_end(panel.text, at);
        if end >= panel.text.len { return -1; }
        at = end + 1;
    }
    var col = panel.left;
    while at < panel.text.len && panel.text[at] != '\n' {
        let next, width = ktui::next_grapheme(panel.text, at);
        if col + width > x { break; }
        at = next;
        col += width;
    }
    return at;
}

fn usage_mouse(panel: UsagePanel&, kind: ktui::MouseEventKind, x: i64, y: i64, note: u8[..128]&) -> bool {
    if kind == ktui::MouseEventKind.ScrollUp { usage_scroll(panel, -1); }
    else if kind == ktui::MouseEventKind.ScrollDown { usage_scroll(panel, 1); }
    else if kind == ktui::MouseEventKind.Down {
        panel.anchor = -1;
        panel.drag = -1;
        if hit(panel.close, x, y) { return false; }
        if hit(panel.advance, x, y) || hit(panel.header, x, y) { usage_tab(panel, panel.tab + 1); }
        else if hit(panel.context, x, y) { usage_tab(panel, 0); }
        else if hit(panel.limit, x, y) { usage_tab(panel, 1); }
        else if hit(panel.session, x, y) { usage_tab(panel, 2); }
        else { panel.anchor = usage_offset(panel, x, y); }
    } else if kind == ktui::MouseEventKind.Drag && panel.anchor >= 0 {
        let at = usage_offset(panel, x, y);
        if at >= 0 { panel.drag = at; }
    } else if kind == ktui::MouseEventKind.Up && panel.anchor >= 0 {
        let at = usage_offset(panel, x, y);
        let last = if at < 0 { panel.drag } else { at };
        let first = panel.anchor;
        panel.anchor = -1;
        panel.drag = -1;
        if last < 0 { return true; }
        if first == last {
            let row = panel.text[line_start(panel.text, first)..line_end(panel.text, first)];
            let sep = find(row, ": ");
            if sep >= 0 && sep + 2 < row.len { note = save_text(row[sep + 2..], "", ""); }
        } else {
            let start = min(first, last);
            var end = max(first, last);
            if end < panel.text.len && panel.text[end] != '\n' {
                let next, _ = ktui::next_grapheme(panel.text, end);
                end = next;
            }
            note = save_text(panel.text[start..end], "", "");
        }
    }
    return true;
}

fn usage_button(buf: ktui::Buffer&, x: i64, y: i64, width: i64, label: const u8[:], active: bool) -> ClickArea {
    let right = buf.set_stringn(x, y, label, max(0, width - x), if active { gray(245).bold() } else { gray(172) });
    return ClickArea { x: x, y: y, width: right - x };
}

fn render_usage(frame: ktui::Frame&, panel: UsagePanel&, info: const u8[:], context: const u8[:], tokens: i64) {
    let area = frame.area();
    let h = area.height as i64;
    let w = area.width as i64;
    let top = area.y as i64;
    panel.header = ClickArea { .. };
    panel.context = ClickArea { .. };
    panel.session = ClickArea { .. };
    panel.limit = ClickArea { .. };
    panel.close = ClickArea { .. };
    panel.advance = ClickArea { .. };
    panel.rows = 0;
    if h < 5 || w < 12 { frame.render_widget(usage_label(panel.tab), area); return; }
    let compact = w < 55 || h < 10;
    let title = if panel.tab == 2 { "Session Info" } else { "Usage" };
    frame.buffer.set_stringn(1, top, title, w - 2, gray(245).bold());
    if compact {
        let label = str(if panel.tab == 2 { "↑  " } else if panel.tab == 0 { "↓  " } else { "↕  " }, usage_label(panel.tab));
        panel.header = usage_button(frame.buffer, 1, top + 1, w, label, true);
    } else {
        panel.context = usage_button(frame.buffer, 2, top + 2, w, usage_label(0), panel.tab == 0);
        panel.limit = usage_button(frame.buffer, 19, top + 2, w, usage_label(1), panel.tab == 1);
        panel.session = usage_button(frame.buffer, 34, top + 2, w, usage_label(2), panel.tab == 2);
        if panel.tab == 2 { frame.buffer.set_stringn(15, top, "click or drag to copy", w - 16, gray(148)); }
    }
    if panel.tab == 2 { panel.text = str(info); }
    else if panel.tab == 1 { panel.text = str("Session tokens: ", tokens, "\nUsage limit unavailable."); }
    else { panel.text = if context.len == 0 { str("Context usage unavailable.") } else { str(context) }; }
    panel.count = 1;
    for c in panel.text { if c == '\n' { panel.count++; } }
    panel.rows = max(1, h - 7);
    panel.top = top + (if h <= 6 { 2 } else if compact { 3 } else { 4 });
    panel.left = if compact { 1 } else { 2 };
    panel.width = w - panel.left - 1;
    usage_scroll(panel, 0);
    var start = 0;
    for _ in panel.scroll { start = line_end(panel.text, start) + 1; }
    panel.first = start;
    for row in min(panel.rows, panel.count - panel.scroll) {
        let end = line_end(panel.text, start);
        let y = panel.top + row;
        let text = panel.text[start..end];
        frame.buffer.set_stringn(panel.left, y, text, panel.width, gray(215));
        if panel.anchor >= 0 && panel.drag >= 0 {
            let lo = max(start, min(panel.anchor, panel.drag));
            let hi = min(end, max(panel.anchor, panel.drag));
            if lo <= hi && lo < end {
                let x = panel.left + ktui::string_width(panel.text[start..lo]);
                var cut = hi;
                if cut < end { let next, _ = ktui::next_grapheme(panel.text, cut); cut = next; }
                if x < w - 1 { frame.buffer.set_stringn(x, y, panel.text[lo..cut], w - x - 1, gray(250).bg(ktui::Color.DarkGray)); }
            }
        }
        start = end + 1;
    }
    let foot = top + h - 1;
    panel.advance = usage_button(frame.buffer, 1, foot, w, if compact { "Tab" } else { "Tab switch" }, false);
    panel.close = usage_button(frame.buffer, if compact { 6 } else { 15 }, foot, w, "Esc close", false);
    if !compact && panel.tab == 2 { frame.buffer.set_stringn(29, foot, "c copy ID    y copy all", w - 30, gray(172)); }
}
