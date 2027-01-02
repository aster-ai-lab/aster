// Unified diffs are interpreted against the selected file only. File headers
// never choose a path. Hunk coordinates and the context on both sides must
// agree exactly with the source and with every preceding hunk.
namespace patchtext;
import std;
import .file_text;

struct Hunk {
    old: i64 = 0,
    fresh: i64 = 0,
    remove: i64 = 0,
    add: i64 = 0,
    old_eof: bool = false,
    new_eof: bool = false,
    previous: u8 = 0,
}

fn span(word: const u8[:], prefix: u8, offset: i64&, count: i64&) -> bool {
    if word.len < 2 || word[0] != prefix { return false; }
    let first, n, explicit = split_once(word[1..], ',');
    for c in first { if !ascii::is_digit(c) { return false; } }
    for c in n { if !ascii::is_digit(c) { return false; } }
    let start, valid = parse_int(first);
    let length, ok = parse_int(n);
    if !valid || (explicit && !ok) { return false; }
    count = if explicit { length } else { 1 };
    if start < 0 || count < 0 || (start == 0 && count != 0) { return false; }
    offset = if count == 0 { start } else { start - 1 };
    return true;
}

fn is_context_header(line: const u8[:]) -> bool {
    if line == "@@" { return true; }
    return starts_with(line, "@@ ") && find(line[2..], "@@") < 0;
}

fn next_line(data: const u8[:], pos: i64, limit: i64&) -> i64 {
    limit = line_end(data, pos);
    return min(data.len, limit + 1);
}

// Resolve a context-only hunk header (`@@` or `@@ <section>`) by finding a
// single exact forward match of its context/removal lines in `source`.
fn resolve_context_hunk(source: const u8[:], input_at: i64, old: i64, produced: i64,
                        patch: const u8[:], body_start: i64, h: Hunk&, error: u8[>..]&) -> bool {
    var remove = 0;
    var add = 0;
    var needle: u8[>..] = [];
    var scan = body_start;
    while scan < patch.len {
        var end = 0;
        let next = next_line(patch, scan, end);
        let line = patch[scan..end];
        if starts_with(line, "@@") { break; }
        scan = next;
        if line == "\\ No newline at end of file" { continue; }
        if line.len == 0 || (line[0] != '+' && line[0] != '-' && line[0] != ' ') {
            error.append("Expected a context, removal, or addition line");
            return false;
        }
        if line[0] != '+' {
            if remove > 0 { needle.push('\n'); }
            needle.append(line[1..]);
            remove++;
        }
        if line[0] != '-' { add++; }
    }
    if remove == 0 {
        error.append("Context-only hunk requires context or removal lines");
        return false;
    }
    // Build line-start offsets for the remaining source from `input_at`.
    var starts: i64[>..] = [];
    var ends: i64[>..] = [];
    var pos = input_at;
    while pos < source.len {
        var end = 0;
        let next = next_line(source, pos, end);
        starts.push(pos);
        ends.push(end);
        pos = next;
    }
    var hits = 0;
    var matched_idx = -1;
    if starts.len >= remove {
        for i in starts.len - remove + 1 {
            let candidate = source[starts[i]..ends[i + remove - 1]];
            if candidate == needle[..] {
                hits++;
                matched_idx = i;
                if hits > 1 { break; }
            }
        }
    }
    if hits == 0 {
        error.append("Context-only hunk did not match source");
        return false;
    }
    if hits > 1 {
        error.append("Ambiguous context-only hunk; provide @@ -old,count +new,count @@ line numbers");
        return false;
    }
    h = Hunk { old: old + matched_idx, fresh: produced + matched_idx, remove: remove, add: add, .. };
    return true;
}

fn header(line: const u8[:], h: Hunk&) -> bool {
    if !starts_with(line, "@@") { return false; }
    let end = find(line[2..], "@@");
    if end < 0 { return false; }
    let fields = trim(line[2..2 + end]);
    var cut = 0;
    while cut < fields.len && fields[cut] != ' ' && fields[cut] != '\t' { cut++; }
    if cut >= fields.len { return false; }
    h = Hunk { .. };
    return span(fields[..cut], '-', h.old, h.remove) && span(trim(fields[cut..]), '+', h.fresh, h.add);
}

fn consumed(h: const Hunk&, eof: bool, terminated: bool, trailing: bool&) -> bool {
    if h.remove != 0 || h.add != 0 { return false; }
    if h.old_eof && (!eof || terminated) { return false; }
    if h.new_eof && !eof { return false; }
    if h.new_eof { trailing = false; }
    else if h.old_eof { trailing = true; }
    return true;
}

fn line_end(data: const u8[:], pos: i64) -> i64 {
    let n = find(data[pos..], "\n");
    return if n < 0 { data.len } else { pos + n };
}

fn apply(original: const u8[:], diff: const u8[:], out: u8[>..]&, error: u8[>..]&) -> bool {
    let style = textops::newline(original);
    if style == textops::UNSAFE || contains(diff, 0) || diff.len > 16777216 {
        error.append("Unsafe source line endings or invalid diff");
        return false;
    }
    let ending = if style == textops::CRLF { "\r\n" } else { "\n" };
    let terminated = ends_with(original, "\n");
    var trailing = terminated || original.len == 0;
    let source = textops::convert(original, textops::LF);
    let patch = textops::convert(diff, textops::LF);
    if contains(patch, '\r') { error.append("Unsupported carriage return in patch"); return false; }
    var input_at = 0;
    var cursor = 0;
    var old = 0;
    var produced = 0;
    var count = 0;
    var h = Hunk { .. };
    while cursor < patch.len {
        let end = line_end(patch, cursor);
        let line = patch[cursor..end];
        cursor = min(patch.len, end + 1);
        if starts_with(line, "@@") {
            if count > 0 && !consumed(h, input_at == source.len, terminated, trailing) {
                error.append("Hunk count or end-of-file mismatch");
                return false;
            }
            if is_context_header(line) {
                if !resolve_context_hunk(source, input_at, old, produced, patch, cursor, h, error) {
                    return false;
                }
            } else if !header(line, h) || h.old < old || h.old > source.len {
                error.append("Invalid or overlapping hunk range");
                return false;
            }
            while old < h.old {
                if input_at >= source.len { error.append("Hunk outside source"); return false; }
                let limit = line_end(source, input_at);
                if produced > 0 { out.append(ending); }
                out.append(source[input_at..limit]);
                produced++;
                old++;
                input_at = min(source.len, limit + 1);
            }
            if h.fresh != produced { error.append("New hunk range disagrees with preceding changes"); return false; }
            count++;
            continue;
        }
        if count == 0 { continue; }
        if line == "\\ No newline at end of file" {
            if h.previous == 0 { error.append("Misplaced no-newline marker"); return false; }
            if h.previous != '+' { h.old_eof = true; }
            if h.previous != '-' { h.new_eof = true; }
            h.previous = 0;
            continue;
        }
        if line.len == 0 || (line[0] != '+' && line[0] != '-' && line[0] != ' ') {
            error.append("Expected a context, removal, or addition line");
            return false;
        }
        let kind = line[0];
        h.previous = kind;
        if kind != '+' {
            if input_at >= source.len || h.remove == 0 || h.old_eof { error.append("Unexpected source line"); return false; }
            let limit = line_end(source, input_at);
            if line[1..] != source[input_at..limit] { format(error, "Patch does not match source line ", old + 1); return false; }
            input_at = min(source.len, limit + 1);
            old++;
            h.remove--;
        }
        if kind != '-' {
            if h.add == 0 || h.new_eof { error.append("Unexpected result line"); return false; }
            if produced > 0 { out.append(ending); }
            out.append(line[1..]);
            if out.len > textops::MAX_TEXT { error.append("Patched file exceeds 8 MiB"); return false; }
            produced++;
            h.add--;
        }
    }
    if count == 0 || !consumed(h, input_at == source.len, terminated, trailing) {
        error.append("Missing hunk or inconsistent counts or newline markers");
        return false;
    }
    if input_at < source.len {
        if produced > 0 { out.append(ending); }
        out.append(textops::convert(source[input_at..], style)[..]);
    } else if produced > 0 && trailing { out.append(ending); }
    if out.len > textops::MAX_TEXT { error.append("Patched file exceeds 8 MiB"); return false; }
    return true;
}
