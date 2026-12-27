// Explicit maintenance shares the registry, mount guards and Git ownership
// checks with collection. A row alone never authorizes recursive deletion.
namespace worktree_admin;
import std;
import os;
import path;
import json;
import aster_os;
import aster_sqlite;
import .config;
import .store;
import .value;
import .reclaimed;
import .retirement;
import .worktree_db;
import .worktree_gc;

fn handles(operation: const u8[:]) -> bool {
    return operation == "show" || operation == "remove" || operation == "db/stats" || operation == "db/rebuild";
}

fn visible(name: const u8[:]) -> bool {
    return name.len > 0 && name[0] != '.' && !ends_with(name, ".ready") &&
        !ends_with(name, ".claimed") && !ends_with(name, ".claiming");
}

fn managed(home: const u8[:], name: const u8[:]) -> bool {
    let repo = path::dir(name);
    let root = path::dir(repo);
    return visible(path::base(name)) && visible(path::base(repo)) &&
        (root == config::join_path(home, "worktrees")[..] || root == config::join_path(home, "worktree_pool")[..]);
}

fn copy_marker(name: const u8[:]) -> bool {
    let marker = config::join_path(name, ".git");
    return stat_kind(marker, false) == 2 && stat_kind(config::join_path(marker, "HEAD"), false) == 1 &&
        stat_kind(config::join_path(marker, "objects"), false) == 2;
}

fn record(db: u64, name: const u8[:], repo: const u8[:], kind: const u8[:], source: const u8[:], mode: const u8[:]) -> bool {
    let sql = """
INSERT INTO worktrees(id,path,source_repo,repo_name,kind,creation_mode,created_at)
 VALUES(?1,?2,?3,?4,?5,?6,?7) ON CONFLICT(path) DO NOTHING
""";
    let stmt = sqlite::prepare(db, sql);
    if stmt == 0 { return false; }
    defer sqlite::finalize(stmt);
    return sqlite::bind(stmt, 1, store::unique()) && sqlite::bind(stmt, 2, name) &&
        sqlite::bind(stmt, 3, source) && sqlite::bind(stmt, 4, repo) && sqlite::bind(stmt, 5, kind) &&
        sqlite::bind(stmt, 6, mode) && sqlite::bind_i64(stmt, 7, time_ns() / 1000000000) == 0 &&
        sqlite::step(stmt) == sqlite::DONE;
}

// Recover missing entries without overwriting session IDs, leases, labels
// or access times. A reconstructed copy has no proven source for automatic GC.
fn rebuild(home: const u8[:], file: const u8[:], network: bool, out: u8[>..]&) -> i64 {
    if !os::make_dir_all(home) || stat_kind(home, false) != 2 { return registry::FAILED; }
    let db = sqlite::connect(file, true, true);
    if db == 0 { return registry::FAILED; }
    defer sqlite::close_v2(db);
    if !registry::initialize(db, network) || !sqlite::execute(db, "BEGIN IMMEDIATE") { return registry::FAILED; }
    var committed = false;
    defer { if !committed { sqlite::execute(db, "ROLLBACK"); } }
    var added = 0;
    var existing = 0;
    var skipped = 0;
    for bucket in ["worktrees", "worktree_pool"] {
        let base = config::join_path(home, bucket);
        if stat_kind(base, false) == 0 { continue; }
        var repos: dirscan::Entry[>..] = [];
        if !dirscan::read(base, repos) { return registry::FAILED; }
        for repo in repos {
            if !visible(repo.name) { continue; }
            let parent = config::join_path(base, repo.name);
            var dirs: dirscan::Entry[>..] = [];
            if stat_kind(parent, false) != 2 { continue; }
            if !dirscan::read(parent, dirs) { return registry::FAILED; }
            for dir in dirs {
                if !visible(dir.name) { continue; }
                let name = config::join_path(parent, dir.name);
                var actual: u8[>..] = [];
                if stat_kind(name, false) != 2 || !realpath(name, actual) || actual[..] != name[..] { skipped++; continue; }
                var source: u8[>..] = [];
                var registration: u8[>..] = [];
                let copy_tree = copy_marker(name);
                if copy_tree { source.append("unknown"); }
                else if !worktree_gc::linked_source(name, source, registration) { skipped++; continue; }
                let kind = if bucket == "worktree_pool" { "pool" } else { "session" };
                if !record(db, name, repo.name, kind, source, if copy_tree { "copy" } else { "linked" }) { return registry::FAILED; }
                if sqlite::changes(db) == 1 { added++; } else { existing++; }
            }
        }
    }
    committed = sqlite::execute(db, "COMMIT");
    if !committed { return registry::FAILED; }
    format(out, "{\"added\":", added, ",\"existing\":", existing, ",\"skipped\":", skipped, "}");
    return 0;
}

fn reject(out: u8[>..]&, message: const u8[:]) -> i64 {
    out.append(message);
    return registry::INVALID;
}

fn remove(home: const u8[:], file: const u8[:], network: bool, row: json::Node?, name: const u8[:],
          preview: bool, force: bool, out: u8[>..]&) -> i64 {
    var exact: u8[>..] = [];
    var mounts: u8[>..] = [];
    var dirs: u8[>..] = [];
    if !path::is_abs(name) || contains(name, 0) || stat_kind(name, false) != 2 || !realpath(name, exact) || exact[..] != name ||
        !volume::mounts(mounts) || mounts.len == 0 || worktree_gc::matches(name, mounts, true) ||
        (row && worktree_gc::mounted(row, mounts)) { return reject(out, "Invalid or protected worktree path"); }
    if !force && (!volume::working_dirs(dirs) || worktree_gc::matches(name, dirs, true) ||
       (row && volume::live(value::number(row, "creator_pid")))) { return reject(out, "Worktree in use"); }
    let handle = filelock::pin_directory(name);
    if handle == 0 { return registry::FAILED; }
    defer filelock::release(handle);
    var source: u8[>..] = [];
    var registration: u8[>..] = [];
    let linked = worktree_gc::linked_source(name, source, registration);
    let copy_tree = !linked && managed(home, name) && copy_marker(name);
    if linked {
        if row && value::text(row, "source_repo") != source[..] { return reject(out, "Worktree owner changed"); }
    } else if copy_tree {
        if !force && (!row || !reclaimed::duplicated(name, value::text(row, "source_repo"), mounts)) {
            return reject(out, "An independent copy requires explicit --force");
        }
    } else {
        var entries: dirscan::Entry[>..] = [];
        if !managed(home, name) || !dirscan::read(name, entries) || entries.len != 0 {
            return reject(out, "Not a managed worktree");
        }
    }
    if !preview {
        let db = if row { sqlite::connect(file, true, false) } else { 0 };
        defer { if db != 0 { sqlite::close_v2(db); } }
        if row && (db == 0 || (network && !registry::truncate_journal(db)) || !sqlite::execute(db, "BEGIN IMMEDIATE") ||
                   !worktree_gc::reserve(db, row)) { return registry::FAILED; }
        if !filelock::matches_directory(handle, name) { return registry::FAILED; }
        var message: u8[>..] = [];
        let removed = if linked {
            reclaimed::git(source, str("worktree\0remove\0", if force { "--force\0" } else { "" }, "--\0", name), message)
        } else if copy_tree { retirement::erase(name) } else { delete_dir(name) };
        if !removed || stat_kind(name, false) != 0 { return reject(out, "Failed to remove worktree"); }
        if row && !sqlite::execute(db, "COMMIT") { return registry::FAILED; }
    }
    format(out, "{\"resolvedPath\":", value::quoted(name)[..], ",\"removed\":", !preview, "}");
    return 0;
}

fn run(operation: const u8[:], params: json::Node?, out: u8[>..]&) -> i64 {
    let stats = operation == "db/stats";
    let scan = operation == "db/rebuild";
    let show = operation == "show";
    let keys = if stats || scan { " " } else if show { " idOrPath " } else { " idOrPath dryRun force " };
    let query = value::text(params, "idOrPath");
    if !handles(operation) || !value::fields(params, keys) || (!stats && !scan && (trim(query).len == 0 || contains(query, 0))) ||
        !registry::optional_flag(json::member(params, "force")) || !registry::optional_flag(json::member(params, "dryRun")) {
        return registry::INVALID;
    }
    let home = store::product_home();
    if !path::is_abs(home) || (stat_kind(home, false) != 0 && stat_kind(home, false) != 2) { return registry::FAILED; }
    let network = registry::shared(home);
    let file = registry::path(home, network);
    if scan { return rebuild(home, file, network, out); }
    var raw: u8[>..] = [];
    if registry::read_rows(true, "", null, raw) != 0 { return registry::FAILED; }
    var table: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let items, issue = json::parse(raw, table, strings);
    guard items else { return registry::FAILED; }
    if issue.len > 0 { return registry::FAILED; }
    var total = 0;
    var active = 0;
    var found: json::Node? = null;
    json::each(items) { row =>
        total++;
        if value::text(row, "status") == "alive" { active++; }
        if !stats && (value::text(row, "id") == query || value::text(row, "path") == query) {
            if found { return reject(out, "Ambiguous worktree ID or path"); }
            found .= row;
        }
    }
    if stats {
        format(out, "{\"path\":", value::quoted(file)[..], ",\"total\":", total, ",\"alive\":", active, ",\"dead\":", total - active, "}");
        return 0;
    }
    if show {
        if !found { return reject(out, "Worktree not found"); }
        value::write(out, found);
        return 0;
    }
    let name = if found { value::text(found, "path") } else { query };
    return remove(home, file, network, found, name, value::flag(params, "dryRun"), value::flag(params, "force"), out);
}
