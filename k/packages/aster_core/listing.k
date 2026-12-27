// Stable, scoped pagination for ls, glob and grep. Build the visible
// inventory before applying offsets so denied names cannot affect cursors.
namespace listing;
import std;
import json;
import os;
import sync;
import path;
import aster_schema;
import text.unicode;
import aster_os;
import .turn;
import .workspace;
import .memory_record;
import .retrieval;
import .policy;
import .value;
import .store;
import .config;

struct Window {
    offset: i64 = 0,
    limit: i64 = 200,
}

fn page(args: json::Node?, window: Window&, error: u8[>..]&) -> bool {
    if json::member(args, "limit") {
        let count = value::number(args, "limit");
        if count <= 0 { error.append("limit must be a positive integer"); return false; }
        window.limit = min(count, 1000);
    }
    let cursor = json::member(args, "cursor");
    if cursor {
        let name, string = json::as_string(cursor);
        if !string { window.offset = value::number(args, "cursor", -1); }
        else if trim(name).len > 0 {
            for c in name { if !ascii::is_digit(c) { error.append("cursor is invalid or expired"); return false; } }
            let offset, ok = parse_int(name);
            window.offset = if ok { offset } else { -1 };
        }
        if window.offset < 0 { error.append("cursor must be a non-negative integer string"); return false; }
    }
    return true;
}

fn check_offset(w: Window, total: i64, out: u8[>..]&) -> bool {
    if w.offset <= total { return true; }
    out.clear();
    format(out, "cursor offset ", w.offset, " exceeds result length ", total);
    return false;
}

fn size_label(bytes: i64) -> u8[>..] {
    if bytes < 1024 { return str(bytes, "B"); }
    let unit = if bytes < 1048576 { 1024 } else if bytes < 1073741824 { 1048576 } else { 1073741824 };
    let label = if unit == 1024 { "KB" } else if unit == 1048576 { "MB" } else { "GB" };
    // Round to nearest tenth with ties to even. Splitting the remainder
    // before multiplying avoids overflow for very large sparse files.
    let part = (bytes % unit) * 10;
    var tenths = (bytes / unit) * 10 + part / unit;
    if part % unit > unit / 2 || (part % unit == unit / 2 && tenths % 2 == 1) { tenths++; }
    return str(tenths / 10, ".", tenths % 10, label);
}

// A double star consumes zero or more complete path components. The
// finite-state scan does not recursively retry every wildcard combination.
fn glob_path(pattern: const u8[:], relative: const u8[:]) -> bool {
    if find(pattern, "**") < 0 { return path::match_glob(pattern, relative); }
    let expressions = split(pattern, '/');
    if expressions.len > 128 { return false; }
    var states: bool[129] = [false; 129];
    states[0] = true;
    for name in split(relative, '/') {
        var next: bool[129] = [false; 129];
        for expr, i in expressions {
            if !states[i] { continue; }
            if expr == "**" { states[i + 1] = true; next[i] = true; }
            else if path::match_glob(expr, name) { next[i + 1] = true; }
        }
        states = next;
    }
    for expr, i in expressions { if states[i] && expr == "**" { states[i + 1] = true; } }
    return states[expressions.len];
}

fn matches(pattern: const u8[:], relative: const u8[:], filename: const u8[:], basename: bool) -> bool {
    if pattern.len == 0 { return true; }
    let left, choices, open = split_once(pattern, '{');
    let list, right, close = split_once(choices, '}');
    if open && close {
        for part in split(list, ',') {
            let piece = str(left, part, right);
            if glob_path(piece, relative) || (basename && glob_path(piece, filename)) { return true; }
        }
        return false;
    }
    return glob_path(pattern, relative) || (basename && glob_path(pattern, filename));
}

struct Node {
    start: i64,
    length: i64,
    key: i64,
    folded: i64,
    dir: bool,
}

root struct Index {
    rows: Node[>..] = [],
    bytes: u8[>..] = [],
    names: u8[>..] = [],
    count: i64 = 0,
    cut: bool = false,
    files: i64 = 0,
    folder: bool = false,
    glob: bool = false,
    started: i64 = 0,
}

fn name(idx: const Index&, item: Node) -> const u8[:] { return idx.bytes[item.start..item.start + item.length]; }

fn record(idx: Index&, relative: const u8[:], directory: bool) {
    let key = if idx.folder { memory::folded(relative) } else { str("") };
    let row = Node { start: idx.bytes.len, length: relative.len, key: idx.names.len,
        folded: key.len, dir: directory };
    idx.rows.push(row);
    idx.bytes.append(relative);
    idx.names.append(key[..]);
}

fn order(idx: Index&) {
    if idx.folder {
        sort(idx.rows[..]) { a, b =>
            let cmp = compare(idx.names[a.key..a.key + a.folded], idx.names[b.key..b.key + b.folded]);
            (a.dir && !b.dir) || (a.dir == b.dir && (cmp < 0 || (cmp == 0 &&
                compare(idx.bytes[a.start..a.start + a.length], idx.bytes[b.start..b.start + b.length]) < 0)))
        }
    } else {
        sort(idx.rows[..]) { a, b =>
            compare(idx.bytes[a.start..a.start + a.length], idx.bytes[b.start..b.start + b.length]) < 0
        }
    }
}

fn timed_out(idx: const Index&) -> bool { return clock_ns() - idx.started >= 10000000000; }

fn inventory(run: const agent::Run&, root: const u8[:], pattern: const u8[:], idx: Index&) -> bool {
    var walker = retrieval::Scanner { paths: [], rules: [], dirs: [], .. };
    walker.dirs.push(retrieval::Directory { offset: 0, length: 0, depth: 0, parent: -1, .. });
    let grep = !idx.glob && !idx.folder;
    let git = stat_kind(config::join_path(run.workspace, ".git"), false) != 0;
    var cursor = 0;
    while cursor < walker.dirs.len {
        let active = cursor;
        let current = walker.dirs[cursor];
        cursor++;
        if sync::cancel_token_is_canceled(run.cancel) { return false; }
        let base = str(walker.paths[current.offset..current.offset + current.length]);
        var dir: u8[>..] = [];
        if !tools::resolve(root, if base.len > 0 { base[..] } else { "." }, false, dir) { idx.cut = true; continue; }
        var entries: dirscan::Entry[>..] = [];
        if stat_kind(dir, false) != 2 || !dirscan::read(dir, entries) {
            if current.depth == 0 { return false; }
            idx.cut = true;
            continue;
        }
        if grep && git {
            var local: u8[>..] = [];
            let file = config::join_path(dir, ".gitignore");
            if !tools::read_blocked(run, file) && store::read_bounded(file, 65536, local) && walker.rules.len + local.len < 4194304 {
                walker.dirs[active].ignore_at = walker.rules.len;
                walker.dirs[active].ignore_len = local.len;
                walker.rules.append(local[..]);
            }
        }
        sort(entries[..]) { a, b => compare(a.name[..], b.name[..]) < 0 }
        for entry in entries {
            if sync::cancel_token_is_canceled(run.cancel) { return false; }
            if idx.files >= 20000 || idx.count >= 100000 || idx.bytes.len + idx.names.len + walker.paths.len >= 33554432 ||
                timed_out(idx) { idx.cut = true; return true; }
            idx.count++;
            let leaf = entry.name[..];
            if leaf.len == 0 || (entry.kind != 1 && entry.kind != 2) || !tools::safe_component(leaf) || !unicode::valid_utf8(leaf) { continue; }
            let relative = if base.len == 0 { str(leaf) } else { str(base[..], "/", leaf) };
            var path: u8[>..] = [];
            if !tools::resolve(root, relative, false, path) || tools::read_blocked(run, path) { continue; }
            var ignore = false;
            var parent = active;
            while grep && parent >= 0 && !ignore {
                let rule = walker.dirs[parent];
                let begin = if rule.length == 0 { 0 } else { rule.length + 1 };
                if rule.ignore_len > 0 {
                    ignore = retrieval::ignored(walker.rules[rule.ignore_at..rule.ignore_at + rule.ignore_len], relative[begin..], leaf);
                }
                parent = rule.parent;
            }
            if ignore { continue; }
            if entry.kind == 2 && !idx.folder && (!idx.glob || contains(pattern, '/')) {
                if current.depth >= 48 || relative.len > 3800 { idx.cut = true; }
                else {
                    walker.dirs.push(retrieval::Directory { offset: walker.paths.len, length: relative.len,
                        depth: current.depth + 1, parent: active, .. });
                    walker.paths.append(relative[..]);
                }
            }
            if grep && entry.kind != 1 { continue; }
            if !idx.folder && !matches(pattern, relative, leaf, grep) { continue; }
            if entry.kind == 1 { idx.files++; }
            record(idx, relative, entry.kind == 2);
        }
    }
    return true;
}

fn relative_path(root: const u8[:], full: const u8[:]) -> u8[>..] {
    if !tools::inside(root, full) { return str(full); }
    if full.len <= root.len { return str(""); }
    var result: u8[>..] = [];
    for c in full[root.len..] {
        if result.len == 0 && path::is_sep(c) { continue; }
        result.push(if path::is_sep(c) { '/' } else { c });
    }
    return result;
}

fn files(idx: const Index&, w: Window, root: const u8[:], prefix: const u8[:], query: const u8[:], out: u8[>..]&) -> bool {
    let total = idx.rows.len;
    if !check_offset(w, total, out) { return false; }
    if idx.folder { format(out, "Directory: ", root, "\n"); }
    if total == 0 {
        if idx.folder { out.append("(empty directory)\n"); }
        else { format(out, "No files found matching pattern: ", query); }
    } else {
        let end = min(total, w.offset + w.limit);
        var next = w.offset;
        for i in w.offset..end {
            let item = idx.rows[i];
            let leaf = name(idx, item);
            if out.len > 255000 { break; }
            if idx.folder {
                let info, found = os::lstat(config::join_path(root, leaf));
                if !found || info.kind != (if item.dir { 2 } else { 1 }) {
                    out.clear();
                    out.append("Directory changed during listing");
                    return false;
                }
                format(out, if item.dir { "dir " } else { "file " }, size_label(info.size)[..], " ", leaf,
                    if item.dir { "/\n" } else { "\n" });
            } else {
                if i > w.offset { out.push('\n'); }
                if prefix.len > 0 { format(out, prefix, "/"); }
                out.append(leaf);
            }
            next++;
        }
        if idx.folder {
            format(out, next - w.offset, " of ", total, " entries\n");
            if next < total { format(out, "More entries available; continue with cursor=", next, "\n"); }
        } else {
            format(out, "\n\n", next - w.offset, " of ", total, " file(s) shown");
            if next < total { format(out, "\nMore files available; continue with cursor=", next); }
        }
    }
    if idx.cut { out.append("\n[scan truncated by backend limits]"); }
    return true;
}

struct Grep {
    hits: i64 = 0,
    files: i64 = 0,
    shown: i64 = 0,
    context: i64 = 0,
    bytes: i64 = 33554432,
    window: Window,
    paths: bool,
    count: bool,
    summary: bool,
    cut: bool = false,
    full: bool = false,
    budget: i64 = 258048,
}

fn trim_cr(raw: const u8[:]) -> const u8[:] {
    return if ends_with(raw, "\r") { raw[..raw.len - 1] } else { raw };
}

fn inspect(run: const agent::Run&, idx: const Index&, g: Grep&, expression: patterns::LineRegex&, display: const u8[:],
    data: const u8[:], out: u8[>..]&) -> bool {
    if data.len == 0 { return true; }
    let lines = split(data, '\n');
    let size = lines.len - (if data.len == 0 || ends_with(data, "\n") { 1 } else { 0 });
    var hits = 0;
    for i in size {
        if i % 128 == 0 {
            if sync::cancel_token_is_canceled(run.cancel) { return false; }
            if timed_out(idx) { g.cut = true; break; }
        }
        if !patterns::line_matches(expression, trim_cr(lines[i])) { continue; }
        hits++;
        if !g.paths && !g.summary && !g.full && policy::on_page(g.hits, g.window.offset, g.window.limit) {
            let at = out.len;
            for row in max(0, i - g.context)..min(size, i + g.context + 1) {
                let line = trim_cr(lines[row]);
                let part = unicode::truncate_utf8(line, 4096);
                format(out, if row == i { ">" } else { " " }, display, ":", row + 1, ": ", part, "\n");
                if part.len < line.len { g.cut = true; }
                if out.len > g.budget {
                    if g.shown > 0 { out.resize(at, 0); }
                    g.full = true;
                    break;
                }
            }
            if out.len > at {
                if g.context > 0 { out.append("--\n"); }
                g.shown++;
            }
        }
        g.hits++;
        if g.paths && !g.count { break; }
    }
    if hits > 0 {
        if g.paths && !g.full && policy::on_page(g.files, g.window.offset, g.window.limit) {
            if out.len > g.budget - 3048 { g.full = true; }
            else {
                if g.shown > 0 { out.push('\n'); }
                out.append(display);
                if g.count { format(out, ": ", hits, " matching line(s)"); }
                g.shown++;
            }
        }
        g.files++;
    }
    return true;
}

fn summary(g: Grep, pattern: const u8[:], out: u8[>..]&) -> bool {
    let total = if g.paths { g.files } else { g.hits };
    if !check_offset(g.window, total, out) { return false; }
    let next = g.window.offset + g.shown;
    if g.summary { format(out, g.hits, " matching line(s) in ", g.files, " file(s)"); }
    else if g.paths {
        if total == 0 { out.append("No matches found"); }
        else { format(out, "\n\n", g.shown, " of ", g.files, " matching file(s) shown"); }
        if next < total { format(out, "\nMore files available; continue with cursor=", next); }
    } else if total == 0 { format(out, "No matches found for pattern: ", pattern); }
    else {
        format(out, "\n", g.hits, " match(es) in ", g.files, " file(s)");
        if next < total { format(out, "\nMore matches available; continue with cursor=", next); }
    }
    if g.cut { out.append(" (output truncated)"); }
    return true;
}

fn grep_options(args: json::Node?, g: Grep&, out: u8[>..]&) -> bool {
    let context = if json::member(args, "context") { value::number(args, "context", -1) } else { 0 };
    if context < 0 || context > 1000 { out.append("Invalid context line count"); return false; }
    g.context = context;
    if g.summary && (g.window.limit != 200 || g.window.offset != 0 || trim(value::text(args, "cursor")).len > 0) {
        out.append("non-default limit and non-empty cursor require a paginated output_mode");
        return false;
    }
    let mode = value::text(args, "output_mode");
    if mode != "" && mode != "content" && !g.summary && !g.paths { out.append("Invalid grep output_mode"); return false; }
    return true;
}

fn list(run: const agent::Run&, args: json::Node?, search: bool, out: u8[>..]&) -> bool {
    let input = value::text(args, "path");
    let query = value::text(args, "query");
    let mode = value::text(args, "mode");
    let glob = search && mode == "glob";
    let filter = if glob { query } else if search { value::text(args, "include") } else { "" };
    if (search && (trim(query).len == 0 || query.len > 2048 || (!glob && mode != "grep"))) || filter.len > 2048 ||
        path::is_abs(filter) || contains(filter, 0) { out.append("Invalid search query or filter"); return false; }
    for part in split(filter, '/') { if part == ".." { out.append("Invalid relative glob"); return false; } }
    let sorting = value::text(args, "sort");
    if glob && json::member(args, "sort") && sorting != "path" && sorting != "backend" {
        out.append("sort must be 'path' or 'backend'");
        return false;
    }
    var w = Window { .. };
    if !page(args, w, out) { return false; }
    var idx = Index { folder: !search, glob: glob, started: clock_ns(), .. };
    var dir: u8[>..] = [];
    if !tools::resolve_for(run, if input.len == 0 { "." } else { input }, false, dir, false, true) || tools::read_blocked(run, dir) {
        out.append("Invalid or denied workspace path");
        return false;
    }
    let single = stat_kind(dir, false) == 1;
    let prefix = relative_path(run.workspace, dir);
    if single {
        if !search || glob { out.append("Expected a directory"); return false; }
        if matches(filter, prefix, path::base(prefix), true) { record(idx, prefix, false); }
    } else {
        if !inventory(run, dir, filter, idx) {
            out.append(if sync::cancel_token_is_canceled(run.cancel) { "Search cancelled" } else { "Directory traversal failed" });
            return false;
        }
        order(idx);
    }
    if !search || glob { return files(idx, w, dir, prefix, query, out); }
    let output = value::text(args, "output_mode");
    var g = Grep { window: w, paths: output == "count" || output == "files_with_matches", count: output == "count",
        summary: output == "summary", cut: idx.cut, .. };
    if !grep_options(args, g, out) { return false; }
    let sensitive, specified = json::as_bool(json::member(args, "case_sensitive"));
    let pattern = if specified && !sensitive { str("(?i)", query) } else { str(query) };
    var issue: u8[>..] = [];
    var expression = patterns::compile_line(pattern, issue);
    if issue.len > 0 { out.append("Invalid search expression"); return false; }
    for row in idx.rows {
        if sync::cancel_token_is_canceled(run.cancel) { return false; }
        if timed_out(idx) || g.bytes <= 0 { g.cut = true; break; }
        let leaf = name(idx, row);
        let display = if single || prefix.len == 0 { str(leaf) } else { str(prefix[..], "/", leaf) };
        var full: u8[>..] = [];
        var data: u8[>..] = [];
        if !tools::resolve_for(run, display, false, full) || tools::read_blocked(run, full) ||
            !store::read_bounded(full, min(g.bytes, 1048576), data) { g.cut = true; continue; }
        g.bytes -= data.len;
        if !tools::valid_text(data) { continue; }
        if !inspect(run, idx, g, expression, display, data, out) { return false; }
    }
    return summary(g, query, out);
}
