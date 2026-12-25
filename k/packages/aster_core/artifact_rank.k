// Rank only already selected session outputs. This index has no workspace
// owner, embedding worker, disk generation or cross-session cache.
namespace artifact_rank;
import std;
import text.unicode;
import .retrieval;
import .memory_record;
import .value;

fn fence(line: const u8[:]) -> i64 {
    if line.len < 3 || (line[0] != 96 && line[0] != '~') { return 0; }
    var count = 1;
    while count < line.len && line[count] == line[0] { count++; }
    return if count >= 3 { count } else { 0 };
}

fn chunks(index: retrieval::Index&, file: const u8[:], raw: const u8[:]) {
    let sha = retrieval::digest(raw);
    var start = 0;
    var pos = 0;
    var line = 1;
    var first = 1;
    var marker: u8 = 0;
    var opened = 0;
    let before = index.chunks.len;
    while pos < raw.len && index.chunks.len < before + 256 {
        var end = pos;
        while end < raw.len && raw[end] != '\n' && end - pos < 12288 { end++; }
        if end < raw.len && raw[end] == '\n' { end++; }
        while end < raw.len && end > pos && unicode::is_cont(raw[end]) { end--; }
        let text = trim(raw[pos..end]);
        let width = fence(text);
        let heading = starts_with(text, "#");
        let split_here = if opened > 0 { end - start > 12288 }
            else { line - first >= 40 || end - start > 4096 || heading || (width > 0 && line - first >= 36) };
        if pos > start && split_here {
            retrieval::add_chunk(index, file, raw, start, pos, first, max(first, line - 1), sha, true);
            start = pos;
            first = line;
            if index.chunks.len >= before + 256 { break; }
        }
        if width > 0 {
            if opened == 0 { opened = width; marker = text[0]; }
            else if marker == text[0] && width >= opened && text.len == width { opened = 0; }
        }
        if raw[end - 1] == '\n' { line++; }
        pos = end;
    }
    if start < pos && index.chunks.len < before + 256 {
        let last = if raw[pos - 1] == '\n' { max(first, line - 1) } else { line };
        retrieval::add_chunk(index, file, raw, start, pos, first, last, sha, true);
    }
}

// One Unicode scalar fits in 21 bits. Three fit in one signed 64-bit key.
fn grams(text: const u8[:], keys: i64[>..]&) {
    var previous: i64 = 0;
    var count = 0;
    each_utf8(text) { cp =>
        let key = previous * 2097152 + (cp as i64);
        previous = key % 4398046511104;
        count++;
        if count >= 3 && key != 140737555464224 { keys.push(key); }
    }
    sort(keys[..]) { a,b => a < b }
}

fn overlap(needle: const i64[:], haystack: const u8[:]) -> f64 {
    if needle.len == 0 { return 0.0; }
    var values: i64[>..] = [];
    grams(haystack, values);
    var hit = 0;
    var n = 0;
    var j = 0;
    for gram,i in needle {
        if i > 0 && needle[i-1] == gram { continue; }
        n++;
        while j < values.len && values[j] < gram { j++; }
        if j < values.len && values[j] == gram { hit++; }
    }
    return (hit as f64) / n;
}

fn fuzzy(line: const u8[:], term: const u8[:]) -> i64 {
    if term.len < 3 || term.len > line.len { return 0; }
    var at = 0;
    var first = 0;
    var last = 0;
    var bonus = 0;
    var length = 0;
    for c,i in line {
        if c != term[at] { continue; }
        if at == 0 { first = i; }
        else if i == last + 1 { bonus++; }
        if !unicode::is_cont(c) { length++; }
        last = i;
        at++;
        if at == term.len {
            if length < 3 { return 0; }
            return max(0, 3 * length + bonus - (last + 1 - first - term.len));
        }
    }
    return 0;
}

fn line_score(text: const u8[:], query: const u8[:], loose: bool) -> i64 {
    let row = memory::folded(text, true);
    if find(row, query) >= 0 { return query.len * 4 + 1; }
    var score = 0;
    var searched = 0;
    each_split(query, ' ') { term =>
        if term.len > 0 && searched < 6 {
            if find(row, term) >= 0 { score += term.len * 2; }
            else if loose { score += fuzzy(row, term); }
            searched++;
        }
    }
    return score;
}

fn rank(index: const retrieval::Index&, query: const u8[:], results: retrieval::Rank[>..]&) -> const u8[:] {
    retrieval::bm25(index, query, results);
    if results.len > 0 { return "bm25"; }
    let normalized = memory::folded(query, true);
    if normalized.len == 0 { return "fallback_head_tail"; }
    var tokens: i64[>..] = [];
    grams(normalized, tokens);
    for item,i in index.chunks {
        let row = memory::folded(retrieval::content(index, item), true);
        let literal = find(row, normalized) >= 0;
        var count = 0;
        var hits = 0;
        each_split(normalized[..], ' ') { term =>
            if term.len > 0 && count < 64 {
                count++;
                if find(row, term) >= 0 { hits++; }
            }
        }
        let ratio = overlap(tokens, row);
        if literal || hits > 0 || ratio >= 0.34 {
            let score = (if literal { 2.0 } else { 0.0 }) + (hits as f64) / max(1, count) + ratio;
            results.push(retrieval::Rank { doc: i, score: score });
        }
    }
    retrieval::sort_rank(results);
    if results.len > 0 { return "trigram"; }
    for i in min(index.chunks.len, 256) {
        var best = 0;
        var n = 0;
        each_split(retrieval::content(index, index.chunks[i]), '\n') { line =>
            if n < 64 { best = max(best, line_score(line, normalized, true)); }
            n++;
        }
        if best > 0 { results.push(retrieval::Rank { doc: i, score: best }); }
    }
    retrieval::sort_rank(results);
    return if results.len > 0 { "fuzzy" } else { "fallback_head_tail" };
}

fn snippet(raw: const u8[:], first: i64, query: const u8[:], context: i64, budget: i64, out: u8[>..]&) {
    let lines = split(raw, '\n');
    if lines.len == 0 { return; }
    let normalized = memory::folded(query, true);
    var best = -1;
    var at = 0;
    for line,i in lines {
        let score = line_score(line, normalized, true);
        if score > best { best = score; at = i; }
    }
    let radius = min(context, max(0, (budget / 420 - 1) / 2));
    let start = out.len;
    for i in max(0, at - radius)..min(lines.len, at + radius + 1) {
        if lines[i].len == 0 && i + 1 == lines.len { break; }
        let left = budget - (out.len - start) - 32;
        if left < 1 { break; }
        format(out, if i == at { ">" } else { " " }, first + i, " | ", unicode::truncate_utf8(lines[i], min(left,400)), "\n");
    }
}

fn preview(content: const u8[:], out: u8[>..]&, head: i64, tail: i64) -> i64 {
    let front = unicode::truncate_utf8(content, head);
    var start = max(front.len, content.len - tail);
    while start < content.len && unicode::is_cont(content[start]) { start++; }
    out.append(front);
    if start > front.len {
        format(out, "\n\n[tool output bounded by aster.code.tool-result-transform.v1: omitted ", start - front.len,
            " bytes between retained head/tail regions]\n\n");
    }
    out.append(content[start..]);
    return front.len + content.len - start;
}

fn render(index: const retrieval::Index&, query: const u8[:], limit: i64, context: i64, scope: const u8[:],
    searched: i64, original: const u8[:], out: u8[>..]&) {
    var results: retrieval::Rank[>..] = [];
    let tier = rank(index, query, results);
    let n = min(limit, results.len);
    let intent = original.len > 0;
    let label = value::quoted(unicode::truncate_utf8(query, 256));
    if n == 0 {
        if intent {
            format(out, "[intent filter (fallback_head_tail): 0 matches for ", label[..], " in ", original.len, " bytes]\n");
            preview(original, out, 6200, 3100);
        } else { format(out, "No ranked matches for ", label[..], " in ", scope, " (searched ", searched, " artifact(s))"); }
        return;
    }
    if intent {
        format(out, "[intent filter (", tier, "): top ", n, " of ", index.chunks.len, " chunks for ", label[..],
            " (original ", original.len, " bytes)]\n");
    } else {
        format(out, "[artifact bm25 (", tier, "): ", n, " hit(s) across ", searched, " artifact(s) (", index.chunks.len, " chunks)]\n");
    }
    let budget = (15600 - out.len) / n;
    for i in n {
        let chunk = index.chunks[results[i].doc];
        let start = out.len;
        format(out, "\n[#", i + 1, " ");
        if !intent { format(out, retrieval::filename(index, chunk), " "); }
        format(out, "L", chunk.line, "-L", chunk.last, "]\n");
        snippet(retrieval::content(index, chunk), chunk.line, query, context, budget - (out.len - start), out);
    }
}
