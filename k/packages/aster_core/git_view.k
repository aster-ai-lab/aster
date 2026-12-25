// Protocol text for paged Git collections. URL sanitization always runs
// before interpolation, including on cursors that skip the first remote.
namespace gitview;
import std;
import json;
import text.unicode;
import .value;
import .config;
import .permission_rules;
import .listing;

fn remote_url(raw: const u8[:]) -> u8[>..] {
    var end = 0;
    while end < raw.len && raw[end] != '?' && raw[end] != '#' { end++; }
    let base = raw[..end];
    let sep = find(base, "://");
    let start = if sep < 0 { 0 } else { sep + 3 };
    let scheme = if sep > 0 { permissions::lowercase(base[..sep]) } else { str("") };
    var authority = start;
    var at = -1;
    while authority < base.len && base[authority] != '/' && base[authority] != '\\' {
        if base[authority] == '@' { at = authority; }
        authority++;
    }
    if at < 0 { return str(base); }
    var result = str(base[..start]);
    if scheme[..] != "https" && scheme[..] != "http" {
        let user, _, _ = split_once(base[start..at], ':');
        if user.len > 0 && !contains(user, '@') { format(result, user, "@"); }
    }
    result.append(base[at + 1..]);
    return result;
}

fn remote(row: const u8[:], filter: const u8[:], out: u8[>..]&) -> bool {
    let name, rest, ok = split_once(row, '\t');
    if !ok || !config::clean(name) || name.len == 0 || (filter.len > 0 && name != filter) { return false; }
    let direction = if ends_with(rest, " (fetch)") { " (fetch)" } else if ends_with(rest, " (push)") { " (push)" } else { "" };
    let url = rest[..rest.len - direction.len];
    if !config::clean(url) || url.len == 0 { return false; }
    format(out, name, "\t", remote_url(url)[..], direction);
    return true;
}

fn window(args: json::Node?, log: bool, w: listing::Window&, out: u8[>..]&) -> bool {
    w.limit = if log { 10 } else { 50 };
    if !listing::page(args, w, out) { return false; }
    if !json::member(args, "limit") && json::member(args, "max_count") {
        w.limit = value::number(args, "max_count");
        if w.limit <= 0 { out.append("max_count must be a positive integer"); return false; }
    }
    w.limit = min(w.limit, 200);
    if log && w.offset > 5000 { out.append("cursor exceeds the maximum log scan of 5000 entries"); return false; }
    return true;
}

fn worktrees(raw: const u8[:]) -> u8[>..] {
    var text: u8[>..] = [];
    var path: u8[>..] = [];
    var suffix: u8[>..] = [];
    each_split(raw, 0) { field =>
        if starts_with(field, "worktree ") {
            if path.len > 0 { format(text, "  ", path[..], suffix[..], "\0"); }
            path.clear();
            suffix.clear();
            path.append(field[9..]);
        } else if starts_with(field, "branch refs/heads/") { format(suffix, " [", field[18..], "]"); }
        else if field == "detached" { suffix.append(" (detached)"); }
        else if field == "bare" { suffix.append(" (bare)"); }
    }
    if path.len > 0 { format(text, "  ", path[..], suffix[..], "\0"); }
    return text;
}

fn rows(cmd: const u8[:], w: listing::Window, raw: const u8[:], filter: const u8[:], out: u8[>..]&) -> bool {
    let log = cmd == "log";
    let label = if log { "commits" } else if cmd == "branch" { "branches" }
        else if cmd == "remote" { "remotes" } else if cmd == "worktree" { "worktrees" } else { "stashes" };
    let entries = if cmd == "worktree" { worktrees(raw) } else { str(raw) };
    var count = 0;
    var shown = 0;
    var page: u8[>..] = [];
    for item in split(entries[..], if log || cmd == "worktree" { 0 } else { '\n' }) {
        if item.len == 0 { continue; }
        var rendered: u8[>..] = [];
        if cmd == "remote" && !remote(item, filter, rendered) { continue; }
        if count >= w.offset && shown < w.limit {
            if shown > 0 { page.append(if log { "\n\n" } else { "\n" }); }
            if cmd == "remote" { page.append(rendered[..]); }
            else if cmd == "stash" { format(page, count, ": ", item); }
            else { page.append(item); }
            shown++;
        }
        count++;
    }
    if !listing::check_offset(w, count, out) { return false; }
    if count == 0 {
        if cmd == "remote" { out.append("No remotes configured."); }
        else { format(out, "No ", label, " found."); }
        return true;
    }
    if log { format(out, "Commit log (", shown, " entries from offset ", w.offset, "):\n\n"); }
    else if cmd == "worktree" { format(out, "Worktrees (", shown, " of ", count, "):\n"); }
    else if cmd == "branch" { out.append("Branches:\n"); }
    else if cmd == "remote" { out.append("Remotes:\n"); }
    else { out.append("Stashes:\n"); }
    out.append(page[..]);
    if w.offset + shown < count { format(out, "\nMore ", label, " available; continue with cursor=", w.offset + shown); }
    return true;
}

fn diff(args: json::Node?, data: const u8[:], out: u8[>..]&) -> bool {
    if trim(data).len == 0 { out.append("No changes."); return true; }
    let first = if json::member(args, "byte_offset") { value::number(args, "byte_offset", -1) } else { 0 };
    let requested = if json::member(args, "max_bytes") { value::number(args, "max_bytes") } else { 65536 };
    if requested < 256 { out.append("max_bytes must be an integer of at least 256"); return false; }
    if first < 0 || first > data.len || (first < data.len && unicode::is_cont(data[first])) {
        out.append("byte_offset is outside the diff or not on a UTF-8 boundary");
        return false;
    }
    let text = unicode::truncate_utf8(data[first..], min(requested, 102400));
    out.append(text);
    let next = first + text.len;
    if next < data.len { format(out, "\n\n... (more diff available; continue with byte_offset=", next, ")\n"); }
    return true;
}
