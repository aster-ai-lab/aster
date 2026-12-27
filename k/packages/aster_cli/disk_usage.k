// Measure the home before opening the registry. A read-only SQLite open
// can still create shared-memory sidecars.
namespace diskusage;
import std;
import .disk_size;
import os;
import path;
import time;
import json;
import ktui;
import aster_json;
import aster_os;
import aster_sqlite;
import aster_core.config_paths;
import aster_core.store_files;
import aster_core.worktree_db;
import aster_core.worktree_admin;
import .persistence;
import .command_args;
import .command_output;
import .worktree_command;

struct Folder {
    name: u8[..1024] = "",
    bytes: i64 = 0,
}

struct Tree {
    start: i64,
    end: i64,
    kind: u8[..16] = "",
    bytes: i64 = 0,
    modified: i64 = -1,
    record: json::Node? = null,
}

root struct Report {
    home: u8[>..] = [],
    device: u64 = 0,
    total: i64 = 0,
    files: i64 = 0,
    capacity: i64 = -1,
    available: i64 = -1,
    directories: Folder[>..] = [],
    unreadable: i64 = 0,
    unknown: i64 = 0,
    elsewhere: i64 = 0,
    symlinks: i64 = 0,
    outside: i64 = 0,
    database: u8[>..] = [],
    state: u8[..16] = "",
    paths: u8[>..] = [],
    trees: Tree[>..] = [],
}

fn remember(report: Report&, dir: const u8[:], kind: const u8[:], bytes: i64, modified: i64) {
    let start = report.paths.len;
    report.paths.append(dir);
    var item = Tree { start: start, end: report.paths.len, bytes: bytes, modified: modified, .. };
    item.kind.append(kind);
    report.trees.push(item);
}

struct Pending {
    start: i64,
    depth: i64,
    bucket: i64 = -1,
}

// Only two directory levels immediately under worktrees and worktree_pool
// identify a worktree. Descendants contribute to the same bucket.
fn walk(report: Report&, dir: const u8[:], stage: i64, tree: const u8[:]) -> i64, i64 {
    var jobs: Pending[>..] = [];
    var paths = str(dir);
    jobs.push(Pending { start: 0, depth: stage, .. });
    var bytes = 0;
    var modified = -1;
    while jobs.len > 0 {
        let job = jobs[jobs.len-1];
        let parent = str(paths[job.start..]);
        paths.resize(job.start, 0);
        jobs.resize(jobs.len - 1, Pending { start: 0, depth: 0, .. });
        var entries: dirscan::Entry[>..] = [];
        if !dirscan::read(parent, entries) { report.unreadable++; continue; }
        for entry in entries {
            let child = config::join_path(parent, entry.name);
            let size, device, stamp, kind = volume::storage(child);
            if size < 0 { report.unknown++; continue; }
            if kind != 2 {
                bytes = add(bytes, size);
                modified = max(stamp, modified);
                if job.bucket >= 0 {
                    let bucket = job.bucket;
                    report.trees[bucket].bytes = add(report.trees[bucket].bytes, size);
                    report.trees[bucket].modified = max(report.trees[bucket].modified, stamp);
                }
                continue;
            }
            if device != report.device { report.elsewhere++; continue; }
            if paths.len + child.len > 67108864 { report.unreadable++; continue; }
            let eligible = job.depth > 0 && worktree_admin::visible(entry.name);
            var bucket = job.bucket;
            if eligible && job.depth == 1 {
                bucket = report.trees.len;
                remember(report, child, tree, 0, -1);
            }
            jobs.push(Pending { start: paths.len, depth: if eligible { job.depth-1 } else { 0 }, bucket: bucket });
            paths.append(child[..]);
        }
    }
    return bytes, modified;
}

fn measure(report: Report&, home: const u8[:]) -> bool {
    if !realpath(home, report.home) { return false; }
    let _, device, _, kind = volume::storage(report.home);
    if kind != 2 { return false; }
    report.device = device;
    let capacity, available = volume::capacity(report.home);
    report.capacity = capacity;
    report.available = available;
    var items: dirscan::Entry[>..] = [];
    if !dirscan::read(report.home, items) { return false; }
    for item in items {
        let full = config::join_path(report.home, item.name);
        let size, child_device, _, child_kind = volume::storage(full);
        if size < 0 { report.unknown++; continue; }
        if child_kind != 2 {
            report.files = add(report.files, size);
            if child_kind == 3 && stat_kind(full, true) == 2 { report.symlinks++; }
            continue;
        }
        var row = Folder { name: item.name, .. };
        if child_device != device { report.elsewhere++; row.bytes = -1; }
        else {
            let pool = item.name[..] == "worktree_pool";
            let discover = pool || item.name[..] == "worktrees";
            let bytes, _ = walk(report, full, if discover { 2 } else { 0 }, if pool { "pool" } else { "session" });
            row.bytes = bytes;
            report.total = add(report.total, bytes);
        }
        report.directories.push(row);
    }
    report.total = add(report.total, report.files);
    sort(report.directories[..]) { a, b =>
        a.bytes > b.bytes || (a.bytes == b.bytes && compare(a.name, b.name) < 0)
    }
    return true;
}

fn records(report: Report&, wire: u8[>..]&) -> const u8[:] {
    report.database = registry::path(report.home, registry::shared(report.home));
    let kind = stat_kind(report.database, false);
    if kind == 0 { return "absent"; }
    if kind != 1 { return "unopenable"; }
    let db = sqlite::connect(report.database, false);
    if db == 0 { return "unopenable"; }
    defer sqlite::close_v2(db);
    if registry::rows(db, true, "", null, wire) { return "read"; }
    let code = sqlite::error_code(db) & 255;
    // After WAL checkpointing, Darwin can require a writable handle for
    // shared memory. Reuse the registry's query-only retry for local files.
    if code == 14 && wire.len == 0 && !registry::shared(report.home) &&
       registry::read_rows(true, "", null, wire) == 0 { return "read"; }
    let busy = code == 5 || code == 6;
    let damaged = code == 11 || code == 26;
    let label = if busy { "Busy" } else if damaged { "Corrupt" } else { "Unopenable" };
    let description = if code == 1 { "SQL error or missing database" }
        else if code == 5 { "The database file is locked" }
        else if code == 6 { "A table in the database is locked" }
        else if code == 11 { "The database disk image is malformed" }
        else if code == 26 { "File opened that is not a database file" } else { "" };
    var setting: u8[>..] = [];
    if !env("ASTER_LOG_FILE", setting) || trim(setting) != "0" {
        var message = sqlite::error_message(db);
        if code != 0 {
            format(message, ": Error code ", code);
            if description.len > 0 { format(message, ": ", description); }
        }
        write_stderr(str("\x1b[2m", projection::stamp()[..], "\x1b[0m \x1b[31mERROR\x1b[0m ",
            "worktree registry unavailable; reporting rows as untracked \x1b[3merror\x1b[0m\x1b[2m=\x1b[0m",
            value::quoted(message)[..], " \x1b[3mstate\x1b[0m\x1b[2m=\x1b[0m", label, "\n"));
    }
    return if busy { "busy" } else if damaged { "corrupt" } else { "unopenable" };
}

fn below(file: const u8[:], base: const u8[:]) -> bool {
    return file.len > base.len && starts_with(file, base) && path::is_sep(file[base.len]);
}

fn tracked(report: Report&, rows: json::Node?) {
    guard rows else { return; }
    let sessions = config::join_path(report.home, "worktrees");
    let pool = config::join_path(report.home, "worktree_pool");
    json::each(rows) { rec =>
        let original = value::text(rec, "path");
        var dir: u8[>..] = [];
        if !contains(original, 0) && realpath(original, dir) {
            if !below(dir, sessions) && !below(dir, pool) { report.outside++; }
            else {
                var index = -1;
                for tree, i in report.trees {
                    if dir[..] == report.paths[tree.start..tree.end] { index = i; break; }
                }
                if index < 0 {
                    let bytes, modified = walk(report, dir, 0, "");
                    index = report.trees.len;
                    remember(report, dir, "", bytes, modified);
                }
                if !report.trees[index].record {
                    report.trees[index].kind.clear();
                    report.trees[index].kind.append(value::text(rec, "kind"));
                    report.trees[index].record .= rec;
                }
            }
        }
    }
}

fn optional(out: u8[>..]&, n: i64) {
    if n < 0 { out.append("null"); }
    else { format(out, n); }
}

fn json_result(report: const Report&) -> i32 {
    var out = str("{\"schema_version\":2,\"grok_home\":", value::quoted(report.home)[..], ",\"total_bytes\":", report.total,
        ",\"volume_capacity_bytes\":");
    optional(out, report.capacity);
    out.append(",\"volume_available_bytes\":");
    optional(out, report.available);
    out.append(",\"top_level_dirs\":[");
    for folder, i in report.directories {
        if i > 0 { out.push(','); }
        format(out, "{\"name\":", value::quoted(folder.name)[..], ",\"bytes\":");
        optional(out, folder.bytes);
        out.push('}');
    }
    format(out, "],\"root_files_bytes\":", report.files,
        ",\"redirections_bytes\":0,\"orphaned_redirections\":[],\"unattributed_redirect_dirs\":[]",
        ",\"skipped_entries\":", report.unreadable + report.unknown, ",\"unreadable_dirs\":", report.unreadable,
        ",\"unstatable_entries\":", report.unknown, ",\"other_filesystem_dirs\":", report.elsewhere,
        ",\"unfollowed_dir_symlinks\":", report.symlinks, ",\"worktrees_outside_managed_roots\":", report.outside,
        ",\"registry\":", value::quoted(report.state)[..], ",\"registry_path\":", value::quoted(report.database)[..],
        ",\"worktrees\":[");
    for row, i in report.trees {
        if i > 0 { out.push(','); }
        out.append("{\"bytes\":");
        optional(out, row.bytes);
        format(out, ",\"kind\":", value::quoted(row.kind)[..], ",\"tracked\":", if row.record { "true" } else { "false" });
        for key in ["id", "status", "created_at", "last_accessed_at", "last_modified_at", "label", "repo_name", "git_ref"] {
            out.push(',');
            json::format_key(out, key);
            if key == "last_modified_at" { optional(out, row.modified); }
            else {
                let field = if key == "label" { json::member(json::member(row.record, "metadata"), "label") }
                    else { json::member(row.record, key) };
                if field { value::write(out, field); } else { out.append("null"); }
            }
        }
        format(out, ",\"path\":", value::quoted(report.paths[row.start..row.end])[..], "}");
    }
    out.append("]}");
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let item, error = json::parse(out, nodes, strings);
    if error.len > 0 { return cmdout::fail("Cannot encode usage report"); }
    return cmdout::machine(item);
}

fn notes(out: u8[>..]&, report: const Report&) {
    if report.unreadable > 0 {
        let pronoun = if report.unreadable == 1 { "it" } else { "them" };
        format(out, "  ", report.unreadable, if report.unreadable == 1 { " directory" } else { " directories" },
            " could not be read; what is under ", pronoun, " may be missing from the total. RUST_LOG=debug names ", pronoun, ".\n");
    }
    if report.unknown > 0 {
        format(out, "  ", report.unknown, if report.unknown == 1 { " entry could not be read and is" }
            else { " entries could not be read and are" }, " not counted.\n");
    }
    if report.elsewhere > 0 {
        format(out, "  ", report.elsewhere, if report.elsewhere == 1 { " directory is on another filesystem and is" }
            else { " directories are on another filesystem and are" }, " not counted, here or in any row.\n");
    }
    if report.symlinks > 0 {
        format(out, "  ", report.symlinks, " top-level ", if report.symlinks == 1 {
            "symlink to a directory is not followed, so its" } else { "symlinks to directories are not followed, so their" },
            " contents are missing from the total.\n");
    }
    if report.capacity >= 0 && report.available >= 0 && report.total > report.capacity - report.available {
        out.append("  Total exceeds the used space on this volume, so shared blocks are counted once per path.\n");
    } else if report.trees.len > 0 {
        var platform: u8[>..] = [];
        if host_os(platform) && platform[..] != "windows" {
            out.append("  Worktree clones share storage with their source, so the total can exceed real disk use.\n");
        }
    }
}

fn tree_kind(row: Tree) -> u8[>..] {
    if !row.record { return str("untracked (", row.kind[..], ")"); }
    return str(row.kind[..], if value::text(row.record, "status") == "dead" { " (dead)" } else { "" });
}

fn tree_age(row: Tree, now: i64) -> u8[>..] {
    let stamp = if row.record { max(value::number(row.record, "created_at"), value::number(row.record, "last_accessed_at")) }
        else { row.modified };
    if stamp < 0 { return str("-"); }
    let age = max(0, now - stamp);
    if age < 60 { return str(age, "s ago"); }
    if age < 3600 { return str(age / 60, "m ago"); }
    if age < 86400 { return str(age / 3600, "h ago"); }
    return str(age / 86400, "d ago");
}

fn tree_table(out: u8[>..]&, report: const Report&, home: const u8[:], managed: i64) {
    out.append("\nWorktrees\n");
    if report.outside > 0 {
        format(out, "  ", report.outside, if report.outside == 1 { " worktree outside the managed worktree dirs is" }
            else { " worktrees outside the managed worktree dirs are" }, " not shown here.\n");
    }
    let db = str(home, report.database[report.home.len..]);
    if report.state[..] == "busy" { out.append("  Worktree registry is in use by another process; rows show as untracked. Retry in a moment.\n"); }
    else if report.state[..] == "unopenable" {
        format(out, "  Worktree registry at ", db[..], " could not be opened; rows show as untracked. Check its permissions.\n");
    } else if report.state[..] == "corrupt" {
        format(out, "  Worktree registry is damaged; rows show as untracked. Remove ", db[..],
            " and run `aster worktree db rebuild` to recreate it.\n");
    } else if report.state[..] == "absent" && report.trees.len > 0 {
        out.append("  Worktree registry not found; rows may show as untracked.\n");
    }
    if report.trees.len == 0 { out.append("  No worktrees found.\n"); return; }
    var kind_width = 4;
    var label_width = 5;
    var total = 0;
    var registered = 0;
    for tree in report.trees {
        let label = value::text(json::member(tree.record, "metadata"), "label");
        kind_width = max(kind_width, ktui::string_width(tree_kind(tree)));
        label_width = max(label_width, min(24, ktui::string_width(label)));
        total = add(total, tree.bytes);
        if tree.record { registered++; }
    }
    out.append("        SIZE  ");
    worktreecmd::cell(out, "TYPE", kind_width);
    worktreecmd::cell(out, "AGE", 10);
    worktreecmd::cell(out, "LABEL", label_width);
    out.append("PATH\n");
    let now = time::now_unix();
    for tree in report.trees {
        size_cell(out, tree.bytes);
        worktreecmd::cell(out, tree_kind(tree), kind_width);
        worktreecmd::cell(out, tree_age(tree, now), 10);
        worktreecmd::cell(out, value::text(json::member(tree.record, "metadata"), "label"), label_width);
        let location = report.paths[tree.start..tree.end];
        if below(location, report.home) { format(out, home, worktreecmd::display(location[report.home.len..])[..], "\n"); }
        else { format(out, worktreecmd::display(location)[..], "\n"); }
    }
    let bytes = max(managed, total);
    if bytes > 0 && bytes >= report.total - bytes {
        out.push('\n');
        if registered > 0 {
            out.append("To reclaim space, run `aster worktree gc --max-age 7d --dry-run`, then the same command without `--dry-run`. Without `--max-age`, gc expires nothing, and it keeps a worktree whose work it cannot find elsewhere, naming each one.\n");
        }
        if registered < report.trees.len {
            out.append("Untracked rows are not in the registry, so gc never visits them. Remove one with `aster worktree rm --dry-run <path>`, then without `--dry-run`.\n");
        }
    }
}

fn text_result(report: const Report&) -> i32 {
    let home = cmdout::home_label(report.home);
    var out = str("Disk usage for ", home, "\n");
    var managed = 0;
    for folder in report.directories {
        size_cell(out, folder.bytes);
        format(out, worktreecmd::display(folder.name)[..], "\n");
        if folder.name[..] == "worktrees" || folder.name[..] == "worktree_pool" { managed = add(managed, folder.bytes); }
    }
    if report.files > 0 {
        size_cell(out, report.files);
        out.append("(top-level files)\n");
    }
    size_cell(out, report.total);
    out.append("total\n");
    notes(out, report);
    tree_table(out, report, home, managed);
    return cmdout::write(out);
}

fn run(start: i32) -> i32 {
    var args = cmdargs::Args { .. };
    let result = cmdargs::parse(args, "du", start);
    if result >= 0 { return result; }
    let clean = cmdargs::has(args, "clean");
    let orphan = cmdargs::has(args, "clean_orphaned");
    let yes = cmdargs::has(args, "yes");
    let syntax = "aster du --yes <--clean|--clean-orphaned>";
    if clean && orphan { return cli::argument_error("the argument '--clean' cannot be used with '--clean-orphaned'", syntax); }
    if yes != (clean || orphan) {
        return cli::argument_error(str("the following required arguments were not provided:\n  ",
            if yes { "<--clean|--clean-orphaned>" } else { "--yes" }), syntax);
    }
    if yes { return cmdout::fail("redirect cleanup is not available in this build"); }
    var report = Report { .. };
    let home = store::product_home();
    if stat_kind(home, false) == 0 {
        report.home.append(home[..]);
        report.state.append("absent");
        if cmdargs::has(args, "json") { return json_result(report); }
        return cmdout::write(str("Nothing on disk yet at ", cmdout::home_label(home), ".\n"));
    }
    if !measure(report, home) { return cmdout::fail("Cannot read the Aster home directory"); }
    var wire: u8[>..] = [];
    let state = records(report, wire);
    report.state.append(state);
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    if state == "read" {
        let data, error = json::parse(wire, nodes, strings);
        if error.len > 0 || !value::is_array(data) { return cmdout::fail("Invalid worktree records"); }
        tracked(report, data);
    }
    let paths = report.paths[..];
    sort(report.trees[..]) { a, b => a.bytes > b.bytes ||
        (a.bytes == b.bytes && compare(paths[a.start..a.end], paths[b.start..b.end]) < 0) }
    if cmdargs::has(args, "json") { return json_result(report); }
    return text_result(report);
}
