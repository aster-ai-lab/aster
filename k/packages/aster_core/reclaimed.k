// Keep reflog-only tips recoverable after "git worktree remove". Share the
// existing ref namespace with the Rust client so either arm can recover them.
namespace reclaimed;
import std;
import os;
import path;
import sync;
import aster_os;
import .config;
import .store;
import .git_tool;

const PREFIX = "refs/grok/reclaimed/";
const LIFETIME = 2592000;
const LIMIT = 4194304;

fn git(root: const u8[:], args: const u8[:], out: u8[>..]&, input: const u8[:] = "\n") -> bool {
    let token = sync::cancel_token_new();
    defer sync::cancel_token_release(token);
    return gitops::invoke(root, args, token, out, input);
}

fn oid(text: const u8[:]) -> bool {
    if text.len != 40 && text.len != 64 { return false; }
    var any = false;
    for c in text {
        if !contains("0123456789abcdef", c) { return false; }
        if c != '0' { any = true; }
    }
    return any;
}

fn component(name: const u8[:]) -> u8[>..] {
    var safe: u8[>..] = [];
    each_utf8(path::base(name)) { c =>
        if c <= 127 && (ascii::is_alnum(c as! u8) || c == '_') { safe.push(c as! u8); }
        else if safe.len > 0 { safe.push('-'); }
    }
    var n = safe.len;
    while n > 0 && safe[n-1] == '-' { n--; }
    if n == 0 { return str("worktree"); }
    return str(safe[..n]);
}

fn parse_log(file: const u8[:], ids: u8[>..]&) -> bool {
    var content: u8[>..] = [];
    if !store::read_bounded(file, LIMIT, content) { return false; }
    for line in split(content[..], '\n') {
        if line.len == 0 { continue; }
        let old, rest, first = split_once(line, ' ');
        let next, _, second = split_once(rest, ' ');
        if !first || !second { return false; }
        if oid(old) { format(ids, old, "\n"); }
        if oid(next) { format(ids, next, "\n"); }
        if ids.len > LIMIT { return false; }
    }
    return true;
}

fn preserve(root: const u8[:], registration: const u8[:]) -> bool {
    if stat_kind(config::join_path(registration, "reftable"), false) != 0 { return false; }
    var ids: u8[>..] = [];
    let logs = config::join_path(registration, "logs");
    if stat_kind(logs, false) == 0 { return true; }
    if !compare_or_read(logs, "", ids) { return false; }
    if ids.len == 0 { return true; }
    var graph: u8[>..] = [];
    if !git(root, "rev-list\0--parents\0--ignore-missing\0--stdin\0--not\0--all\0--", graph, ids) { return false; }
    if graph.len == 0 { return true; }
    // Every non-tip occurs at least once as a parent. Save only the tips,
    // using one transaction, and fail closed if git refuses any ref.
    var parents: u8[>..] = [];
    var candidates: u8[>..] = [];
    for line in split(graph[..], '\n') {
        if line.len == 0 { continue; }
        for id, i in split(line, ' ') {
            if !oid(id) { return false; }
            if i == 0 { format(candidates, id, "\n"); }
            else { format(parents, id, "\n"); }
        }
    }
    let name = component(root);
    let now = time_ns() / 1000000000;
    var commands: u8[>..] = [];
    for id in split(candidates[..], '\n') {
        if id.len == 0 || find(parents[..], id) >= 0 { continue; }
        format(commands, "create ", PREFIX, name[..], "/", now, "/", id, " ", id, "\n");
    }
    var out: u8[>..] = [];
    return commands.len > 0 && git(root, "update-ref\0--stdin", out, commands);
}

// Ignore malformed refs. Never let data from a repository become part of
// an update-ref command unless it matches the exact generated syntax.
fn timestamp(name: const u8[:], id: const u8[:]) -> i64 {
    if !starts_with(name, PREFIX) || !oid(id) { return -1; }
    let key, suffix, found = split_once(name[PREFIX.len..], '/');
    let time, target, complete = split_once(suffix, '/');
    if !found || !complete || target != id || key.len == 0 || time.len == 0 { return -1; }
    for c in key { if !ascii::is_alnum(c) && c != '-' && c != '_' { return -1; } }
    for c in time { if c < '0' || c > '9' { return -1; } }
    let n, ok = parse_int(str(time));
    return if ok && n >= 0 { n } else { -1 };
}

fn collect(source: const u8[:], now: i64) -> i64 {
    if !path::is_abs(source) || contains(source, 0) || stat_kind(config::join_path(source, ".git"), false) != 2 { return 0; }
    var canonical: u8[>..] = [];
    if !realpath(source, canonical) || canonical[..] != source { return 0; }
    var named: u8[>..] = [];
    if !git(source, str("for-each-ref\0--format=%(objectname) %(refname)\0", PREFIX), named) { return 0; }
    var revisions: u8[>..] = [];
    for line in split(named[..], '\n') {
        let id, name, ok = split_once(line, ' ');
        if ok && timestamp(name, id) >= 0 { format(revisions, id, "\n"); }
    }
    if revisions.len == 0 { return 0; }
    var alone: u8[>..] = [];
    let args = str("rev-list\0--ignore-missing\0--stdin\0--not\0--exclude=", PREFIX, "*\0--all\0--");
    if !git(source, args, alone, revisions) { return 0; }
    var commands: u8[>..] = [];
    var count = 0;
    for line in split(named[..], '\n') {
        let id, name, ok = split_once(line, ' ');
        if !ok { continue; }
        let when = timestamp(name, id);
        if when < 0 || (when >= now - LIFETIME && find(alone[..], id) >= 0) { continue; }
        format(commands, "delete ", name, " ", id, "\n");
        count++;
    }
    var result: u8[>..] = [];
    if count == 0 || !git(source, "update-ref\0--stdin", result, commands) { return 0; }
    return count;
}

fn local_state(dir: const u8[:], detail: u8[>..]&) -> bool {
    var entries: dirscan::Entry[>..] = [];
    if !dirscan::read(dir, entries) { return false; }
    for entry in entries {
        let name = entry.name[..];
        if (name == "info" || name == "refs") && entry.kind == 2 {
            var children: dirscan::Entry[>..] = [];
            if !dirscan::read(config::join_path(dir, name), children) { return false; }
            if children.len == 0 || (name == "info" && children.len == 1 && children[0].name[..] == "sparse-checkout") { continue; }
        }
        if name == "logs" && entry.kind == 2 { continue; }
        var removable = starts_with(name, "sharedindex.");
        for allowed in ["HEAD", "ORIG_HEAD", "REBASE_HEAD", "AUTO_MERGE", "index", "commondir", "gitdir",
                        "FETCH_HEAD", "COMMIT_EDITMSG", "MERGE_RR", "fsmonitor--daemon", "fsmonitor--daemon.ipc"] {
            if allowed == name { removable = true; break; }
        }
        if removable && entry.kind == 1 { continue; }
        format(detail, ": ", name);
        break;
    }
    return true;
}

fn content(root: const u8[:], status: const u8[:], detail: u8[>..]&) -> const u8[:] {
    for item in split(status, 0) {
        if item.len < 4 { continue; }
        let name = item[3..];
        if starts_with(item, "!! ") { format(detail, ": ", name); return "ignored-content"; }
        if starts_with(item, "?? ") && ends_with(name, "/") && !contains(name, 0) && !path::is_abs(name) &&
            find(name, "../") < 0 && stat_kind(str(root, "/", name, ".git"), false) != 0 {
            format(detail, ": ", name[..name.len-1]);
            return "embedded-repo";
        }
    }
    return "dirty";
}

fn compare_or_read(root: const u8[:], source: const u8[:], ids: u8[>..]&) -> bool {
    var queue: u8[>..] = [];
    var starts: i64[>..] = [];
    starts.push(0);
    starts.push(0);
    var cursor = 1;
    var budget = 268435456;
    while cursor < starts.len {
        let rel = str(queue[starts[cursor-1]..starts[cursor]]);
        cursor++;
        let folder = str(root, rel[..]);
        let partner = str(source, rel[..]);
        if folder.len > 4096 || stat_kind(folder, false) != 2 ||
            (source.len > 0 && stat_kind(partner, false) != 2) { return false; }
        var entries: dirscan::Entry[>..] = [];
        if !dirscan::read(folder, entries) { return false; }
        for item in entries {
            if item.kind == 2 {
                format(queue, rel[..], "/", item.name[..]);
                if queue.len > LIMIT { return false; }
                starts.push(queue.len);
                continue;
            }
            if item.kind != 1 || budget <= 0 { return false; }
            let file = config::join_path(folder, item.name);
            if source.len == 0 {
                if !parse_log(file, ids) { return false; }
            } else {
                var a: u8[>..] = [];
                var b: u8[>..] = [];
                if !store::read_bounded(file, min(budget, 33554432), a) ||
                    !store::read_bounded(config::join_path(partner, item.name), a.len, b) || a[..] != b[..] { return false; }
                budget -= a.len + 1;
            }
        }
    }
    return true;
}

// A source directory may have acquired new files. Nothing may exist only
// in the copy. Refuse nested sources, non-regular files and nested mounts.
fn duplicated(copy: const u8[:], source: const u8[:], mounts: const u8[:]) -> bool {
    for other in split(mounts, 0) {
        if other == copy || starts_with(other, str(copy, "/")[..]) { return false; }
    }
    if source == copy || starts_with(source, str(copy, "/")[..]) || starts_with(copy, str(source, "/")[..]) { return false; }
    var unused: u8[>..] = [];
    return compare_or_read(copy, source, unused);
}
