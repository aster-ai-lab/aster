// Read-only native Claude/Codex history for the K Desktop Host.
// Never writes, repairs, or resumes the agents' own stores.
namespace desktophistory;

import std;
import os;
import json;
import path;
import text.unicode;
import aster_os;
import aster_sqlite;
import aster_core.config;
import aster_core.config_paths;
import aster_core.store_files;
import aster_core.value;

const MAX_LIST = 100;
const MAX_SCAN = 400;
const MAX_FILE = 8388608;
const MAX_ITEMS = 400;

fn home_dir(out: u8[>..]&) -> bool {
    out.clear();
    let home = config::home();
    if home.len == 0 { return false; }
    out.append(home);
    return true;
}

fn env_or_home(variable: const u8[:], fallback: const u8[:], out: u8[>..]&) -> bool {
    out.clear();
    if env(variable, out) && out.len > 0 && !contains(out[..], 0) { return true; }
    if !home_dir(out) { return false; }
    let joined = config::join_path(out[..], fallback);
    out.clear();
    out.append(joined);
    return true;
}

fn uuid_id(id: const u8[:]) -> bool {
    if id.len != 36 { return false; }
    for i in 36 {
        let c = id[i];
        if i == 8 || i == 13 || i == 18 || i == 23 {
            if c != '-' { return false; }
        } else if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')) {
            return false;
        }
    }
    return true;
}

fn append_text(node: json::Node?, out: u8[>..]&) {
    if !node { return; }
    let plain, ok = json::as_string(node);
    if ok {
        if out.len > 0 { out.push(' '); }
        out.append(plain);
        return;
    }
    if !value::is_array(node) { return; }
    json::each(node) { part =>
        let kind = value::text(part, "type");
        if kind == "text" || kind == "input_text" || kind == "output_text" {
            let text = value::text(part, "text");
            if text.len > 0 {
                if out.len > 0 { out.push(' '); }
                out.append(text);
            }
        }
    }
}

fn clip_title(text: const u8[:], out: u8[>..]&) {
    out.clear();
    var n = 0;
    each_utf8(text) { cp =>
        if n < 80 && cp != '\n' && cp != '\r' { push_utf8(out, cp); n++; }
    }
}

fn summary_json(agent: const u8[:], native: const u8[:], title: const u8[:], preview: const u8[:],
                cwd: const u8[:], updated: i64, archived: bool, out: u8[>..]&) {
    let cwd_json: u8[>..] = if cwd.len > 0 { value::quoted(cwd) } else { str("null") };
    format(out, "{\"id\":", value::quoted(str(agent, ":", native))[..],
        ",\"agentId\":", value::quoted(agent)[..],
        ",\"nativeId\":", value::quoted(native)[..],
        ",\"title\":", value::quoted(title)[..],
        ",\"preview\":", value::quoted(if preview.len > 0 { preview } else { title })[..],
        ",\"cwd\":", cwd_json[..],
        ",\"createdAt\":null,\"updatedAt\":", updated,
        ",\"source\":", value::quoted(agent)[..],
        ",\"origin\":null,\"status\":\"idle\",\"live\":false,\"resumable\":true,",
        "\"parent\":null,\"childCount\":0,\"model\":null,\"archived\":", archived,
        ",\"pinned\":false,\"internal\":false,\"unseenFailureId\":null}");
}

fn seen(seen_ids: const u8[:], agent: const u8[:], native: const u8[:]) -> bool {
    return find(seen_ids, str("|", agent, ":", native, "|")[..]) >= 0;
}

fn remember(seen_ids: u8[>..]&, agent: const u8[:], native: const u8[:]) {
    seen_ids.append(str("|", agent, ":", native, "|")[..]);
}

fn claude_projects(out: u8[>..]&) -> bool {
    var root: u8[>..] = [];
    if !env_or_home("CLAUDE_CONFIG_DIR", ".claude", root) { return false; }
    let projects = config::join_path(root[..], "projects");
    out.clear();
    out.append(projects);
    return stat_kind(out, false) == 2;
}

fn claude_scan_record(file: const u8[:], title: u8[>..]&, preview: u8[>..]&, cwd: u8[>..]&) -> bool {
    title.clear(); preview.clear(); cwd.clear();
    var raw: u8[>..] = [];
    if !store::read_bounded(file, MAX_FILE, raw) { return false; }
    var custom: u8[>..] = [];
    var summary: u8[>..] = [];
    for line in split(raw, '\n') {
        if line.len == 0 { continue; }
        var nodes: json::Node[>..] = [];
        var decoded: u8[>..] = [];
        let row, err = json::parse(line, nodes, decoded);
        if err.len != 0 { continue; }
        if value::flag(row, "isSidechain") { continue; }
        let kind = value::text(row, "type");
        if cwd.len == 0 {
            let relocated = value::text(row, "relocatedCwd");
            if relocated.len > 0 { cwd.append(relocated); }
            else {
                let here = value::text(row, "cwd");
                if here.len > 0 { cwd.append(here); }
            }
        }
        if kind == "custom-title" {
            var value_title: u8[>..] = [];
            value_title.append(value::text(row, "customTitle"));
            if value_title.len > 0 { custom.clear(); custom.append(value_title[..]); }
        } else if kind == "ai-title" && summary.len == 0 {
            let value_title = value::text(row, "aiTitle");
            if value_title.len > 0 { summary.append(value_title); }
        } else if kind == "summary" && summary.len == 0 {
            let value_title = value::text(row, "summary");
            if value_title.len > 0 { summary.append(value_title); }
        } else if kind == "user" && preview.len == 0 {
            append_text(json::member(json::member(row, "message"), "content"), preview);
            if preview.len == 0 { append_text(json::member(row, "message"), preview); }
        }
    }
    if custom.len > 0 { title.append(custom[..]); }
    else if summary.len > 0 { title.append(summary[..]); }
    else if preview.len > 0 { clip_title(preview[..], title); }
    return title.len > 0 || preview.len > 0 || cwd.len > 0;
}

fn locate_claude(native: const u8[:], out: u8[>..]&) -> bool {
    out.clear();
    if !uuid_id(native) { return false; }
    var projects: u8[>..] = [];
    if !claude_projects(projects) { return false; }
    var dirs: dirscan::Entry[>..] = [];
    if !dirscan::read(projects, dirs) { return false; }
    let name = str(native, ".jsonl");
    for dir in dirs {
        if dir.kind != 2 { continue; }
        let candidate = config::join_path(config::join_path(projects, dir.name), name);
        if stat_kind(candidate, false) == 1 {
            out.append(candidate);
            return true;
        }
    }
    return false;
}

fn list_claude(seen_ids: u8[>..]&, first: bool&, out: u8[>..]&, project: const u8[:]) {
    var projects: u8[>..] = [];
    if !claude_projects(projects) { return; }
    var dirs: dirscan::Entry[>..] = [];
    if !dirscan::read(projects, dirs) { return; }
    var emitted = 0;
    var scanned = 0;
    for dir in dirs {
        if dir.kind != 2 || emitted >= MAX_LIST || scanned >= MAX_SCAN { continue; }
        let folder = config::join_path(projects, dir.name);
        var files: dirscan::Entry[>..] = [];
        if !dirscan::read(folder, files) { continue; }
        for file in files {
            if file.kind != 1 || emitted >= MAX_LIST || scanned >= MAX_SCAN { continue; }
            if !ends_with(file.name, ".jsonl") { continue; }
            let native = file.name[..file.name.len - 6];
            if !uuid_id(native) { continue; }
            scanned++;
            if seen(seen_ids[..], "claude", native) { continue; }
            let full = config::join_path(folder, file.name);
            var title: u8[>..] = [];
            var preview: u8[>..] = [];
            var cwd: u8[>..] = [];
            if !claude_scan_record(full, title, preview, cwd) { continue; }
            if project.len > 0 && cwd.len > 0 && cwd[..] != project { continue; }
            remember(seen_ids, "claude", native);
            if !first { out.push(','); }
            first = false;
            let updated = stat_mtime(full, false) * 1000;
            summary_json("claude", native, title[..], preview[..], cwd[..], updated, false, out);
            emitted++;
        }
    }
}

fn append_item(out: u8[>..]&, first: bool&, ordinal: i64, kind: const u8[:], text: const u8[:]) {
    if text.len == 0 || ordinal > MAX_ITEMS { return; }
    if !first { out.push(','); }
    first = false;
    let id = str("h-", ordinal);
    if kind == "user" {
        format(out, "{\"id\":", value::quoted(id)[..], ",\"ordinal\":", ordinal,
            ",\"ts\":null,\"turnId\":", value::quoted(id)[..],
            ",\"type\":\"user_message\",\"content\":[{\"type\":\"text\",\"text\":",
            value::quoted(text)[..], "}]}");
    } else {
        format(out, "{\"id\":", value::quoted(id)[..], ",\"ordinal\":", ordinal,
            ",\"ts\":null,\"turnId\":null,\"type\":\"agent_message\",\"text\":",
            value::quoted(text)[..], ",\"streaming\":false}");
    }
}

fn claude_items(native: const u8[:], out: u8[>..]&) -> bool {
    var file: u8[>..] = [];
    if !locate_claude(native, file) { return false; }
    var raw: u8[>..] = [];
    if !store::read_bounded(file, MAX_FILE, raw) { out.append("[]"); return true; }
    out.append("[");
    var first = true;
    var ordinal: i64 = 0;
    for line in split(raw, '\n') {
        if line.len == 0 || ordinal >= MAX_ITEMS { continue; }
        var nodes: json::Node[>..] = [];
        var decoded: u8[>..] = [];
        let row, err = json::parse(line, nodes, decoded);
        if err.len != 0 { continue; }
        if value::flag(row, "isSidechain") { continue; }
        let kind = value::text(row, "type");
        if kind != "user" && kind != "assistant" { continue; }
        var text: u8[>..] = [];
        append_text(json::member(json::member(row, "message"), "content"), text);
        if text.len == 0 { continue; }
        ordinal++;
        append_item(out, first, ordinal, kind, text[..]);
    }
    out.push(']');
    return true;
}

fn codex_home(out: u8[>..]&) -> bool {
    return env_or_home("CODEX_HOME", ".codex", out);
}

fn sqlite_text_or_empty(stmt: u64, column: i32, out: u8[>..]&) {
    out.clear();
    if sqlite::kind(stmt, column) == sqlite::TEXT { sqlite::text(stmt, column, out); }
}

fn list_codex_catalog(db_path: const u8[:], seen_ids: u8[>..]&, first: bool&, out: u8[>..]&,
                      project: const u8[:], emitted: i64&) {
    let db = sqlite::connect(db_path, false);
    if db == 0 { return; }
    defer sqlite::close_v2(db);
    let exists = sqlite::prepare(db, "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE name='local_thread_catalog')");
    if exists == 0 { return; }
    defer sqlite::finalize(exists);
    if sqlite::step(exists) != sqlite::ROW || sqlite::integer(exists, 0) == 0 { return; }
    let stmt = sqlite::prepare(db, "SELECT thread_id, display_title, CAST(source_updated_at * 1000 AS INTEGER), cwd FROM local_thread_catalog WHERE missing_candidate=0 AND host_id='local' AND source_kind != 'chatgpt' ORDER BY source_updated_at DESC");
    if stmt == 0 { return; }
    defer sqlite::finalize(stmt);
    loop {
        if emitted >= MAX_LIST { break; }
        let step = sqlite::step(stmt);
        if step == sqlite::DONE { break; }
        if step != sqlite::ROW { break; }
        var native: u8[>..] = [];
        sqlite_text_or_empty(stmt, 0, native);
        if native.len == 0 || seen(seen_ids[..], "codex", native[..]) { continue; }
        var title: u8[>..] = [];
        var cwd: u8[>..] = [];
        sqlite_text_or_empty(stmt, 1, title);
        sqlite_text_or_empty(stmt, 3, cwd);
        if project.len > 0 && cwd.len > 0 && cwd[..] != project { continue; }
        remember(seen_ids, "codex", native[..]);
        if !first { out.push(','); }
        first = false;
        let updated = if sqlite::kind(stmt, 2) == sqlite::INTEGER { sqlite::integer(stmt, 2) } else { 0 };
        summary_json("codex", native[..], title[..], title[..], cwd[..], updated, false, out);
        emitted++;
    }
}

fn rollout_native(name: const u8[:], out: u8[>..]&) -> bool {
    out.clear();
    if !starts_with(name, "rollout-") { return false; }
    if !ends_with(name, ".jsonl") { return false; }
    let stem = name[..name.len - 6];
    if stem.len < 36 { return false; }
    let native = stem[stem.len - 36..];
    if !uuid_id(native) { return false; }
    out.append(native);
    return true;
}

fn consider_codex_file(full: const u8[:], name: const u8[:], seen_ids: u8[>..]&, first: bool&, out: u8[>..]&,
                       project: const u8[:], emitted: i64&, scanned: i64&) {
    if emitted >= MAX_LIST || scanned >= MAX_SCAN { return; }
    var native: u8[>..] = [];
    if !rollout_native(name, native) { return; }
    scanned++;
    if seen(seen_ids[..], "codex", native[..]) { return; }
    var title: u8[>..] = [];
    var preview: u8[>..] = [];
    var cwd: u8[>..] = [];
    if !codex_scan_record(full, title, preview, cwd) { return; }
    if project.len > 0 && cwd.len > 0 && cwd[..] != project { return; }
    remember(seen_ids, "codex", native[..]);
    if !first { out.push(','); }
    first = false;
    summary_json("codex", native[..], title[..], preview[..], cwd[..], stat_mtime(full, false) * 1000, false, out);
    emitted++;
}

fn walk_codex(dir: const u8[:], seen_ids: u8[>..]&, first: bool&, out: u8[>..]&,
              project: const u8[:], emitted: i64&, scanned: i64&) {
    var years: dirscan::Entry[>..] = [];
    if stat_kind(dir, false) != 2 || !dirscan::read(dir, years) { return; }
    for year in years {
        if emitted >= MAX_LIST || scanned >= MAX_SCAN { return; }
        let year_path = config::join_path(dir, year.name);
        if year.kind == 1 { consider_codex_file(year_path, year.name, seen_ids, first, out, project, emitted, scanned); continue; }
        if year.kind != 2 { continue; }
        var months: dirscan::Entry[>..] = [];
        if !dirscan::read(year_path, months) { continue; }
        for month in months {
            if emitted >= MAX_LIST || scanned >= MAX_SCAN { return; }
            let month_path = config::join_path(year_path, month.name);
            if month.kind == 1 { consider_codex_file(month_path, month.name, seen_ids, first, out, project, emitted, scanned); continue; }
            if month.kind != 2 { continue; }
            var days: dirscan::Entry[>..] = [];
            if !dirscan::read(month_path, days) { continue; }
            for day in days {
                if emitted >= MAX_LIST || scanned >= MAX_SCAN { return; }
                let day_path = config::join_path(month_path, day.name);
                if day.kind == 1 { consider_codex_file(day_path, day.name, seen_ids, first, out, project, emitted, scanned); continue; }
                if day.kind != 2 { continue; }
                var files: dirscan::Entry[>..] = [];
                if !dirscan::read(day_path, files) { continue; }
                for file in files {
                    if file.kind != 1 { continue; }
                    consider_codex_file(config::join_path(day_path, file.name), file.name, seen_ids, first, out, project, emitted, scanned);
                }
            }
        }
    }
}

fn codex_scan_record(file: const u8[:], title: u8[>..]&, preview: u8[>..]&, cwd: u8[>..]&) -> bool {
    title.clear(); preview.clear(); cwd.clear();
    var raw: u8[>..] = [];
    if !store::read_bounded(file, MAX_FILE, raw) { return false; }
    for line in split(raw, '\n') {
        if line.len == 0 { continue; }
        var nodes: json::Node[>..] = [];
        var decoded: u8[>..] = [];
        let row, err = json::parse(line, nodes, decoded);
        if err.len != 0 { continue; }
        let payload = json::member(row, "payload");
        if cwd.len == 0 {
            var here: u8[>..] = [];
            here.append(value::text(payload, "cwd"));
            if here.len == 0 { here.append(value::text(row, "cwd")); }
            if here.len > 0 { cwd.append(here[..]); }
        }
        if preview.len == 0 {
            let role = value::text(payload, "role");
            if value::text(row, "type") == "event_msg" && value::text(payload, "type") == "user_message" {
                let message = value::text(payload, "message");
                if message.len > 0 { preview.append(message); }
            } else if role == "user" {
                append_text(json::member(payload, "content"), preview);
                if preview.len == 0 { preview.append(value::text(payload, "message")); }
            }
        }
        if title.len > 0 && preview.len > 0 && cwd.len > 0 { break; }
    }
    if preview.len > 0 { clip_title(preview[..], title); }
    return title.len > 0 || preview.len > 0 || cwd.len > 0;
}

fn match_codex_file(full: const u8[:], name: const u8[:], native: const u8[:], out: u8[>..]&) -> bool {
    var found: u8[>..] = [];
    if !rollout_native(name, found) || found[..] != native { return false; }
    out.clear();
    out.append(full);
    return true;
}

fn locate_codex_rollout(dir: const u8[:], native: const u8[:], out: u8[>..]&) -> bool {
    var years: dirscan::Entry[>..] = [];
    if stat_kind(dir, false) != 2 || !dirscan::read(dir, years) { return false; }
    for year in years {
        let year_path = config::join_path(dir, year.name);
        if year.kind == 1 && match_codex_file(year_path, year.name, native, out) { return true; }
        if year.kind != 2 { continue; }
        var months: dirscan::Entry[>..] = [];
        if !dirscan::read(year_path, months) { continue; }
        for month in months {
            let month_path = config::join_path(year_path, month.name);
            if month.kind == 1 && match_codex_file(month_path, month.name, native, out) { return true; }
            if month.kind != 2 { continue; }
            var days: dirscan::Entry[>..] = [];
            if !dirscan::read(month_path, days) { continue; }
            for day in days {
                let day_path = config::join_path(month_path, day.name);
                if day.kind == 1 && match_codex_file(day_path, day.name, native, out) { return true; }
                if day.kind != 2 { continue; }
                var files: dirscan::Entry[>..] = [];
                if !dirscan::read(day_path, files) { continue; }
                for file in files {
                    if file.kind == 1 && match_codex_file(config::join_path(day_path, file.name), file.name, native, out) {
                        return true;
                    }
                }
            }
        }
    }
    return false;
}

fn list_codex(seen_ids: u8[>..]&, first: bool&, out: u8[>..]&, project: const u8[:]) {
    var root: u8[>..] = [];
    if !codex_home(root) { return; }
    var emitted: i64 = 0;
    let catalog = config::join_path(config::join_path(root[..], "sqlite"), "codex.db");
    if stat_kind(catalog, false) == 1 { list_codex_catalog(catalog, seen_ids, first, out, project, emitted); }
    let dev = config::join_path(config::join_path(root[..], "sqlite"), "codex-dev.db");
    if stat_kind(dev, false) == 1 { list_codex_catalog(dev, seen_ids, first, out, project, emitted); }
    var scanned: i64 = 0;
    walk_codex(config::join_path(root[..], "sessions"), seen_ids, first, out, project, emitted, scanned);
    walk_codex(config::join_path(root[..], "archived_sessions"), seen_ids, first, out, project, emitted, scanned);
}

fn list_into(seen_ids: u8[>..]&, first: bool&, out: u8[>..]&, project: const u8[:],
             include_claude: bool = true, include_codex: bool = true) {
    if include_claude { list_claude(seen_ids, first, out, project); }
    if include_codex { list_codex(seen_ids, first, out, project); }
}

fn exists(agent: const u8[:], native: const u8[:]) -> bool {
    var summary: u8[>..] = [];
    return find_summary(agent, native, summary);
}

fn find_summary(agent: const u8[:], native: const u8[:], out: u8[>..]&) -> bool {
    out.clear();
    if agent == "claude" {
        var file: u8[>..] = [];
        if !locate_claude(native, file) { return false; }
        var title: u8[>..] = [];
        var preview: u8[>..] = [];
        var cwd: u8[>..] = [];
        if !claude_scan_record(file, title, preview, cwd) { return false; }
        summary_json("claude", native, title[..], preview[..], cwd[..], stat_mtime(file, false) * 1000, false, out);
        return true;
    }
    if agent != "codex" || native.len == 0 { return false; }
    var root: u8[>..] = [];
    if !codex_home(root) { return false; }
    var file: u8[>..] = [];
    if !locate_codex_rollout(config::join_path(root[..], "sessions"), native, file) {
        locate_codex_rollout(config::join_path(root[..], "archived_sessions"), native, file);
    }
    var title: u8[>..] = [];
    var preview: u8[>..] = [];
    var cwd: u8[>..] = [];
    if file.len > 0 { codex_scan_record(file, title, preview, cwd); }
    else {
        // Catalog-only Codex desktop threads still open as read-only history.
        title.append(native);
    }
    summary_json("codex", native, title[..], preview[..], cwd[..], if file.len > 0 { stat_mtime(file, false) * 1000 } else { 0 }, false, out);
    return true;
}

fn items_array(agent: const u8[:], native: const u8[:], out: u8[>..]&) -> bool {
    out.clear();
    if agent == "claude" { return claude_items(native, out); }
    if agent != "codex" { return false; }
    var root: u8[>..] = [];
    if !codex_home(root) { out.append("[]"); return false; }
    var file: u8[>..] = [];
    if !locate_codex_rollout(config::join_path(root[..], "sessions"), native, file) {
        locate_codex_rollout(config::join_path(root[..], "archived_sessions"), native, file);
    }
    if file.len == 0 { out.append("[]"); return true; }
    var raw: u8[>..] = [];
    if !store::read_bounded(file, MAX_FILE, raw) { out.append("[]"); return true; }
    out.append("[");
    var first = true;
    var ordinal: i64 = 0;
    for line in split(raw, '\n') {
        if line.len == 0 || ordinal >= MAX_ITEMS { continue; }
        var nodes: json::Node[>..] = [];
        var decoded: u8[>..] = [];
        let row, err = json::parse(line, nodes, decoded);
        if err.len != 0 { continue; }
        let payload = json::member(row, "payload");
        var text: u8[>..] = [];
        var kind: u8[>..] = [];
        if value::text(row, "type") == "event_msg" {
            let event = value::text(payload, "type");
            if event == "user_message" { kind.append("user"); text.append(value::text(payload, "message")); }
            else if event == "agent_message" { kind.append("assistant"); text.append(value::text(payload, "message")); }
        } else if value::text(payload, "role") == "user" || value::text(payload, "role") == "assistant" {
            kind.append(value::text(payload, "role"));
            append_text(json::member(payload, "content"), text);
        }
        if kind.len == 0 || text.len == 0 { continue; }
        ordinal++;
        append_item(out, first, ordinal, kind[..], text[..]);
    }
    out.push(']');
    return true;
}

fn items_wrap(agent: const u8[:], native: const u8[:], out: u8[>..]&) -> bool {
    var items: u8[>..] = [];
    if !items_array(agent, native, items) { out.append("{\"items\":[],\"hasMore\":false}"); return false; }
    format(out, "{\"items\":", items[..], ",\"hasMore\":false}");
    return true;
}
