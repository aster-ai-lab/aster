namespace artifact_view;
import std;
import json;
import sync;
import aster_schema;
import .turn;
import .value;
import .listing;
import .read_page;
import .artifacts;
import .artifact_rank;
import .retrieval;

fn valid_intent(args: json::Node?, out: u8[>..]&) -> bool {
    let raw = json::member(args, "intent");
    guard raw else { return true; }
    match raw.val { Null => { return true; }, _ => {}, }
    let s, ok = json::as_string(raw);
    if !ok { out.append("intent must be a string"); return false; }
    if trim(s).len == 0 { out.append("intent must not be empty"); return false; }
    if trim(s).len > 512 { out.append("intent exceeds the 512-byte limit"); return false; }
    return true;
}

fn footer(out: u8[>..]&, path: const u8[:]) {
    format(out, "\n\n[Full output artifact: ", path,
        " — page it with read (file_path=this URI, offset) or search (mode=grep or bm25, path=this URI)]");
}

// Never issue a URI until the unabridged, pre-transform content is retained.
fn filter(run: const agent::Run&, name: const u8[:], query: const u8[:], result: u8[>..]&) {
    let intent = query.len > 0;
    if run.outputs.id == 0 || result.len <= (if intent { 4096 } else { 16384 }) { return; }
    var out: u8[>..] = [];
    var path: u8[>..] = [];
    var shown = 0;
    if !intent { shown = artifact_rank::preview(result, out, 10582, 5290); }
    if !artifacts::retain(run, name, result, shown, path) {
        if result.len <= 16384 { return; }
        if intent { artifact_rank::preview(result, out, 10582, 5290); }
        out.append("\n[Full output could not be retained within session limits.]");
    } else {
        if intent {
            var idx = retrieval::Index { chunks: [], paths: [], texts: [], terms: [], vectors: [], owner: [], fingerprint: [], generation: [], .. };
            artifact_rank::chunks(idx, path, result);
            artifact_rank::render(idx, query, 5, 4, path, 1, result, out);
        }
        footer(out, path);
    }
    result.clear();
    result.append(out[..]);
}

fn read(run: const agent::Run&, path: const u8[:], args: json::Node?, out: u8[>..]&) -> bool {
    if artifacts::target(path) != 3 || json::member(args, "files") {
        out.append("read requires a single artifact URI with a complete 64-character lowercase SHA-256 digest");
        return false;
    }
    var range = readpage::Range { .. };
    if !readpage::window(args, false, range) { out.append("Invalid read range"); return false; }
    var bag = artifacts::Bag { .. };
    if !artifacts::retrieve(run, bag) { out.append("Cannot read session artifacts"); return false; }
    for item in bag.entries {
        if item.path[..] == path {
            var page = readpage::Page { .. };
            if !readpage::numbered(artifacts::data(bag, item), range, page, out, false) { return false; }
            out.append(page.text[..]);
            return true;
        }
    }
    format(out, path, " is not retained in this session");
    return false;
}

fn grep(run: const agent::Run&, args: json::Node?, bag: const artifacts::Bag&, selected: const i64[:], cut: bool, out: u8[>..]&) -> bool {
    let mode = value::text(args, "output_mode");
    let query = value::text(args, "query");
    var window = listing::Window { .. };
    if !listing::page(args, window, out) { return false; }
    var g = listing::Grep { window: window, paths: mode == "count" || mode == "files_with_matches",
        count: mode == "count", summary: mode == "summary", cut: cut, budget: 61440, .. };
    if !listing::grep_options(args, g, out) { return false; }
    g.context = min(g.context, 8);
    let sensitive, specified = json::as_bool(json::member(args, "case_sensitive"));
    let pattern = if specified && !sensitive { str("(?i)", query) } else { str(query) };
    var issue: u8[>..] = [];
    var expression = patterns::compile_line(pattern, issue);
    if issue.len > 0 { out.append("Invalid search expression"); return false; }
    var clock = listing::Index { started: clock_ns(), .. };
    for i in selected {
        let item = bag.entries[i];
        if !listing::inspect(run, clock, g, expression, item.path, artifacts::data(bag, item), out) { return false; }
        if listing::timed_out(clock) { g.cut = true; break; }
    }
    if g.summary {
        format(out, g.hits, " matching line(s) in ", g.files, " artifact(s) (searched ", selected.len, ")");
        if g.cut { out.append(" (scan truncated by backend limits)"); }
        return true;
    }
    return listing::summary(g, query, out);
}

fn search(run: const agent::Run&, path: const u8[:], args: json::Node?, out: u8[>..]&) -> bool {
    let kind = artifacts::target(path);
    let mode = value::text(args, "mode");
    let query = value::text(args, "query");
    if kind == 0 || (mode != "grep" && mode != "bm25") || trim(query).len == 0 || query.len > 2048 {
        out.append("Use mode=grep or bm25 with a valid tool output path and nonempty query up to 2048 bytes");
        return false;
    }
    var bag = artifacts::Bag { .. };
    if !artifacts::retrieve(run, bag) { out.append("Cannot read session artifacts"); return false; }
    var selected: i64[>..] = [];
    var bytes = 0;
    var cut = false;
    for step in bag.entries.len {
        let i = bag.entries.len - 1 - step;
        let item = bag.entries[i];
        if (kind == 2 && item.tool[..] != path[artifacts::PREFIX.len..]) || (kind == 3 && item.path[..] != path) { continue; }
        if bytes + item.length > 4194304 && selected.len > 0 { cut = true; break; }
        selected.push(i);
        bytes += item.length;
    }
    if kind == 3 && selected.len == 0 { format(out, path, " is not retained in this session"); return false; }
    if mode == "grep" { return grep(run, args, bag, selected, cut, out); }
    let limit = if json::member(args, "limit") { value::number(args, "limit") } else { 5 };
    let context = if json::member(args, "context") { value::number(args, "context", -1) } else { 4 };
    if limit < 1 || limit > 20 || context < 0 || context > 12 {
        out.append("Artifact bm25 limit must be 1 to 20 and context 0 to 12"); return false;
    }
    var idx = retrieval::Index { chunks: [], paths: [], texts: [], terms: [], vectors: [], owner: [], fingerprint: [], generation: [], .. };
    for i in selected {
        if sync::cancel_token_is_canceled(run.cancel) { return false; }
        let item = bag.entries[i];
        artifact_rank::chunks(idx, item.path, artifacts::data(bag, item));
    }
    artifact_rank::render(idx, query, limit, context, path, selected.len, "", out);
    if cut { out.append(" (scan truncated by backend limits)"); }
    return true;
}
