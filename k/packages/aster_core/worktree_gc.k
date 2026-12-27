// Worktree collection uses a bounded age pass. The host's force flag
// overrides process holds only. It cannot waive a content or ownership check.
namespace worktree_gc;
import std;
import os;
import path;
import json;
import aster_os;
import aster_sqlite;
import .worktree_db;
import .policy;
import .reclaimed;
import .retirement;
import .config;
import .store;
import .value;

struct Options {
    seconds: i64 = -1,
    force: bool = false,
    dry: bool = false,
}

const KEEP = "dirty hidden-from-status ignored-content embedded-repo unpushed only-copy worktree-local-state no-repo check-failed gate-timed-out";

root struct Report {
    dead: i64 = 0,
    removed: i64 = 0,
    skipped: i64 = 0,
    unsafe: i64 = 0,
    paths: i64 = 0,
    pending: i64 = 0,
    collected: i64 = 0,
    unnamed: i64 = 0,
    failed: i64 = 0,
    reasons: i64[10] = [0; 10],
    kept: u8[>..] = [],
}

fn keep(report: Report&, name: const u8[:], why: const u8[:]) {
    let label, _, _ = split_once(why, ':');
    var pos = 0;
    for reason in split(KEEP, ' ') {
        if reason == label { report.reasons[pos]++; break; }
        pos++;
    }
    if report.unsafe < 100 {
        if report.unsafe > 0 { report.kept.push(','); }
        format(report.kept, "{\"path\":", value::quoted(name)[..], ",\"reason\":", value::quoted(why)[..], "}");
    }
    report.unsafe++;
}

fn render(report: const Report&, out: u8[>..]&) {
    format(out, "{\"dead_removed\":", report.dead, ",\"expired_removed\":", report.removed,
        ",\"skipped_alive\":", report.skipped, ",\"never_expiring\":0,\"kept_unsafe\":", report.unsafe,
        ",\"no_repo_paths\":", report.paths, ",\"not_judged\":", report.pending,
        ",\"unnamed\":", report.unnamed, ",\"names_collected\":", report.collected, ",\"remove_failed\":", report.failed,
        ",\"pin_gc_examined\":0,\"pin_gc_pruned\":0,\"pin_gc_deferred\":0,\"pin_gc_kept\":0,\"kept\":[",
        report.kept[..], "],\"kept_reasons\":{");
    var pos = 0;
    var comma = false;
    for reason in split(KEEP, ' ') {
        if report.reasons[pos] > 0 {
            if comma { out.push(','); }
            format(out, "\"", reason, "\":", report.reasons[pos]);
            comma = true;
        }
        pos++;
    }
    out.append("}}");
}

fn duration(raw: const u8[:]) -> i64 {
    let text = trim(raw);
    if text.len < 2 { return -1; }
    let unit = text[text.len - 1];
    let scale = if unit == 'd' { 86400 } else if unit == 'h' { 3600 } else if unit == 'm' { 60 } else if unit == 's' { 1 } else { 0 };
    if scale == 0 { return -1; }
    let n, ok = parse_int(str(text[..text.len - 1]));
    if !ok || n < 0 || n > 9223372036854775807 / scale { return -1; }
    return n * scale;
}

fn matches(place: const u8[:], dirs: const u8[:], descendant: bool) -> bool {
    for dir in split(dirs, 0) {
        if dir == place { return true; }
        if descendant && dir.len > place.len && starts_with(dir, place) && (dir[place.len] == '/' || dir[place.len] == '\\') { return true; }
    }
    return false;
}

fn mounted(row: json::Node?, mounts: const u8[:]) -> bool {
    let name = value::text(row, "path");
    let mode = value::text(row, "creation_mode");
    if !path::is_abs(name) || contains(name, 0) || name.len <= 1 || name.len > 4096 ||
        starts_with(mode, "grove-") || mode == "nfs" || mounts.len == 0 { return true; }
    return matches(name, mounts, false);
}

fn held(row: json::Node?, dirs: const u8[:]) -> bool {
    return volume::live(value::number(row, "creator_pid")) || matches(value::text(row, "path"), dirs, true);
}

// The predicate and deletion are inside one write transaction. A writer
// that refreshed a lease or moved a record since the scan wins the race.
fn reserve(db: u64, row: json::Node?) -> bool {
    let sql = """
DELETE FROM worktrees WHERE id=?1 AND path=?2 AND source_repo=?3 AND status=?4 AND creation_mode=?5
 AND created_at=?6 AND COALESCE(last_accessed_at,created_at)=?7 AND COALESCE(creator_pid,-1)=?8
""";
    let stmt = sqlite::prepare(db, sql);
    if stmt == 0 { return false; }
    defer sqlite::finalize(stmt);
    let created = value::number(row, "created_at");
    return sqlite::bind(stmt, 1, value::text(row, "id")) && sqlite::bind(stmt, 2, value::text(row, "path")) &&
        sqlite::bind(stmt, 3, value::text(row, "source_repo")) && sqlite::bind(stmt, 4, value::text(row, "status")) &&
        sqlite::bind(stmt, 5, value::text(row, "creation_mode")) && sqlite::bind_i64(stmt, 6, created) == 0 &&
        sqlite::bind_i64(stmt, 7, value::number(row, "last_accessed_at", created)) == 0 &&
        sqlite::bind_i64(stmt, 8, value::number(row, "creator_pid", -1)) == 0 &&
        sqlite::step(stmt) == sqlite::DONE && sqlite::changes(db) == 1;
}

fn last(row: json::Node?) -> i64 {
    let created = value::number(row, "created_at");
    return max(created, value::number(row, "last_accessed_at", created));
}

fn parameters(params: json::Node?, options: Options&) -> bool {
    let age = json::member(params, "maxAge");
    if !value::fields(params, " maxAge dryRun force ") || !registry::optional_text(age) ||
        !registry::optional_flag(json::member(params, "dryRun")) || !registry::optional_flag(json::member(params, "force")) { return false; }
    let text, provided = json::as_string(age);
    if provided {
        options.seconds = duration(text);
        if options.seconds < 0 { return false; }
    }
    options.force = value::flag(params, "force");
    options.dry = value::flag(params, "dryRun");
    return true;
}

fn linked_source(name: const u8[:], source: u8[>..]&, registration: u8[>..]&) -> bool {
    let marker = config::join_path(name, ".git");
    if stat_kind(marker, false) != 1 { return false; }
    var common: u8[>..] = [];
    var actual: u8[>..] = [];
    if !reclaimed::git(name, "rev-parse\0--path-format=absolute\0--git-common-dir", common) ||
        !realpath(trim_end(common[..]), actual) || path::base(actual) != ".git" || path::dir(actual) == name { return false; }
    var location: u8[>..] = [];
    if !reclaimed::git(name, "rev-parse\0--absolute-git-dir", location) || !realpath(trim_end(location[..]), registration) ||
        !starts_with(registration[..], str(actual[..], "/worktrees/")[..]) { return false; }
    var target: u8[>..] = [];
    var owner: u8[>..] = [];
    if !store::read_bounded(config::join_path(registration, "gitdir"), 4096, target) ||
        !realpath(trim_end(target[..]), owner) || owner[..] != marker[..] { return false; }
    source.append(path::dir(actual));
    return true;
}

// A clean linked worktree can be removed only by the source repository
// that registered it. Never recursively unlink the path from a DB row.
fn judge(name: const u8[:], source: const u8[:], mounts: const u8[:], detail: u8[>..]&, registration: u8[>..]&) -> const u8[:] {
    var exact: u8[>..] = [];
    if stat_kind(name, false) != 2 || !realpath(name, exact) || exact[..] != name { return "check-failed"; }
    let marker = config::join_path(name, ".git");
    if stat_kind(marker, false) == 0 {
        var entries: dirscan::Entry[>..] = [];
        if !dirscan::read(name, entries) { return "check-failed"; }
        return if entries.len == 0 { "empty" } else { "no-repo" };
    }
    var root: u8[>..] = [];
    if !path::is_abs(source) || contains(source, 0) || !realpath(source, root) || root[..] != source || source == name ||
        stat_kind(config::join_path(source, ".git"), false) != 2 { return "only-copy"; }
    if stat_kind(marker, false) == 2 {
        if stat_kind(config::join_path(marker, "HEAD"), false) != 1 || stat_kind(config::join_path(marker, "objects"), false) != 2 { return "check-failed"; }
        return if reclaimed::duplicated(name, source, mounts) { "copy" } else { "only-copy" };
    }
    if stat_kind(marker, false) != 1 { return "check-failed"; }
    var verified: u8[>..] = [];
    if !linked_source(name, verified, registration) || verified[..] != source { return "check-failed"; }
    var status: u8[>..] = [];
    var files: u8[>..] = [];
    var unique: u8[>..] = [];
    if !reclaimed::git(name, "--no-optional-locks\0status\0--porcelain=v1\0-z\0--ignored\0--untracked-files=all\0--ignore-submodules=none", status) { return "check-failed"; }
    if status.len > 0 { return reclaimed::content(name, status, detail); }
    if !reclaimed::git(name, "ls-files\0-v\0-z", files) { return "check-failed"; }
    for entry in split(files[..], 0) {
        if entry.len > 0 && !starts_with(entry, "H ") { return "hidden-from-status"; }
    }
    if !reclaimed::git(name, "rev-list\0-n\01\0HEAD\0--not\0--branches\0--tags\0--remotes", unique) { return "check-failed"; }
    if unique.len > 0 { return "unpushed"; }
    if !reclaimed::local_state(registration, detail) { return "check-failed"; }
    return if detail.len > 0 { "worktree-local-state" } else { "linked" };
}

fn clear(verdict: const u8[:]) -> bool {
    return verdict == "linked" || verdict == "copy" || verdict == "empty";
}

fn discard_copy(handle: u64, name: const u8[:], source: const u8[:], mounts: const u8[:]) -> bool {
    let trash = str(name, ".deleted-", store::unique()[..]);
    if stat_kind(trash, false) != 0 || !rename_file(name, trash) { return false; }
    if filelock::matches_directory(handle, trash) && reclaimed::duplicated(trash, source, mounts) && retirement::erase(trash) { return true; }
    if stat_kind(name, false) == 0 { rename_file(trash, name); }
    return false;
}

fn expire(db: u64, row: json::Node?, options: const Options&, active: bool, expired: bool, report: Report&, mounts: const u8[:]) -> bool {
    let name = value::text(row, "path");
    let source = value::text(row, "source_repo");
    let handle = filelock::pin_directory(name);
    if handle == 0 { keep(report, name, "check-failed"); return true; }
    defer filelock::release(handle);
    var detail: u8[>..] = [];
    var registration: u8[>..] = [];
    let verdict = judge(name, source, mounts, detail, registration);
    let empty = verdict == "empty";
    if !clear(verdict) { keep(report, name, str(verdict, detail[..])); return true; }
    if options.dry {
        if empty { report.paths++; } else { report.removed++; }
        return true;
    }
    if !sqlite::execute(db, "BEGIN IMMEDIATE") { return false; }
    var committed = false;
    defer { if !committed { sqlite::execute(db, "ROLLBACK"); } }
    if !reserve(db, row) { report.skipped++; return true; }
    var mounted_now: u8[>..] = [];
    let blocked = !volume::mounts(mounted_now) || mounted(row, mounted_now);
    let current = !blocked && filelock::matches_directory(handle, name);
    var second: u8[>..] = [];
    var actual: u8[>..] = [];
    let final = if current { judge(name, source, mounted_now, second, actual) } else { "check-failed" };
    if !policy::reclaimable(expired, active, options.force, blocked, final == verdict && registration[..] == actual[..], current, options.dry) {
        if clear(final) { keep(report, name, "check-failed"); }
        else { keep(report, name, str(final, second[..])); }
        return true;
    }
    if final == "linked" && !reclaimed::preserve(name, actual) { report.unnamed++; return true; }
    var message: u8[>..] = [];
    let removed = if empty { delete_dir(name) }
        else if final == "copy" { discard_copy(handle, name, source, mounted_now) }
        else { reclaimed::git(source, str("worktree\0remove\0--\0", name), message) };
    if !removed || stat_kind(name, false) != 0 { report.failed++; return true; }
    committed = sqlite::execute(db, "COMMIT");
    if empty { report.paths++; } else { report.removed++; }
    return committed;
}

fn sweep(db: u64, options: const Options&, report: Report&) -> bool {
    var raw: u8[>..] = [];
    if !registry::rows(db, true, "", null, raw, true) { return false; }
    var data: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let records, issue = json::parse(raw, data, decoded);
    guard records else { return false; }
    if issue.len > 0 { return false; }
    if !records.first {
        if options.seconds >= 0 && !options.dry { registry::save_cursor(db, ""); }
        return true;
    }
    var mounts: u8[>..] = [];
    var dirs: u8[>..] = [];
    let reliable = volume::mounts(mounts);
    let age = options.seconds >= 0 && (options.force || volume::working_dirs(dirs));
    let now = time_ns() / 1000000000;
    let start = clock_ns();
    var sources: u8[][>..] = [];
    // A slow repository cannot starve later records. Resume with the first
    // row that timed out last pass, wrapping at most once. Previews do not
    // move this cursor.
    var row = records.first;
    let resume = registry::age_cursor(db);
    var stopped: u8[>..] = [];
    var remaining = 0;
    json::each(records) { item =>
        remaining++;
        if age && resume.len > 0 && value::text(item, "id") == resume[..] { row .= item; }
    }
    while row && remaining > 0 {
        let name = value::text(row, "path");
        let protected = !reliable || mounted(row, mounts);
        let dead = value::text(row, "status") == "dead" || (!protected && stat_kind(name, false) == 0);
        if !dead && age && !options.dry {
            let repo = value::text(row, "source_repo");
            if path::is_abs(repo) && !contains(repo, 0) { retirement::add(sources, repo); }
        }
        if dead {
            if options.dry || reserve(db, row) { report.dead++; }
        } else if age && last(row) < now - options.seconds {
            let active = !options.force && held(row, dirs);
            if protected || active { report.skipped++; }
            else if clock_ns() - start >= 60000000000 {
                if report.pending == 0 { stopped.append(value::text(row, "id")); }
                report.pending++;
            }
            else if !expire(db, row, options, active, true, report, mounts) { return false; }
        }
        remaining--;
        row .= row.next;
        if !row { row .= records.first; }
    }
    for repo in sources { report.collected += reclaimed::collect(repo, now); }
    if age && !options.dry { registry::save_cursor(db, stopped); }
    return true;
}

fn collect(params: json::Node?, out: u8[>..]&) -> i64 {
    var options = Options { .. };
    if !parameters(params, options) { return registry::INVALID; }
    let home = store::product_home();
    if !os::make_dir_all(home) || stat_kind(home, false) != 2 { return registry::FAILED; }
    let network = registry::shared(home);
    let file = registry::path(home, network);
    let db = sqlite::connect(file, true, true);
    if db == 0 { return registry::FAILED; }
    defer sqlite::close_v2(db);
    var report = Report { .. };
    if !registry::initialize(db, network) || !sweep(db, options, report) { return registry::FAILED; }
    render(report, out);
    return 0;
}
