namespace tui;
import std;
import json;
import ktui;
import text.unicode;
import aster_json;
import aster_form;
import aster_acp_client.policy;

enum FieldKind { Text, Number, Toggle, Choice }

struct CardOption {
    start: i64,
    end: i64,
}

struct CardField {
    name: u8[..48] = "",
    label: u8[..512] = "",
    kind: FieldKind = .Text,
    required: bool = false,
    draft: u8[..4096] = "",
    checked: bool = false,
    options: CardOption[..64] = [],
    row: i64 = -1,
    selected: i64 = -1,
    has_min: bool = false,
    has_max: bool = false,
    minimum: f64 = 0.0,
    maximum: f64 = 0.0,
    error: u8[..128] = "",
}

struct FormCard {
    spec_len: i64 = 0,
    message_at: i64 = 0,
    focus: i64 = 0,
    parked: bool = false,
    actions_y: i64 = -1,
    editing: bool = false,
    scroll: i64 = 0,
    notice: u8[..128] = "",
    fields: CardField[>..] = [],
}

fn close_form(card: FormCard&) {
    card.spec_len = 0;
    card.message_at = 0;
    card.fields.clear();
    card.focus = 0;
    card.parked = false;
    card.actions_y = -1;
    card.editing = false;
    card.scroll = 0;
    card.notice.clear();
}

fn form_text(text: const u8[:], limit: i64) -> u8[>..] {
    var result: u8[>..] = [];
    var i = 0;
    var n = 0;
    var cp: u32 = 0;
    var width = 0;
    while i < text.len && n < limit {
        if !unicode::decode_rune(text, i, cp, width) { break; }
        if !ktui::is_control(cp) && cp != 0x061c && (cp < 0x200b || cp > 0x200f) &&
           (cp < 0x202a || cp > 0x202e) && (cp < 0x2060 || cp > 0x206f) && cp != 0xfeff {
            result.append(text[i..i + width]);
            n++;
        }
        i += width;
    }
    return result;
}

fn open_form(card: FormCard&, data: u8[>..]&, params: json::Node?) -> bool {
    close_form(card);
    data.clear();
    var spec: u8[>..] = [];
    if !forms::prepare(value::text(params, "spec"), spec) { return false; }
    data.append(spec[..]);
    card.spec_len = spec.len;
    var table: json::Node[>..] = [];
    var buf: u8[>..] = [];
    let doc, err = json::parse(spec, table, buf);
    if err.len != 0 { return false; }
    let prompt = value::text(params, "prompt");
    if prompt.len > 16384 { return false; }
    var message = str(prompt);
    let initial = json::member(json::member(doc, "state"), "form");
    let elements = json::member(doc, "elements");
    if !load_form_element(card, data, message, elements, initial, value::text(doc, "root")) || card.fields.len == 0 { return false; }
    var length = 0;
    each_utf8(message) { ch => length++; }
    if length > 4096 { return false; }
    card.message_at = data.len;
    data.append(form_text(message, 4096));
    return true;
}

// prepare has checked all bindings, options, graph reachability and the depth
// bound. Walk children in document order, including those in nested layouts.
recursive fn load_form_element(card: FormCard&, data: u8[>..]&, message: u8[>..]&,
                               elements: json::Node?, initial: json::Node?, id: const u8[:]) -> bool {
    let element = json::member(elements, id);
    let props = json::member(element, "props");
    let kind = value::text(element, "type");
    if kind == "Card" || kind == "Text" {
        let part = value::text(props, if kind == "Card" { "title" } else { "content" });
        if part.len > 0 {
            message.append(" · ");
            message.append(part);
        }
    } else if kind == "Input" || kind == "Slider" || kind == "Textarea" || kind == "Checkbox" || kind == "Select" {
        let binding = json::member(props, if kind == "Checkbox" { "checked" } else { "value" });
        let name = value::text(binding, "$bindState")[6..];
        let item = json::member(initial, name);
        var field = CardField { required: value::flag(props, "required"), .. };
        field.name.append(name);
        field.label.append(form_text(value::text(props, "label"), 128));
        if kind == "Checkbox" {
            field.kind = .Toggle;
            field.checked = value::flag(initial, name);
        } else if kind == "Select" {
            field.kind = .Choice;
            let selected = value::text(initial, name);
            let options = json::member(props, "options");
            guard options else { return false; }
            json::each(options) { option =>
                let text, _ = json::as_string(option);
                if text == selected { field.selected = field.options.len; }
                let start = data.len;
                data.append(text);
                field.options.push(CardOption { start: start, end: data.len });
            }
        } else if kind == "Slider" || value::text(props, "type") == "number" {
            field.kind = .Number;
            let low, has_low = forms::number(json::member(props, "min"));
            let high, has_high = forms::number(json::member(props, "max"));
            field.minimum = low;
            field.maximum = high;
            field.has_min = has_low;
            field.has_max = has_high;
            let numeric = if item { value::encode(item) } else { str("0") };
            if numeric.len > field.draft.cap - 2 { return false; }
            field.draft.append(numeric[..]);
            if !contains(numeric, '.') && !contains(numeric, 'e') && !contains(numeric, 'E') {
                field.draft.append(".0");
            }
        } else {
            field.draft.append(form_text(value::text(initial, name), 4096));
        }
        card.fields.push(field);
    }
    let children = json::member(element, "children");
    guard children else { return true; }
    json::each(children) { child =>
        let key, _ = json::as_string(child);
        if !load_form_element(card, data, message, elements, initial, key) { return false; }
    }
    return true;
}

fn form_choice(data: const u8[:], field: const CardField&) -> const u8[:] {
    if field.selected < 0 { return ""; }
    let item = field.options[field.selected];
    return data[item.start..item.end];
}

fn form_number(field: CardField&, text: const u8[:]) {
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let item, err = json::parse(text, nodes, decoded);
    let number, ok = forms::number(item);
    if err.len != 0 || !ok || number < -9007199254740991.0 || number > 9007199254740991.0 {
        field.error = "invalid number";
    } else if field.has_min && number < field.minimum {
        let low = str("min ", field.minimum);
        if low.len <= field.error.cap { field.error.append(low[..]); } else { field.error = "below minimum"; }
    } else if field.has_max && number > field.maximum {
        let high = str("max ", field.maximum);
        if high.len <= field.error.cap { field.error.append(high[..]); } else { field.error = "above maximum"; }
    }
}

fn form_submission(card: FormCard&, data: const u8[:], reply: u8[>..]&) -> bool {
    reply.clear();
    card.notice.clear();
    var values = str("{");
    var invalid = false;
    var i = 0;
    while i < card.fields.len {
        var field = card.fields[i];
        field.error.clear();
        var token: u8[>..] = [];
        if field.kind == .Toggle {
            if field.required && !field.checked { field.error = "required"; }
            token.append(if field.checked { "true" } else { "false" });
        } else if field.kind == .Choice {
            if field.required && field.selected < 0 { field.error = "required"; }
            token = value::quoted(form_choice(data, field));
        } else {
            let text = trim(field.draft);
            if field.required && text.len == 0 { field.error = "required"; }
            if field.kind == .Text { token = value::quoted(field.draft); }
            else if text.len > 0 {
                form_number(field, text);
                token.append(text);
            }
        }
        if field.error.len > 0 {
            if !invalid { card.scroll = i; }
            invalid = true;
        } else if token.len > 0 {
            if values.len > 1 { values.push(','); }
            format(values, "\"", field.name[..], "\":", token[..]);
        }
        card.fields[i].error = field.error;
        i++;
    }
    if invalid { return false; }
    values.push('}');
    if values.len + 11 > forms::LIMIT { card.notice = "form response exceeds its limit"; return false; }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let answers, err = json::parse(values, nodes, decoded);
    if err.len != 0 || !forms::check(data[..card.spec_len], answers) {
        card.notice = "invalid form values";
        return false;
    }
    format(reply, "{\"values\":", values[..], "}");
    return true;
}

enum FormAction { Keep, Accept, Decline, Cancel }

fn text_field(field: const CardField&) -> bool {
    return field.kind == .Number || field.kind == .Text;
}

fn form_paste(card: FormCard&, text: const u8[:]) {
    if card.focus >= card.fields.len || !text_field(card.fields[card.focus]) { return; }
    let clean = form_text(text, 4096);
    if clean.len == 0 { return; }
    card.editing = true;
    let used = card.fields[card.focus].draft.len;
    var i = 0;
    var cp: u32 = 0;
    var width = 0;
    while i < clean.len && unicode::decode_rune(clean, i, cp, width) && used + i + width <= 4096 { i += width; }
    card.fields[card.focus].draft.append(clean[..i]);
    card.fields[card.focus].error.clear();
}

fn toggle_field(field: CardField&) {
    if field.kind == .Toggle { field.checked = !field.checked; }
    else if field.kind == .Choice && field.options.len > 0 { field.selected = (field.selected + 1) % field.options.len; }
    else { return; }
    field.error.clear();
}

fn form_key(card: FormCard&, key: ktui::KeyEvent) -> FormAction {
    let code = key.code;
    let ctrl = (key.modifiers & ktui::CONTROL) != 0;
    let tab = code == ktui::KeyCode.Tab || code == ktui::KeyCode.BackTab;
    let count = card.fields.len;
    let actions = card.focus >= count;
    card.notice.clear();
    if ctrl && code.is_char('c') { return .Cancel; }
    if card.parked {
        if tab || code == ktui::KeyCode.Esc || code == ktui::KeyCode.Enter { card.parked = false; }
        return .Keep;
    }
    if code == ktui::KeyCode.Esc {
        if card.editing { card.editing = false; return .Keep; }
        card.parked = true;
        return .Keep;
    }
    if card.editing && !actions {
        if tab || code == ktui::KeyCode.Enter { card.editing = false; return .Keep; }
        else if code == ktui::KeyCode.Backspace {
            while card.fields[card.focus].draft.len > 0 {
                let byte = card.fields[card.focus].draft[card.fields[card.focus].draft.len - 1];
                card.fields[card.focus].draft.pop();
                if (byte & 0xc0) != 0x80 { break; }
            }
            card.fields[card.focus].error.clear();
        }
    }
    if !ctrl && !actions && text_field(card.fields[card.focus]) {
        match code {
            Char c => {
                var bytes: u8[>..] = [];
                if unicode::encode_rune(c.ch, bytes) { form_paste(card, bytes); }
                return .Keep;
            },
            _ => {},
        }
    }
    if card.editing || ctrl { return .Keep; }
    if actions && (code.is_char('d') || code.is_char('D') || code.is_char('n') || code.is_char('N')) { return .Decline; }
    if actions && (code.is_char('y') || code.is_char('Y')) { return .Accept; }
    if tab {
        let backward = code == ktui::KeyCode.BackTab || key.modifiers == ktui::SHIFT;
        card.focus = tuipolicy::form_step(count, card.focus, !backward, true);
    } else if code == ktui::KeyCode.Up || code.is_char('k') {
        card.focus = tuipolicy::form_step(count, card.focus, false, false);
    } else if code == ktui::KeyCode.Down || code.is_char('j') {
        card.focus = tuipolicy::form_step(count, card.focus, true, false);
    } else if code == ktui::KeyCode.Left || code == ktui::KeyCode.Right {
        if actions { card.focus = if card.focus == count { count + 1 } else { count }; }
        else { toggle_field(card.fields[card.focus]); }
    } else if code == ktui::KeyCode.Enter || code.is_char(' ') {
        if actions {
            if code == ktui::KeyCode.Enter { return if card.focus == count { FormAction.Accept } else { FormAction.Decline }; }
        } else if text_field(card.fields[card.focus]) { card.editing = true; }
        else { toggle_field(card.fields[card.focus]); }
    } else {
        match code {
            Char c => {
                if c.ch >= '0' && c.ch <= '9' {
                    let at = if c.ch == '0' { 9 } else { (c.ch as i64) - 49 };
                    if at < count { card.focus = at; }
                }
            },
            _ => {},
        }
    }
    return .Keep;
}
