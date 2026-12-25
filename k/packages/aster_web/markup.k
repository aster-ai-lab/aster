namespace web;
import std;
import text.unicode;

fn lower(bytes: const u8[:]) -> u8[>..] {
    var out: u8[>..] = [];
    for ch in bytes { out.push(if ch >= 'A' && ch <= 'Z' { ch + 32 } else { ch }); }
    return out;
}

fn entity(code: const u8[:]) -> i64 {
    if code == "amp" { return 38; }
    if code == "lt" { return 60; }
    if code == "gt" { return 62; }
    if code == "quot" { return 34; }
    if code == "apos" { return 39; }
    if code == "nbsp" { return 32; }
    if code.len >= 2 && code[0] == '#' {
        let hex = code[1] == 'x' || code[1] == 'X';
        let cp, ok = parse_int(code[if hex { 2 } else { 1 }..], if hex { 16 } else { 10 });
        if ok && cp >= 32 && cp <= 1114111 && (cp < 55296 || cp > 57343) { return cp; }
    }
    return -1;
}

fn entities(text: const u8[:], out: u8[>..]&) {
    var i = 0;
    while i < text.len {
        if text[i] == '&' {
            let end = find(text[i..min(text.len, i + 16)], ";");
            if end > 1 {
                let cp = entity(text[i + 1..i + end]);
                if cp > 0 {
                    push_utf8(out, cp as i32);
                    i += end + 1;
                    continue;
                }
            }
        }
        out.push(text[i]);
        i++;
    }
}

fn section(html: const u8[:], start: const u8[:], stop: const u8[:]) -> const u8[:] {
    let x = find(html, start);
    if x == -1 { return html[..0]; }
    let rest = html[x + start.len..];
    let y = find(rest, stop);
    if y == -1 { return html[..0]; }
    return rest[..y];
}

fn tag_end(raw: const u8[:]) -> i64 {
    var quoted: u8 = 0;
    for c, i in raw {
        if quoted != 0 { if c == quoted { quoted = 0; } }
        else if c == '"' || c == 39 { quoted = c; }
        else if c == '>' { return i; }
    }
    return -1;
}

fn extract(html: const u8[:], markdown: bool, body_only: bool, out: u8[>..]&) {
    var i = 0;
    var pre = false;
    let normalized = lower(html);
    if body_only {
        let main = find(normalized[..], "<main");
        let body = find(normalized[..], "<body");
        if main >= 0 { i = main; } else if body >= 0 { i = body; }
    }
    var link: u8[>..] = [];
    while i < html.len {
        if html[i] != '<' {
            var end = i;
            while end < html.len && html[end] != '<' { end++; }
            if pre { entities(html[i..end], out); }
            else {
                var decoded: u8[>..] = [];
                entities(html[i..end], decoded);
                for ch in decoded {
                    if ch > 32 { out.push(ch); }
                    else if out.len > 0 && out[out.len - 1] > 32 { out.push(' '); }
                }
            }
            i = end;
            continue;
        }
        if starts_with(html[i..], "<!--") {
            let stop = find(html[i + 4..], "-->");
            if stop < 0 { break; }
            i += stop + 7;
            continue;
        }
        let end = tag_end(html[i..]);
        if end < 0 { break; }
        let tag = normalized[i + 1..i + end];
        let attrs = html[i + 1..i + end];
        i += end + 1;
        let closing = tag.len > 0 && tag[0] == '/';
        let offset = if closing { 1 } else { 0 };
        var j = offset;
        while j < tag.len && tag[j] > 32 && tag[j] != '/' { j++; }
        let name = tag[offset..j];
        if closing && body_only && (name == "body" || name == "main") { break; }
        if !closing && (name == "script" || name == "style" || name == "head" || name == "template" || name == "noscript" || name == "svg") {
            let close = str("</", name, ">");
            let stop = find(normalized[i..], close[..]);
            if stop < 0 { break; }
            i += stop + close.len;
            continue;
        }
        if name == "pre" { pre = !closing; }
        let heading = name.len == 2 && name[0] == 'h' && name[1] >= '1' && name[1] <= '6';
        if heading || name == "br" || name == "div" || name == "p" || name == "li" || name == "tr" ||
           name == "pre" || name == "section" || name == "article" || name == "blockquote" {
            if out.len > 0 && out[out.len - 1] != '\n' { out.push('\n'); }
        }
        if !markdown { continue; }
        if !closing && heading {
            for _ in (name[1] - '0') as i64 { out.push('#'); }
            out.push(' ');
        }
        if !closing && name == "li" { out.append("- "); }
        if name == "a" {
            if !closing {
                link.clear();
                let x = find(tag, "href=\"");
                if x >= 0 {
                    let content = attrs[x + 6..];
                    let y = find(content, "\"");
                    if y > 0 && y <= 2048 && starts_with(content[..y], "https://") {
                        entities(content[..y], link);
                        if !contains(link[..], '@') && !contains(link[..], '\n') && !contains(link[..], ')') { out.push('['); }
                        else { link.clear(); }
                    }
                }
            } else if link.len > 0 { format(out, "](", link[..], ")"); link.clear(); }
        }
    }
}

fn window(text: const u8[:], offset: i64, limit: i64, out: u8[>..]&) -> i64 {
    var count = 0;
    each_utf8(text) { cp =>
        if count >= offset && count - offset < limit { push_utf8(out, cp); }
        count++;
    }
    return count;
}
