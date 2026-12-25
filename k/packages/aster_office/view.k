namespace office;
import std;
import json;
import encoding.xml;
import .container;
import .markup;
import .view_base;
import .sheet_view;

fn paragraphs(view: View&, data: const u8[:], slide: i64) -> bool {
    if data.len == 0 { return false; }
    let word = slide == 0;
    var stack = Nest { .. };
    var parser = xml::parser_new(data);
    var in_text = false;
    var in_table = false;
    var in_shape = false;
    var in_picture = false;
    var picture_id = 0;
    var paragraph_id = 0;
    var shape_id = 0;
    var table_id = 0;
    var row = 0;
    var col = 0;
    var content: u8[>..] = [];
    var table_body: u8[>..] = [];
    var cell: u8[>..] = [];
    var shape: u8[>..] = [];
    loop {
        let token = xml::next_token(parser);
        if !check(stack, data, token) { return false; }
        let kind = token.kind;
        if kind == xml::TOK_EOF { return true; }
        let name = local(data[token.name_start..token.name_start + token.name_len]);
        let value = data[token.data_start..token.data_start + token.data_len];
        if in_picture && name == "cNvPr" && (kind == xml::TOK_START_ELEM || kind == xml::TOK_SELF_CLOSE) {
            picture_id++;
            let alt = attribute(value, "descr");
            var format_info = str(",\"format\":{\"alt\":");
            json::format_string(format_info, alt);
            format_info.push('}');
            node(view, str("/slide[", slide, "]/picture[", picture_id, "]"), "picture", alt, format_info);
        }
        if kind == xml::TOK_START_ELEM {
            if name == "pic" && !word { in_picture = true; }
            if name == "t" { in_text = true; }
            if name == "sp" && !word { shape_id++; shape.clear(); in_shape = true; }
            if name == "p" { content.clear(); }
            if name == "tbl" {
                if in_table { return false; }
                table_id++;
                table_body.clear();
                in_table = true;
                row = 0;
            }
            if name == "tr" { row++; col = 0; }
            if name == "tc" { col++; cell.clear(); }
        } else if kind == xml::TOK_SELF_CLOSE {
            if name == "tab" { content.push('\t'); }
            else if name == "br" || name == "cr" { content.push('\n'); }
            else if name == "p" && !in_table && word {
                paragraph_id++;
                node(view, str("/body/p[", paragraph_id, "]"), "paragraph", "");
            }
        } else if kind == xml::TOK_END_ELEM {
            if name == "t" { in_text = false; }
            if name == "pic" { in_picture = false; }
            if name == "p" {
                if in_table {
                    if cell.len > 0 { cell.push('\n'); }
                    cell.append(content[..]);
                } else if in_shape {
                    if shape.len > 0 { shape.push('\n'); }
                    shape.append(content[..]);
                } else if word {
                    paragraph_id++;
                    node(view, str("/body/p[", paragraph_id, "]"), "paragraph", content);
                }
            } else if name == "tc" && in_table {
                if col > 1 { table_body.push('\t'); }
                table_body.append(cell[..]);
                if word {
                    node(view, str("/body/tbl[", table_id, "]/tr[", row, "]/tc[", col, "]"), "cell", cell);
                }
            } else if name == "tr" && in_table { table_body.push('\n'); }
            else if name == "tbl" {
                in_table = false;
                let path = if word { str("/body/tbl[", table_id, "]") } else { str("/slide[", slide, "]/table[", table_id, "]") };
                node(view, path, "table", table_body);
            } else if name == "sp" && in_shape {
                node(view, str("/slide[", slide, "]/shape[", shape_id, "]"), "shape", shape);
                in_shape = false;
            }
        } else if in_text && !decode(token, value, content) { return false; }
        if content.len > 8388608 || cell.len > 8388608 || table_body.len > 16777216 || shape.len > 8388608 || view.rejected { return false; }
    }
}

fn slide_list(view: View&, book: const opc::Book&) -> bool {
    let src = opc::read(book, "ppt/presentation.xml");
    let rels = opc::read(book, "ppt/_rels/presentation.xml.rels");
    if src.len == 0 || rels.len == 0 || rels.len > 1048576 { return false; }
    var stack = Nest { .. };
    var reader = xml::parser_new(src);
    var pages = 0;
    var bytes = 0;
    var seen: u8[>..] = [];
    var names: u8[>..] = [];
    loop {
        let tok = xml::next_token(reader);
        if !check(stack, src, tok) { return false; }
        if tok.kind == xml::TOK_EOF { break; }
        if tok.kind != xml::TOK_START_ELEM && tok.kind != xml::TOK_SELF_CLOSE { continue; }
        if local(src[tok.name_start..tok.name_start + tok.name_len]) != "sldId" { continue; }
        let attrs = src[tok.data_start..tok.data_start + tok.data_len];
        let id = attribute(attrs, "r:id");
        if id.len == 0 || id.len > 256 || pages >= 500 { return false; }
        let key = relationship(rels, id, "ppt/", "/slide");
        let mark = str("\n",key[..],"\n");
        if key.len == 0 || find(seen, mark) >= 0 { return false; }
        seen.append(mark[..]);
        let data = opc::read(book, key);
        bytes += data.len + rels.len;
        pages++;
        if bytes > opc::MAX_INFLATED || !paragraphs(view, data, pages) { return false; }
        if pages <= min(32, view.limit) {
            if names.len > 0 { names.push(','); }
            format(names, "\"/slide[", pages, "]\"");
        }
    }
    format(view.outline, "{\"paths\":[", names[..], "],\"total\":", pages, ",\"truncated\":", pages > min(32, view.limit), "}");
    return pages > 0;
}

fn read(raw: const u8[:], kind: const u8[:], exact: const u8[:], limit: i64, out: u8[>..]&) -> bool {
    if raw.len > opc::MAX_FILE || exact.len > 4096 || limit < 1 || limit > 1000 { return false; }
    var book = opc::Book { .. };
    if !opc::open(raw, book) { return false; }
    var view = View { limit: limit, .. };
    view.exact.append(exact);
    if kind == "docx" {
        if !paragraphs(view, opc::read(book, "word/document.xml"), 0) { return false; }
    } else if kind == "xlsx" {
        if !worksheet::open(book, view) { return false; }
    } else if kind == "pptx" {
        if !slide_list(view, book) { return false; }
    } else { return false; }
    return result(view, out);
}
