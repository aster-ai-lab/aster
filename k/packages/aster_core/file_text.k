// Plan text changes in memory. The caller publishes only a successful plan.
// Match whole logical line breaks so no replacement splits a CRLF pair.
namespace textops;
import std;
import json;
import .value;
import .policy;

const MAX_TEXT = 8388608;
const NONE = 0;
const LF = 1;
const CRLF = 2;
const UNSAFE = -1;

fn newline(text: const u8[:]) -> i64 {
    var style = NONE;
    for c, i in text {
        if c == '\r' && (i + 1 == text.len || text[i + 1] != '\n') { return UNSAFE; }
        if c != '\n' { continue; }
        let next = if i > 0 && text[i - 1] == '\r' { CRLF } else { LF };
        if style != NONE && next != style { return UNSAFE; }
        style = next;
    }
    return style;
}

fn convert(text: const u8[:], style: i64, after_cr: bool = false) -> u8[>..] {
    var out: u8[>..] = [];
    var cr = after_cr;
    for c, i in text {
        if style == CRLF && c == '\n' && !cr { out.push('\r'); }
        if style != LF || c != '\r' || i + 1 == text.len || text[i + 1] != '\n' { out.push(c); }
        cr = c == '\r';
    }
    return out;
}

fn styled(existing: const u8[:], incoming: const u8[:], append: bool) -> u8[>..] {
    if append {
        let cr = ends_with(existing, "\r");
        if newline(existing[..existing.len - (if cr { 1 } else { 0 })]) == CRLF {
            return convert(incoming, CRLF, cr);
        }
    }
    let target = newline(existing);
    let source = newline(incoming);
    if target > NONE && source > NONE && target != source { return convert(incoming, target); }
    return str(incoming);
}

fn write(args: json::Node?, before: const u8[:], exists: bool, after: u8[>..]&, message: u8[>..]&, repeated: bool&) -> bool {
    let content, present = json::as_string(json::member(args, "content"));
    if !present || contains(content, 0) || content.len > MAX_TEXT { message.append("Missing or invalid content"); return false; }
    let mode = value::text(args, "mode");
    let offset = value::number(args, "expected_offset", -1);
    if mode == "append" {
        if !exists || offset < 0 || offset > before.len || (offset < before.len && (before[offset] & 192) == 128) {
            message.append("Append requires an existing file and a valid expected_offset in bytes");
            return false;
        }
        let chunk = styled(before[..offset], content, true);
        if offset != before.len {
            if before[offset..] != chunk[..] { message.append("File size changed since the preceding write"); return false; }
            repeated = true;
        }
        after.append(before[..offset]);
        after.append(chunk[..]);
    } else {
        if (json::member(args, "mode") && mode != "overwrite") ||
            (json::member(args, "expected_offset") && offset != 0) {
            message.append("Use overwrite without an offset or append with expected_offset");
            return false;
        }
        after.append(styled(before, content, false)[..]);
    }
    return true;
}

fn replace(current: const u8[:], request: json::Node?, out: u8[>..]&, message: u8[>..]&, count: i64&) -> bool {
    let old = value::text(request, "old_string");
    let replacement, present = json::as_string(json::member(request, "new_string"));
    let all, flag_ok = json::as_bool(json::member(request, "replace_all"));
    if !present || old.len == 0 || contains(old, 0) || contains(replacement, 0) || replacement.len > MAX_TEXT ||
        (json::member(request, "replace_all") && !flag_ok) { message.append("Expected old_string and new_string"); return false; }
    let style = newline(current);
    if style == UNSAFE || newline(old) == UNSAFE || newline(replacement) == UNSAFE {
        message.append("Refusing mixed LF and CRLF or CR-only line endings");
        return false;
    }
    let needle = convert(old, style);
    let insert = convert(replacement, style);
    var pos = 0;
    var hits = 0;
    while pos < current.len {
        let distance = find(current[pos..], needle[..]);
        if distance < 0 { break; }
        if hits > 0 && !all { message.append("Edit is ambiguous"); return false; }
        if out.len + distance + insert.len > MAX_TEXT { message.append("Edit exceeds 8 MiB"); return false; }
        out.append(current[pos..pos + distance]);
        out.append(insert[..]);
        pos += distance + needle.len;
        hits++;
    }
    if hits == 0 { message.append("old_string not found"); return false; }
    if out.len + current.len - pos > MAX_TEXT { message.append("Edit exceeds 8 MiB"); return false; }
    out.append(current[pos..]);
    count += hits;
    return true;
}

fn edit(args: json::Node?, original: const u8[:], after: u8[>..]&, message: u8[>..]&, count: i64&) -> bool {
    let items = json::member(args, "edits");
    if items {
        if !value::is_array(items) || json::member(args, "old_string") || json::member(args, "new_string") {
            message.append("Use either edits or old_string/new_string");
            return false;
        }
        var current = str(original);
        var budget = 268435456;
        var n = 0;
        json::each(items) { item =>
            if current.len > budget || n >= 4096 { message.append("Too many edits for a single call"); return false; }
            budget -= current.len;
            var next: u8[>..] = [];
            if !replace(current, item, next, message, count) {
                format(message, " (edits[", n, "])");
                return false;
            }
            current.clear();
            current.append(next[..]);
            n++;
        }
        if n == 0 { message.append("edits must contain at least one replacement"); return false; }
        after.append(current[..]);
    } else if !replace(original, args, after, message, count) { return false; }
    let exact = value::number(args, "expected_replacements", -1);
    let max_count = value::number(args, "max_replacements", -1);
    if !policy::edit_count_ok(count, json::member(args, "expected_replacements") != null, exact,
        json::member(args, "max_replacements") != null, max_count) {
        format(message, "Replacement count mismatch: found ", count, " replacements");
        return false;
    }
    return true;
}
