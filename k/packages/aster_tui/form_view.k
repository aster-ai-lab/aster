namespace tui;
import std;
import ktui;
import .form;
import .welcome;

fn form_mouse(card: FormCard&, kind: ktui::MouseEventKind, x: i64, y: i64) -> FormAction {
    if kind == ktui::MouseEventKind.ScrollUp { card.scroll = max(0, card.scroll - 1); }
    if kind == ktui::MouseEventKind.ScrollDown { card.scroll = min(card.fields.len - 1, card.scroll + 1); }
    if kind != ktui::MouseEventKind.Down || x < 2 { return .Keep; }
    if card.actions_y >= 0 && (y == card.actions_y || y == card.actions_y + 1) {
        card.parked = false;
        card.editing = false;
        card.focus = card.fields.len + y - card.actions_y;
        return if y == card.actions_y { FormAction.Accept } else { FormAction.Decline };
    }
    var i = 0;
    while i < card.fields.len {
        if y == card.fields[i].row {
            card.parked = false;
            card.focus = i;
            card.editing = text_field(card.fields[i]);
            if !card.editing { toggle_field(card.fields[i]); }
            break;
        }
        i++;
    }
    return .Keep;
}

fn form_row(buf: ktui::Buffer&, card: const FormCard&, data: const u8[:], index: i64, y: i64, x: i64, width: i64, column: i64) {
    let field = card.fields[index];
    let selected = !card.parked && index == card.focus;
    let active = selected && !card.editing;
    let tone = if active { gray(245).bold().bg(ktui::Color.Rgb { r: 43, g: 43, b: 46 }) } else { gray(200) };
    let prefix = if index < 10 { str((index + 1) % 10, " ") } else { str("  ") };
    let required = if !field.required { "" } else if 13 + ktui::string_width(field.label) < column { " (required)" } else { "*" };
    let label = str(prefix[..], field.label[..]);
    let gap = max(0, column - required.len - 1);
    if active { buf.set_style(ktui::rect(x, y, width, 1), tone); }
    let after = buf.set_stringn(x, y, label, gap, tone);
    buf.set_stringn(after, y, required, max(0, x + column - after), gray(170));
    var text: u8[>..] = [];
    if field.kind == .Toggle { text.append(if field.checked { "[x]" } else { "[ ]" }); }
    else if field.kind == .Choice {
        if field.selected >= 0 { text = form_text(form_choice(data, field), 128); }
        else { text.append("(select)"); }
    } else {
        text.append(field.draft[..]);
        if selected && card.editing { text.append("▌"); }
    }
    buf.set_stringn(x + column, y, text, min(40, max(0, width - column)), tone);
}

fn render_form(frame: ktui::Frame&, card: FormCard&, data: const u8[:]) -> i64 {
    let area = frame.area();
    let w = area.width as i64;
    let top = area.y as i64;
    let h = area.height as i64;
    let bottom = top + h;
    let left = if w >= 16 { 4 } else { 1 };
    let width = max(1, w - left - 2);
    card.actions_y = -1;
    if w < 5 || h < 4 { frame.render_widget("Aster"); return top; }
    var column = 0;
    var need = 0;
    var i = 0;
    while i < card.fields.len {
        card.fields[i].row = -1;
        let field = card.fields[i];
        column = max(column, 4 + ktui::string_width(field.label) + (if field.required { 11 } else { 0 }));
        need += if field.error.len > 0 { 2 } else { 1 };
        i++;
    }
    column = max(1, min(min(column, 36), width - 4));
    let message = ktui::paragraph(data[card.message_at..]).with_wrap();
    let lines = if h >= 7 { min(min(3, h - 6), max(1, message.line_count(width))) } else { 0 };
    let full = h >= 14;
    let padding = if full { 1 } else { 0 };
    let actions = bottom - 3 - padding;
    let end = actions - padding;
    let body = max(1, min(need, h - 3 - 2 * padding - lines - (if full { 4 } else { 0 })));
    let first = end - body;
    let start = max(top, first - 4 * padding - lines);
    if full {
        var line = start;
        while line < bottom - 1 {
            frame.buffer.set_string(1, line, "┃", gray(160));
            line++;
        }
        frame.buffer.set_stringn(left, start + 1, "MCP “Aster” requests your input", width, gray(245).bold());
    }
    if lines > 0 {
        frame.render_widget(message, ktui::rect(left, first - lines - padding, width, lines));
    }
    var begin = min(card.scroll, max(0, card.fields.len - 1));
    if card.focus < card.fields.len && !card.parked {
        begin = min(begin, card.focus);
        var used = 0;
        var index = card.focus;
        while index >= begin {
            used += if card.fields[index].error.len > 0 { 2 } else { 1 };
            if used > body { begin = min(card.focus, index + 1); break; }
            index--;
        }
    }
    if need <= body { begin = 0; }
    card.scroll = begin;
    var y = first;
    i = begin;
    while i < card.fields.len && y < end {
        card.fields[i].row = y;
        form_row(frame.buffer, card, data, i, y, left, width, column);
        y++;
        if card.fields[i].error.len > 0 && y < end {
            frame.buffer.set_stringn(left + 2, y, card.fields[i].error, max(0, width - 2), ktui::styled(ktui::Color.Red));
            y++;
        }
        i++;
    }
    card.actions_y = actions;
    let accept = !card.parked && card.focus == card.fields.len;
    let decline = !card.parked && card.focus == card.fields.len + 1;
    frame.buffer.set_stringn(left, actions, if accept { "y (●) Accept" } else { "y (○) Accept" }, width,
        if accept { gray(245).bold() } else { gray(200) });
    frame.buffer.set_stringn(left, actions + 1, if decline { "d (●) Decline" } else { "d (○) Decline" }, width,
        if decline { gray(245).bold() } else { gray(200) });
    let footer = if card.notice.len > 0 { card.notice[..] } else if card.parked { "Tab:form  │  ↑/↓:scroll" }
        else if card.editing { "Enter:accept / toggle  │  d:decline  │  Ctrl+c:cancel  │  Tab:next field  │  Esc:back" }
        else { "Enter:accept / toggle  │  d:decline  │  Ctrl+c:cancel  │  Tab:next field  │  Esc:scrollback" };
    frame.buffer.set_stringn(1, bottom - 1, footer, w - 2, gray(108));
    return start;
}
