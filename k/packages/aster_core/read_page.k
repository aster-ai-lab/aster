// Line offsets are zero based on input. The byte cursor counts bytes within
// the first selected line. Every continuation refers to the original file.
namespace readpage;
import std;
import json;
import text.unicode;
import .value;

struct Range {
    offset: i64 = 0,
    skip: i64 = 0,
    limit: i64 = 2000,
    explicit: bool = false,
}

struct Item {
    file: u8[..4096] = "",
    window: Range = Range { .. },
}

root struct Page {
    text: u8[>..] = [],
    ends: i64[>..] = [],
    more: bool = false,
    empty: bool = false,
    included: i64 = 0,
    discarded_lines: i64 = 0,
    discarded_bytes: i64 = 0,
}

fn window(args: json::Node?, batch: bool, request: Range&) -> bool {
    if json::member(args, "offset") { request.offset = value::number(args, "offset", -1); }
    if json::member(args, "byte_offset") { request.skip = value::number(args, "byte_offset", -1); }
    if json::member(args, "limit") {
        request.limit = value::number(args, "limit", -1);
        request.explicit = true;
    }
    if request.offset < 0 || request.skip < 0 || request.limit < 1 || (batch && request.limit > 2000) { return false; }
    request.limit = min(2000, request.limit);
    return true;
}

fn ending(data: const u8[:]) -> const u8[:] {
    if ends_with(data, "\r\n") { return "[End of file: final line ending is CRLF.]"; }
    if ends_with(data, "\n") { return "[End of file: final line ending is LF.]"; }
    return "[End of file: no final newline.]";
}

fn numbered(data: const u8[:], request: Range, page: Page&, error: u8[>..]&, batch: bool, budget: i64 = 102400) -> bool {
    var pos = 0;
    var offset = 0;
    while offset < request.offset && pos < data.len {
        let n = find(data[pos..], "\n");
        pos = if n < 0 { data.len } else { pos + n + 1 };
        offset++;
    }
    if offset != request.offset { error.append("Line offset exceeds file length"); return false; }
    if pos == data.len {
        page.empty = true;
        if !batch {
            format(page.text, "(end of file: offset ", offset, " equals file length) No lines remain. Use the content already returned and continue to the next step. Do not request this offset again unless the file changes.\n");
        } else {
            format(page.text, "(end of file: offset ", offset, " equals file length) No lines remain. Continue with another file or the next task step.");
        }
        page.ends.push(page.text.len);
        return true;
    }
    while pos < data.len && page.ends.len + page.discarded_lines < request.limit {
        let n = find(data[pos..], "\n");
        let end = if n < 0 { data.len } else { pos + n };
        let limit = if n >= 0 && end > pos && data[end - 1] == '\r' { end - 1 } else { end };
        let skip = if page.ends.len == 0 { request.skip } else { 0 };
        if skip > limit - pos || (pos + skip < limit && (data[pos + skip] & 192) == 128) {
            error.append("byte_offset must address a UTF-8 boundary in the first returned line");
            return false;
        }
        let shown = unicode::truncate_utf8(data[pos + skip..limit], 2000);
        let label = str(offset + 1);
        var line: u8[>..] = [];
        for _ in max(0, 6 - label.len) { line.push(' '); }
        format(line, label[..], "\t", shown);
        let omitted = limit - pos - skip - shown.len;
        if omitted > 0 { format(line, " [line truncated, ", omitted, " bytes omitted] continue with byte_offset=", skip + shown.len); }
        let next = min(data.len, end + 1);
        if next == data.len { format(line, "\n", ending(data)); }
        if page.discarded_lines > 0 || (page.ends.len > 0 && page.text.len + line.len + 1 > budget - (if batch { 0 } else { 256 })) {
            page.discarded_lines++;
            page.discarded_bytes += line.len + 1;
            pos = next;
            offset++;
            continue;
        }
        if page.text.len > 0 { page.text.push('\n'); }
        page.text.append(line[..]);
        page.ends.push(page.text.len);
        pos = next;
        offset++;
    }
    page.more = page.discarded_lines > 0 || (pos < data.len && (!batch || !request.explicit || page.ends.len < request.limit));
    if !batch {
        page.text.push('\n');
        if page.more { format(page.text, "\n... (more lines available; continue with offset=", request.offset + page.ends.len, ")\n"); }
    }
    return true;
}

fn describe(name: const u8[:], input: const u8[:], request: Range, original: i64, page: const Page&, out: u8[>..]&) {
    let shown = if page.empty { 0 } else { page.ends.len };
    let cursor = request.offset + shown;
    let last = if ends_with(input, "\r\n") { "CRLF" } else if ends_with(input, "\n") { "LF" } else { "none" };
    format(out, "{\"source_anchors\":[", value::quoted(name)[..], "],\"range\":{\"offset\":", request.offset,
        ",\"requested_limit\":", original, ",\"applied_limit\":", request.limit, ",\"returned_lines\":", shown,
        ",\"next_offset\":", if page.more { str(cursor) } else { str("null") },
        ",\"eof\":", !page.more, ",\"total_lines\":", if !page.more { str(cursor) } else { str("null") },
        ",\"limit_clamped\":", original > request.limit, ",\"budget_clamped\":", page.discarded_lines > 0,
        ",\"discarded_bytes\":", page.discarded_bytes, ",\"discarded_items\":", page.discarded_lines,
        ",\"final_line_ending\":", if page.more || page.empty { str("null") } else { value::quoted(last) }, "}}");
}

fn continuation(list: const Item[:], done: i64, shown: i64) -> u8[>..] {
    var tail = str("[");
    for i in done..list.len {
        if i > done { tail.push(','); }
        let item = list[i];
        let progress = if i == done { shown } else { 0 };
        let r = item.window;
        format(tail, "{\"path\":", value::quoted(item.file)[..]);
        if r.offset + progress > 0 { format(tail, ",\"offset\":", r.offset + progress); }
        if progress == 0 && r.skip > 0 { format(tail, ",\"byte_offset\":", r.skip); }
        if r.explicit { format(tail, ",\"limit\":", r.limit - progress); }
        tail.push('}');
    }
    tail.push(']');
    return tail;
}

fn footer(list: const Item[:], index: i64, shown: i64, partial: bool) -> u8[>..] {
    let done = if partial { index } else { index + 1 };
    if done == list.len { return str("(Complete: all ", done, " file(s) processed.)"); }
    let unfinished = if partial && shown > 0 { 1 } else { 0 };
    return str("(Partial: ", done, " of ", list.len, " file(s) complete, ", unfinished, " partially read, ",
        list.len - done - unfinished, " not started. Continue with files=", continuation(list, done, if partial { shown } else { 0 })[..], ".)");
}

// Return 1 when another file fits, 0 for a final page, -1 if no part of
// the first requested file can be returned with a complete continuation.
fn append_segment(out: u8[>..]&, list: const Item[:], index: i64, page: Page&, budget: i64) -> i64 {
    let heading = str(if out.len > 0 { "\n\n" } else { "" }, "=== ", list[index].file[..], " ===\n");
    var shown = page.ends.len;
    let remaining = budget - out.len - heading.len - 2;
    while shown > 0 && page.ends[shown - 1] > remaining { shown--; }
    while shown > 0 {
        let partial = page.more || shown < page.ends.len;
        let tail = footer(list, index, shown, partial);
        let size = page.ends[shown - 1];
        if size + tail.len <= remaining {
            page.included = shown;
            page.discarded_bytes += page.text.len - size;
            out.append(heading[..]);
            out.append(page.text[..size]);
            if !partial && index + 1 < list.len { return 1; }
            format(out, "\n\n", tail[..]);
            return 0;
        }
        // A full entry may have a shorter footer than a partial one.
        let max_size = remaining - tail.len + 12;
        shown--;
        while shown > 0 && page.ends[shown - 1] > max_size { shown--; }
    }
    if out.len == 0 { return -1; }
    let rest = footer(list, index, 0, true);
    if out.len + rest.len + 2 > budget { return -1; }
    format(out, "\n\n", rest[..]);
    return 0;
}
