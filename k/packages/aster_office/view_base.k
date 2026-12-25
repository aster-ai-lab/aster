// Read an in-memory snapshot. Emit bounded, addressable nodes and never
// interpret document text, formulas or relationship targets as instructions.
namespace office;
import std;
import json;
import encoding.xml;
import .container;
import .markup;

root struct View {
    exact: u8[..4096] = "",
    limit: i64 = 200,
    total: i64 = 0,
    returned: i64 = 0,
    entries: u8[>..] = [],
    outline: u8[>..] = [],
    next: u8[..4096] = "",
    clipped: bool = false,
    rejected: bool = false,
}

fn node(view: View&, path: const u8[:], kind: const u8[:], content: const u8[:], extra: const u8[:] = "") {
    if path.len > 4096 || view.total >= 100000 { view.rejected = true; return; }
    view.total++;
    if view.exact.len > 0 && view.exact[..] != path { return; }
    if view.exact.len > 0 && view.returned != 0 { view.rejected = true; return; }
    if view.clipped || view.returned >= view.limit {
        if view.next.len == 0 { view.next.append(path); }
        view.clipped = true;
        return;
    }
    var end = min(content.len, if view.exact.len == 0 { 4096 } else { 60000 });
    while end > 0 && end < content.len && (content[end] & 192) == 128 { end--; }
    var item = str("{\"path\":");
    json::format_string(item, path);
    format(item, ",\"type\":\"", kind, "\",\"text\":");
    json::format_string(item, content[..end]);
    if end < content.len { item.append(",\"truncated\":true"); }
    item.append(extra);
    item.push('}');
    if view.entries.len + item.len + 1 > 60000 {
        view.clipped = true;
        view.next.append(path);
        return;
    }
    if view.entries.len != 0 { view.entries.push(','); }
    view.entries.append(item[..]);
    view.returned++;
}

fn result(view: const View&, out: u8[>..]&) -> bool {
    if view.rejected { return false; }
    if view.exact.len != 0 {
        if view.returned != 1 { return false; }
        format(out, "\"node\":", view.entries[..]);
    } else {
        format(out, "\"entries\":[", view.entries[..], "],\"total\":", view.total,
            ",\"returned\":", view.returned, ",\"truncated\":", view.clipped);
        if view.next.len != 0 { out.append(",\"next_node_path\":"); json::format_string(out, view.next); }
        if view.outline.len > 0 { format(out, ",\"document_outline\":", view.outline[..]); }
    }
    return true;
}

struct Nest {
    names: xml::Token[..128] = [],
    valid: bool = true,
    root: bool = false,
}

fn check(stack: Nest&, data: const u8[:], token: xml::Token) -> bool {
    let tag = token.kind;
    if tag == xml::TOK_ERR { return false; }
    if tag == xml::TOK_START_ELEM || tag == xml::TOK_SELF_CLOSE {
        if stack.names.len == 0 {
            if stack.root { return false; }
            stack.root = true;
        }
        if stack.names.len >= 128 || token.name_len > 256 { return false; }
        if tag == xml::TOK_START_ELEM { stack.names.push(token); }
    } else if tag == xml::TOK_END_ELEM {
        if stack.names.len == 0 { return false; }
        let last = stack.names[stack.names.len - 1];
        if data[last.name_start..last.name_start + last.name_len] != data[token.name_start..token.name_start + token.name_len] { return false; }
        stack.names.pop();
    } else if tag == xml::TOK_EOF {
        return stack.names.len == 0 && stack.root;
    } else if tag == xml::TOK_TEXT && stack.names.len == 0 && trim(data[token.data_start..token.data_start + token.data_len]).len > 0 {
        return false;
    }
    return true;
}

fn decode(token: xml::Token, data: const u8[:], out: u8[>..]&) -> bool {
    if token.kind == xml::TOK_TEXT { return xml::unescape(data, out); }
    if token.kind == xml::TOK_CDATA { out.append(data); }
    return true;
}


fn relationship(rels: const u8[:], id: const u8[:], prefix: const u8[:], kind: const u8[:]) -> u8[>..] {
    var reader = xml::parser_new(rels);
    var found: u8[>..] = [];
    var stack = office::Nest { .. };
    loop {
        let tok = xml::next_token(reader);
        if !office::check(stack, rels, tok) { return str(""); }
        if tok.kind == xml::TOK_EOF { return found; }
        if tok.kind != xml::TOK_START_ELEM && tok.kind != xml::TOK_SELF_CLOSE { continue; }
        if office::local(rels[tok.name_start..tok.name_start + tok.name_len]) != "Relationship" { continue; }
        let attrs = rels[tok.data_start..tok.data_start + tok.data_len];
        if office::attribute(attrs, "Id")[..] != id { continue; }
        let dest = office::attribute(attrs, "Target");
        if found.len > 0 || office::attribute(attrs, "TargetMode")[..] == "External" || contains(dest[..], ':') ||
            find(dest[..], "..") >= 0 || !ends_with(office::attribute(attrs, "Type")[..], kind) { return str(""); }
        if starts_with(dest[..], str("/", prefix)[..]) { found.append(dest[1..]); }
        else { if starts_with(dest[..], "/") { return str(""); } format(found, prefix, dest[..]); }
    }
}
