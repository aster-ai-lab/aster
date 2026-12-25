// SKILL.md reader. Only fields used by the runtime are interpreted. Reject
// ambiguous permissions and malformed fields before exposing any instructions.
namespace skill;
import std;
import json;
import text.unicode;

root struct Document {
    name: u8[>..] = [],
    description: u8[>..] = [],
    rules: u8[>..] = [],
    content: u8[>..] = [],
    disabled: bool = false,
    scoped: bool = false,
    persona: bool = false,
}

fn plain(s: const u8[:]) -> bool {
    for c in s { if c < 32 || c == 127 { return false; } }
    return true;
}

fn scalar(input: const u8[:], out: u8[>..]&) -> bool {
    let text = trim(input);
    if text.len == 0 || text[0] == '#' { return true; }
    if text[0] == '"' {
        var last = 1;
        while last < text.len {
            if text[last] == '"' { break; }
            if text[last] == '\\' { last++; }
            last++;
        }
        if last >= text.len { return false; }
        let suffix = trim(text[last + 1..]);
        if suffix.len != 0 && suffix[0] != '#' { return false; }
        var nodes: json::Node[>..] = [];
        var buf: u8[>..] = [];
        let value, err = json::parse(text[..last + 1], nodes, buf);
        let v, ok = json::as_string(value);
        if err.len > 0 || !ok || !plain(v) { return false; }
        out.append(v);
        return true;
    }
    if text[0] == '\'' {
        var i = 1;
        while i < text.len {
            if text[i] == '\'' {
                if i + 1 == text.len || text[i + 1] != '\'' {
                    let rest = trim(text[i + 1..]);
                    return (rest.len == 0 || rest[0] == '#') && plain(out);
                }
                i++;
            }
            out.push(text[i]);
            i++;
        }
        return false;
    }
    let raw, _, _ = split_once(text, " #");
    if !plain(raw) || contains("&!{[", raw[0]) { return false; }
    out.append(trim(raw));
    return true;
}

fn rule(input: const u8[:], dest: u8[>..]&) -> bool {
    let s = trim(input);
    if s.len == 0 || !plain(s) || dest.len + s.len + 1 > 8192 { return false; }
    let tool, tail, argument = split_once(s, '(');
    if tool.len == 0 || (argument && (tail.len <= 1 || !ends_with(tail, ")"))) { return false; }
    for c in trim(tool) {
        if !ascii::is_alnum(c) && !contains("_*-.:", c) { return false; }
    }
    if dest.len > 0 { dest.push('\n'); }
    dest.append(s);
    return true;
}

fn tools(input: const u8[:], out: u8[>..]&) -> bool {
    let text = trim(input);
    let array = starts_with(text, "[");
    if array && !ends_with(text, "]") { return false; }
    let content = if array { text[1..text.len-1] } else { text };
    var raw: u8[>..] = [];
    if array { raw.append(content); }
    else if !scalar(content, raw) { return false; }
    if trim(raw[..]).len == 0 { return true; }
    if !array && !contains(raw[..], ',') && !contains(raw[..], '(') {
        for entry in split(raw[..], ' ') { if entry.len > 0 && !rule(entry, out) { return false; } }
        return true;
    }
    var start = 0;
    var nesting = 0;
    for c, i in raw {
        if c == '(' { nesting++; }
        if c == ')' { nesting--; }
        if nesting < 0 { return false; }
        if c != ',' || nesting != 0 { continue; }
        var entry: u8[>..] = [];
        if !scalar(raw[start..i], entry) || !rule(entry, out) { return false; }
        start = i + 1;
    }
    var last: u8[>..] = [];
    return nesting == 0 && scalar(raw[start..], last) && rule(last, out);
}

fn split_lines(raw: const u8[:], out: u8[>..]&) {
    for c, i in raw {
        if c == '\r' { out.push('\n'); }
        else if c != '\n' || i == 0 || raw[i - 1] != '\r' { out.push(c); }
    }
}

fn parse(raw: const u8[:], fallback: const u8[:], doc: Document&) -> bool {
    if raw.len > 262144 || contains(raw, 0) || !unicode::valid_utf8(raw) { return false; }
    var normalized: u8[>..] = [];
    split_lines(if starts_with(raw, "\xef\xbb\xbf") { raw[3..] } else { raw }, normalized);
    let first, input, header = split_once(normalized[..], '\n');
    if !header || trim(first) != "---" { return false; }
    var offset = 0;
    var closed = false;
    var seen: u8[>..] = [];
    var section = 0;
    for line in split(input, '\n') {
        offset += line.len + 1;
        if trim_end(line) == "---" { closed = true; break; }
        if offset > 65536 { return false; }
        let s = trim(line);
        if s.len == 0 || s[0] == '#' { continue; }
        let list = starts_with(s, "- ");
        if line[0] == ' ' || list {
            if section == 1 {
                if doc.description.len > 0 { doc.description.push(' '); }
                doc.description.append(s);
            } else if section == 2 {
                if !list || !tools(s[2..], doc.rules) { return false; }
            } else if section != 3 { return false; }
            continue;
        }
        section = 0;
        let field, arg, ok = split_once(s, ':');
        if !ok || field.len == 0 || contains(field, '\t') { return false; }
        var key: u8[>..] = [];
        if !scalar(field, key) || key.len == 0 || contains(key[..], ' ') || key[..] == "<<" { return false; }
        let mark = str("\n", key[..], "\n");
        if find(seen, mark) >= 0 { return false; }
        seen.append(mark);
        let v = trim(arg);
        if key[..] == "name" {
            if !scalar(v, doc.name) { return false; }
        } else if key[..] == "description" {
            if starts_with(v, "|") || starts_with(v, ">") || v.len == 0 { section = 1; }
            else if !scalar(v, doc.description) { return false; }
        } else if key[..] == "kind" {
            var kind: u8[>..] = [];
            if !scalar(v, kind) { return false; }
            if kind[..] == "tool" { doc.scoped = true; }
            else if kind[..] == "persona" { doc.persona = true; }
            else if kind[..] != "instruction" { return false; }
        } else if key[..] == "allowed-tools" {
            if v == "null" || v == "~" { continue; }
            doc.scoped = true;
            if v.len == 0 { section = 2; }
            else if !tools(v, doc.rules) { return false; }
        } else if key[..] == "disable-model-invocation" {
            var flag: u8[>..] = [];
            if !scalar(v, flag) || (flag[..] != "true" && flag[..] != "false") { return false; }
            doc.disabled = flag[..] == "true";
        } else { section = 3; }
    }
    if !closed || offset > input.len { return false; }
    if doc.name.len == 0 { doc.name.append(fallback); }
    doc.content.append(trim(input[offset..]));
    return doc.name.len > 0 && doc.name.len <= 256 && plain(doc.name) && trim(doc.name[..]) == doc.name[..] &&
        doc.description.len <= 8192 && plain(doc.description) && doc.content.len > 0;
}
