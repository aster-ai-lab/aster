namespace worksheet;
import std;
import json;
import encoding.xml;
import .container;
import .markup;
import .view_base;

struct Span {
    pos: i64 = 0,
    size: i64 = 0,
    id: i64 = 0,
}

root struct Metadata {
    data: u8[>..] = [],
    shared: Span[>..] = [],
    formats: Span[>..] = [],
    styles: i64[>..] = [],
}

fn parse_metadata(meta: Metadata&, src: const u8[:], shared: bool) -> bool {
    if src.len == 0 { return true; }
    var reader = xml::parser_new(src);
    var stack = office::Nest { .. };
    var in_sheet = false;
    var capturing = false;
    var item_start = -1;
    loop {
        let tok = xml::next_token(reader);
        if !office::check(stack, src, tok) { return false; }
        if tok.kind == xml::TOK_EOF { return true; }
        let name = office::local(src[tok.name_start..tok.name_start + tok.name_len]);
        let value = src[tok.data_start..tok.data_start + tok.data_len];
        let open = tok.kind == xml::TOK_START_ELEM;
        let empty = tok.kind == xml::TOK_SELF_CLOSE;
        if shared {
            if name == "si" && (open || empty) { item_start = meta.data.len; }
            if name == "t" { capturing = open; }
            if name == "si" && (tok.kind == xml::TOK_END_ELEM || empty) {
                if item_start < 0 || meta.shared.len >= 100000 { return false; }
                meta.shared.push(Span { pos: item_start, size: meta.data.len - item_start, .. });
                item_start = -1;
            }
            if capturing && !office::decode(tok, value, meta.data) { return false; }
        } else if name == "cellXfs" { in_sheet = open; }
        else if (open || empty) && (name == "numFmt" || (name == "xf" && in_sheet)) {
            let id, ok = parse_int(office::attribute(value, "numFmtId", "0"));
            if !ok || id < 0 || id > 65535 { return false; }
            if name == "xf" {
                if meta.styles.len > 65535 { return false; }
                meta.styles.push(id);
            } else {
                let code = office::attribute(value, "formatCode");
                if code.len > 4096 || meta.formats.len >= 4096 { return false; }
                meta.formats.push(Span { pos: meta.data.len, size: code.len, id: id });
                meta.data.append(code[..]);
            }
        }
    }
}

fn format_code(meta: const Metadata&, style: i64) -> const u8[:] {
    if style < 0 || style >= meta.styles.len { return ""; }
    let id = meta.styles[style];
    for item in meta.formats { if item.id == id { return meta.data[item.pos..item.pos + item.size]; } }
    if id == 1 { return "0"; }
    if id == 2 { return "0.00"; }
    if id == 9 { return "0%"; }
    if id == 10 { return "0.00%"; }
    if id == 14 { return "mm-dd-yy"; }
    return "";
}

fn cell(view: office::View&, meta: const Metadata&, sheet: const u8[:], address: const u8[:], kind: const u8[:],
        style: i64, raw: const u8[:], formula: const u8[:], present: bool) -> bool {
    if address.len < 2 || address.len > 16 || raw.len > 1048576 || formula.len > 65536 { return false; }
    for c in address { if !ascii::is_alnum(c) { return false; } }
    let path = str("/", sheet, "/", address);
    if (view.exact.len > 0 && view.exact[..] != path[..]) || view.returned >= view.limit || view.clipped {
        office::node(view, path, "cell", "");
        return true;
    }
    var text = str(raw);
    var value = str(",\"value\":");
    var label: const u8[:] = "String";
    if !present {
        value.append("null");
    } else if kind == "s" {
        let n, ok = parse_int(trim(raw));
        if !ok || n < 0 || n >= meta.shared.len { return false; }
        let span = meta.shared[n];
        text.clear(); text.append(meta.data[span.pos..span.pos + span.size]);
        json::format_string(value, text);
    } else if kind == "b" {
        label = "Boolean";
        if raw == "true" || raw == "1" { text.clear(); text.append("true"); }
        else if raw == "false" || raw == "0" { text.clear(); text.append("false"); }
        else { return false; }
        value.append(text[..]);
    } else if kind == "" || kind == "n" {
        label = "Number";
        var doc: json::Node[>..] = [];
        var buf: u8[>..] = [];
        let parsed, err = json::parse(raw, doc, buf);
        let _, numeric = json::as_f64(parsed);
        if err.len > 0 || !numeric { return false; }
        value.append(trim(raw));
    } else {
        if kind == "e" { label = "Error"; }
        else if kind == "d" { label = "Date"; }
        else if kind != "str" && kind != "inlineStr" { return false; }
        json::format_string(value, text);
    }
    format(value, ",\"format\":{\"valueType\":\"", label, "\",\"valuePresent\":\"", present, "\"");
    if formula.len > 0 { value.append(",\"formula\":"); json::format_string(value, formula); }
    let code = format_code(meta, style);
    if code.len > 0 { value.append(",\"numberFormat\":"); json::format_string(value, code); }
    value.push('}');
    office::node(view, path, "cell", text, value);
    return !view.rejected;
}

fn rows(view: office::View&, meta: const Metadata&, sheet: const u8[:], src: const u8[:]) -> bool {
    if src.len == 0 { return false; }
    var reader = xml::parser_new(src);
    var stack = office::Nest { .. };
    var inside = false;
    var reading = false;
    var has_value = false;
    var computing = false;
    var formula: u8[>..] = [];
    var address: u8[>..] = [];
    var kind: u8[>..] = [];
    var data: u8[>..] = [];
    var style = 0;
    loop {
        let tok = xml::next_token(reader);
        if !office::check(stack, src, tok) { return false; }
        if tok.kind == xml::TOK_EOF { return !inside; }
        let name = office::local(src[tok.name_start..tok.name_start + tok.name_len]);
        let value = src[tok.data_start..tok.data_start + tok.data_len];
        let open = tok.kind == xml::TOK_START_ELEM;
        let empty = tok.kind == xml::TOK_SELF_CLOSE;
        if name == "c" {
            if open || empty {
                if inside { return false; }
                inside = true;
                address.clear();
                kind.clear();
                data.clear();
                formula.clear();
                has_value = false;
                address.append(office::attribute(value, "r"));
                kind.append(office::attribute(value, "t"));
                let id, ok = parse_int(office::attribute(value, "s", "0"));
                if !ok || id < 0 { return false; }
                style = id;
            }
            if empty || tok.kind == xml::TOK_END_ELEM {
                if !inside || !cell(view, meta, sheet, address, kind, style, data, formula, has_value) { return false; }
                inside = false;
            }
        }
        if !inside { continue; }
        if name == "v" || name == "t" {
            reading = open;
            if open || name == "t" { has_value = true; }
        } else if name == "f" { computing = open; }
        else if reading && !office::decode(tok, value, data) { return false; }
        else if computing && !office::decode(tok, value, formula) { return false; }
    }
}

fn open(book: const opc::Book&, view: office::View&) -> bool {
    let src = opc::read(book, "xl/workbook.xml");
    let rels = opc::read(book, "xl/_rels/workbook.xml.rels");
    if src.len == 0 || rels.len == 0 || rels.len > 1048576 { return false; }
    var meta = Metadata { .. };
    if !parse_metadata(meta, opc::read(book, "xl/styles.xml"), false) ||
       !parse_metadata(meta, opc::read(book, "xl/sharedStrings.xml"), true) { return false; }
    var reader = xml::parser_new(src);
    var stack = office::Nest { .. };
    var sheets = 0;
    var names: u8[>..] = [];
    var bytes = 0;
    loop {
        let tok = xml::next_token(reader);
        if !office::check(stack, src, tok) { return false; }
        if tok.kind == xml::TOK_EOF { break; }
        if tok.kind != xml::TOK_START_ELEM && tok.kind != xml::TOK_SELF_CLOSE { continue; }
        if office::local(src[tok.name_start..tok.name_start + tok.name_len]) != "sheet" { continue; }
        let attrs = src[tok.data_start..tok.data_start + tok.data_len];
        let title = office::attribute(attrs, "name");
        let id = office::attribute(attrs, "r:id");
        if id.len == 0 || title.len == 0 || title.len > 128 || contains(title[..], '/') || sheets >= 256 { return false; }
        if sheets < min(32, view.limit) {
            if names.len > 0 { names.push(','); }
            json::format_string(names, str("/", title[..]));
        }
        let data = opc::read(book, office::relationship(rels, id, "xl/", "/worksheet"));
        bytes += data.len + rels.len;
        if bytes > opc::MAX_INFLATED || !rows(view, meta, title, data) { return false; }
        sheets++;
    }
    format(view.outline, "{\"paths\":[", names[..], "],\"total\":", sheets, ",\"truncated\":", sheets > min(32, view.limit), "}");
    return sheets > 0;
}
