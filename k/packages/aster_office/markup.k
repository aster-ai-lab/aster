namespace office;
import std;
import encoding.xml;
import text.unicode;
import json;
import archive.zip;
import .container;

fn text(node: json::Node?, key: const u8[:]) -> const u8[:] {
    let s, _ = json::as_string(json::member(node, key));
    return s;
}

fn fields(node: json::Node?, allowed: const u8[:]) -> bool {
    guard node else { return false; }
    match node.val { Obj => {}, _ => { return false; }, }
    var keys: u8[>..] = [];
    json::each(node) { field =>
        let key = str(" ", field.key, " ");
        if field.key.len == 0 || contains(field.key, ' ') || find(allowed, key) < 0 || find(keys, key) >= 0 { return false; }
        keys.append(key[..]);
    }
    return true;
}

fn count(node: json::Node?) -> i64 {
    guard node else { return -1; }
    match node.val { Arr => {}, _ => { return -1; }, }
    var size = 0;
    json::each(node) { _ => size++; }
    return size;
}

fn length(input: const u8[:]) -> i64 {
    if !unicode::valid_utf8(input) { return -1; }
    var len = 0;
    each_utf8(input) { cp =>
        if (cp < 32 && cp != 9 && cp != 10 && cp != 13) || cp == 65534 || cp == 65535 { return -1; }
        len++;
    }
    return len;
}

fn escaped(value: const u8[:], attribute: bool = false) -> u8[>..] {
    var out: u8[>..] = [];
    if attribute { xml::escape_attr(value, out); } else { xml::escape_text(value, out); }
    return out;
}

fn attribute(token: const u8[:], key: const u8[:], fallback: const u8[:] = "") -> u8[>..] {
    var pos = 0;
    var field: u8[>..] = [];
    var decoded: u8[>..] = [];
    while xml::next_attr(token, pos, field, decoded) {
        if field[..] == key { return decoded; }
    }
    return str(fallback);
}

fn local(name: const u8[:]) -> const u8[:] {
    let i = find(name, ":");
    return if i < 0 { name } else { name[i + 1..] };
}

fn paragraph(node: json::Node?, out: u8[>..]&) -> bool {
    let content, ok = json::as_string(node);
    if !ok || length(content) < 0 { return false; }
    out.append("<w:p><w:r><w:t xml:space=\"preserve\">");
    var start = 0;
    for ch, i in content {
        if ch == '\n' || ch == '\t' {
            xml::escape_text(content[start..i], out);
            format(out, "</w:t>", if ch == '\n' { "<w:br/>" } else { "<w:tab/>" }, "<w:t xml:space=\"preserve\">");
            start = i + 1;
        }
    }
    xml::escape_text(content[start..], out);
    out.append("</w:t></w:r></w:p>");
    return true;
}

fn table(rows: json::Node?, total: i64&, out: u8[>..]&) -> bool {
    guard rows else { return false; }
    let size = count(rows);
    let width = count(rows.first);
    if size < 1 || size > 1000 || width < 1 || width > 63 || total + size * width > 10000 { return false; }
    total += size * width;
    out.append("<w:tbl><w:tblPr><w:tblW w:w=\"5000\" w:type=\"pct\"/><w:tblBorders>");
    for edge in ["top", "left", "bottom", "right", "insideH", "insideV"] {
        format(out, "<w:", edge, " w:val=\"single\" w:sz=\"4\" w:color=\"A8BAC5\"/>");
    }
    out.append("</w:tblBorders></w:tblPr><w:tblGrid>");
    for _ in width { format(out, "<w:gridCol w:w=\"", 9000 / width, "\"/>"); }
    out.append("</w:tblGrid>");
    json::each(rows) { row =>
        if count(row) != width { return false; }
        out.append("<w:tr>");
        json::each(row) { cell =>
            format(out, "<w:tc><w:tcPr><w:tcW w:type=\"dxa\" w:w=\"", 9000 / width, "\"/></w:tcPr>");
            if !paragraph(cell, out) { return false; }
            out.append("</w:tc>");
        }
        out.append("</w:tr>");
        if out.len > opc::MAX_FILE { return false; }
    }
    out.append("</w:tbl>");
    return true;
}

fn docx(blocks: json::Node?, output: u8[>..]&) -> bool {
    guard blocks else { return false; }
    let size = count(blocks);
    if size < 1 || size > 1000 { return false; }
    var body = str(opc::XML, "<w:document xmlns:w=\"", opc::SCHEMA, "wordprocessingml/2006/main\"><w:body>");
    var total = 0;
    json::each(blocks) { section =>
        let kind = text(section, "type");
        if kind == "paragraph" {
            if !fields(section, " type text ") || !paragraph(json::member(section, "text"), body) { return false; }
        } else if kind == "table" {
            if !fields(section, " type rows ") || !table(json::member(section, "rows"), total, body) { return false; }
        } else { return false; }
        if body.len > opc::MAX_FILE { return false; }
    }
    body.append("<w:sectPr><w:pgSz w:w=\"11906\" w:h=\"16838\"/><w:pgMar w:top=\"1440\" w:right=\"1440\" w:bottom=\"1440\" w:left=\"1440\" w:header=\"720\" w:footer=\"720\" w:gutter=\"0\"/></w:sectPr></w:body></w:document>");
    var file = zip::Writer { .. };
    return opc::add(file, "word/document.xml", body) &&
        opc::finalize(file, "word/document.xml", opc::override("word/document.xml", "wordprocessingml.document.main"), output);
}
