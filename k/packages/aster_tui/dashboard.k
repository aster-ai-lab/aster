namespace tui;
import std;
import os;
import json;
import aster_json;
import aster_acp_client;
import path;
import ktui;
import text.unicode;
import aster_cli.sessions;
import aster_core.config_paths;
import .search;
import .turn;

// Scope the list to the current workspace. The CLI inventory already filters
// hidden entries and resolves the two sources of session summaries.
fn refresh_sessions(search: Search&, rows: const SessionRow[:], labels: const u8[:]) {
    search.hits.clear();
    search.selected = 0;
    for row, index in rows {
        match_row(search, labels, row.start, row.end, index);
    }
}

fn open_dashboard(search: Search&, rows: SessionRow[>..]&, labels: u8[>..]&, directory: const u8[:], current: const u8[:], resume: bool, filter: const u8[:]) -> bool {
    var log = sessions::History { .. };
    if !sessions::load(log, directory, true) { return false; }
    var view = Search { kind: if resume { SearchKind.Resume } else { SearchKind.Dashboard }, .. };
    if filter.len > 0 && !search_insert(view, filter) { return false; }
    rows.clear();
    labels.clear();
    sort(log.rows[..]) { a, b =>
        a.active > b.active || (a.active == b.active && (a.nanos > b.nanos ||
            (a.nanos == b.nanos && compare(a.id, b.id) < 0)))
    }
    for item in log.rows {
        let selected = item.id[..] == current;
        if item.headless || (selected && resume) { continue; }
        let title = log.titles[item.title..item.end];
        var row = SessionRow { start: labels.len, end: 0, .. };
        row.id.append(item.id[..]);
        if selected { labels.append("[current] "); }
        if valid_title(title) { labels.append(title); }
        else { labels.append("Untitled"); }
        format(labels, "   ", item.updated[..], "   ", item.id[..]);
        row.end = labels.len;
        rows.push(row);
    }
    search = copy(view);
    refresh_sessions(search, rows, labels);
    return true;
}

fn valid_title(title: const u8[:]) -> bool {
    if trim(title).len == 0 || title.len > 256 || !unicode::valid_utf8(title) { return false; }
    each_utf8(title) { cp => if ktui::is_control(cp as u32) { return false; } }
    return true;
}

fn stored_title(directory: const u8[:], current: const u8[:]) -> u8[>..] {
    var inventory = sessions::History { .. };
    if sessions::load(inventory, directory, true) {
        for item in inventory.rows {
            if item.id[..] == current {
                let text = inventory.titles[item.title..item.end];
                if valid_title(text) { return str(text); }
                break;
            }
        }
    }
    return str("");
}

fn automatic_title(entries: const TurnBlock[:], history: const u8[:], fallback: const u8[:]) -> u8[>..] {
    for item in entries {
        if item.role != .User { continue; }
        let text = trim(history[item.start..item.end]);
        if text.len == 0 || text[0] == '/' { continue; }
        var end = 0;
        var cells = 0;
        while end < text.len && text[end] >= 32 {
            let next, step = ktui::next_grapheme(text, end);
            if cells + step > 80 || next > 256 { break; }
            cells += step;
            end = next;
        }
        if end > 0 { return str(trim(text[..end])); }
    }
    return str(fallback);
}

fn set_directory(current: const u8[:], raw: const u8[:], next: u8[>..]&) -> bool {
    if raw.len == 0 || raw.len > 4096 { return false; }
    for c in raw { if c < 32 || c == 127 { return false; } }
    var input: u8[>..] = [];
    if raw == "~" || starts_with(raw, "~/") {
        let home = config::home();
        if home.len == 0 { return false; }
        if raw.len == 1 { input.append(home); } else { path::join(home, raw[2..], input); }
    } else if path::is_abs(raw) { input.append(raw); }
    else { path::join(if next.len > 0 { next[..] } else { current }, raw, input); }
    var canonical: u8[>..] = [];
    if !realpath(input, canonical) || !is_dir(canonical) || canonical.len > 3800 || !unicode::valid_utf8(canonical) { return false; }
    next = str(canonical[..]);
    return true;
}

// A standalone ACP process owns its catalog. Only the latest filter may
// replace the visible rows, even when the user edits during a request.
fn catalog_rows(search: Search&, rows: SessionRow[>..]&, labels: u8[>..]&, packet: json::Node?, active: const u8[:]) {
    if !search.remote || search.refresh { return; }
    search.hits.clear();
    search.selected = 0;
    rows.clear();
    labels.clear();
    let result = json::member(packet, "result");
    search.unavailable = !result;
    let items = json::member(result, "sessions");
    guard items else { return; }
    json::each(items) { item =>
        let id = value::text(item, "id");
        if id.len > 0 && id != active && id.len <= 128 && acpclient::display_id(id) &&
           value::text(item, "source") == "local" && value::number(item, "numMessages") > 0 &&
           value::text(item, "sessionKind") != "headless" {
            var row = SessionRow { start: labels.len, end: 0, .. };
            row.id.append(id);
            let title = value::text(item, "summary");
            labels.append(if valid_title(title) { title } else { id });
            let updated = value::text(item, "updatedAt");
            if updated.len >= 10 && acpclient::display_id(updated) { format(labels, "   ", updated[..10]); }
            format(labels, "   ", id);
            row.end = labels.len;
            search.hits.push(SearchHit { start: row.start, end: row.end, entry: rows.len, offset: 0 });
            rows.push(row);
        }
    }
}
