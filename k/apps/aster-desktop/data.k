// Persistence, catalog, workspace, git, and provider helpers for K Desktop Host.
namespace desktopdata;

import std;
import os;
import json;
import time;
import path;
import sync;
import text.unicode;
import aster_os;
import aster_core.accounts;
import aster_core.effect_log;
import aster_core.session_catalog;
import aster_core.session_groups;
import aster_core.store;
import aster_core.store_files;
import aster_core.prefix;
import aster_core.config;
import aster_core.config_paths;
import aster_core.process;
import aster_core.value;
import .policy;
import .acp_runtime;
import .harnesses;
import .connections;
import .history;

fn epoch_ms(item: json::Node?, key: const u8[:]) -> i64 {
    let raw = value::text(item, key);
    var seconds = 0;
    if raw.len == 0 || !time::parse_rfc3339(raw, seconds) { return 0; }
    return seconds * 1000;
}

fn thread_flags(dir: const u8[:], archived: bool&, pinned: bool&) {
    var data: u8[>..] = [];
    if !store::read_bounded(config::join_path(dir, "desktop-state.json"), 4096, data) { return; }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let state, issue = json::parse(data, nodes, decoded);
    if issue.len == 0 { archived = value::flag(state, "archived"); pinned = value::flag(state, "pinned"); }
}

fn default_title_from_text(text: const u8[:], out: u8[>..]&) {
    let trimmed = trim(text);
    if trimmed.len == 0 { return; }
    let first_line, _, _ = split_once(trimmed, '\n');
    let clean = trim(first_line);
    if clean.len == 0 { return; }
    var end = min(clean.len, 72);
    while end > 0 && end < clean.len && (clean[end] & 0xC0) == 0x80 {
        end--;
    }
    if end == 0 { return; }
    out.append(clean[..end]);
    if end < clean.len { out.append("…"); }
}

fn first_user_message_from_items(dir: const u8[:], out: u8[>..]&) {
    var rich: u8[>..] = [];
    if !store::read_bounded(config::join_path(dir, "desktop-items.json"), store::MAX_HISTORY, rich) || rich.len < 2 { return; }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let parsed, err = json::parse(rich, nodes, decoded);
    if err.len != 0 { return; }
    guard parsed else { return; }
    if !value::is_array(parsed) { return; }
    json::each(parsed) { item =>
        if out.len > 0 { return; }
        if value::text(item, "type") == "user_message" {
            let content = json::member(item, "content");
            if content && value::is_array(content) {
                json::each(content) { part =>
                    if out.len > 0 { return; }
                    if value::text(part, "type") == "text" {
                        let text = value::text(part, "text");
                        if text.len > 0 { default_title_from_text(text, out); }
                    }
                }
            }
        }
    }
}

fn thread_title(dir: const u8[:], out: u8[>..]&) {
    var data: u8[>..] = [];
    if store::read_bounded(config::join_path(dir, "automatic-title.json"), 4096, data) {
        var nodes: json::Node[>..] = [];
        var decoded: u8[>..] = [];
        let title, issue = json::parse(data, nodes, decoded);
        if issue.len == 0 {
            let value, ok = json::as_string(title);
            if ok {
                let t = trim(value);
                if t.len > 0 { out.append(t); return; }
            }
        }
    }
    first_user_message_from_items(dir, out);
}

fn save_default_title(state: const u8[:], cwd: const u8[:], native: const u8[:], title: const u8[:]) {
    let clean = trim(title);
    if clean.len == 0 || clean.len > 512 || !unicode::valid_utf8(clean) { return; }
    var dir: u8[>..] = [];
    if !locate_session_dir(state, cwd, native, dir) { return; }
    let file = config::join_path(dir, "automatic-title.json");
    if stat_kind(file, false) != 0 { return; }
    store::write_private_fast(file, value::quoted(clean));
}

fn locate_session_dir(state: const u8[:], cwd: const u8[:], native: const u8[:], dir: u8[>..]&) -> bool {
    dir.clear();
    if store::locate(state, cwd, native, dir) && dir.len > 0 { return true; }
    var quick_root: u8[>..] = [];
    desktopacp::quick_chat_root(state, quick_root);
    if quick_root[..] != state && store::locate(quick_root[..], cwd, native, dir) && dir.len > 0 { return true; }
    dir.clear();
    let ws_state = config::join_path(cwd, ".aster");
    if store::locate(ws_state, cwd, native, dir) && dir.len > 0 { return true; }
    dir.clear();
    return false;
}

fn saved_workspaces(state: const u8[:], cwd: const u8[:]) -> u8[>..] {
    var paths: u8[>..] = [];
    var raw: u8[>..] = [];
    if !store::read_bounded(config::join_path(state, "desktop-projects.json"), 262144, raw) { return paths; }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let list, err = json::parse(raw, nodes, decoded);
    guard list else { return paths; }
    if err.len > 0 || !value::is_array(list) { return paths; }
    json::each(list) { item =>
        let project = value::text(item, "path");
        if project.len > 0 && project != cwd && !contains(project, 0) && stat_kind(project, false) == 2 {
            paths.append(project);
            paths.push(0);
        }
    }
    return paths;
}

// A thread ID carries no cwd. Resolve it only against registered projects
// and require the session metadata to match the candidate workspace.
fn thread_workspace(state: const u8[:], cwd: const u8[:], native: const u8[:]) -> u8[>..] {
    var dir: u8[>..] = [];
    if locate_session_dir(state, cwd, native, dir) { return str(cwd); }
    let projects = saved_workspaces(state, cwd);
    for project in split(projects[..], 0) {
        if project.len > 0 && locate_session_dir(state, project, native, dir) { return str(project); }
    }
    return str(cwd);
}

const HISTORY_READ_ONLY = "Session recovery failed. History is read-only. You can still export the available messages as Markdown.";

fn history_read_only(dir: const u8[:], native: const u8[:]) -> bool {
    var journal = effects::Journal { .. };
    return effects::inspect(journal, dir, native).len > 0;
}

fn append_recovery_notice(items: u8[>..]&) {
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let list, err = json::parse(items, nodes, decoded);
    var ordinal = 0;
    if list && err.len == 0 && value::is_array(list) {
        json::each(list) { item =>
            ordinal = max(ordinal, min(9007199254740990, value::number(item, "ordinal", 0)));
        }
        let nonempty = nodes.len > 1;
        items.resize(items.len - 1, 0);
        if nonempty { items.push(','); }
    } else {
        items.clear();
        items.push('[');
    }
    format(items, "{\"id\":\"recovery-error\",\"ordinal\":", ordinal + 1,
        ",\"ts\":null,\"turnId\":null,\"type\":\"notice\",\"level\":\"error\",\"text\":",
        value::quoted(HISTORY_READ_ONLY)[..], "}]");
}

fn interrupted_turn_resumable(native: const u8[:], cwd: const u8[:], state: const u8[:]) -> bool {
    var dir: u8[>..] = [];
    if !locate_session_dir(state, cwd, native, dir) { return false; }
    var log = effects::Journal { .. };
    let error = effects::open(log, dir, native);
    defer effects::close(log);
    if error.len != 0 { return false; }
    let ids = effects::unresolved(log);
    return ids[..] == "[]" && transcript::can_resume(log);
}

fn save_items_snapshot(state: const u8[:], cwd: const u8[:], native: const u8[:], items_json: const u8[:]) {
    var dir: u8[>..] = [];
    if !locate_session_dir(state, cwd, native, dir) { return; }
    store::write_private_fast(config::join_path(dir, "desktop-items.json"), items_json);
}

fn append_listed_store(scan_state: const u8[:], cwd: const u8[:], state: const u8[:],
                       seen_ids: u8[>..]&, first: bool&, out: u8[>..]&) {
    var query = inventory::Query { shell: false, limit: 100, .. };
    var sessions: u8[>..] = [];
    if !inventory::list(scan_state, cwd, query, sessions) { return; }
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let root, err = json::parse(sessions, nodes, strings);
    if err.len > 0 { return; }
    let entries = json::member(root, "sessions");
    guard entries else { return; }
    if !value::is_array(entries) { return; }
    json::each(entries) { item =>
        let native = value::text(item, "id");
        let needle = str("|", native, "|");
        if native.len > 0 && find(seen_ids, needle[..]) < 0 {
            seen_ids.append(needle[..]);
            if !first { out.push(','); }
            first = false;
            let updated = epoch_ms(item, "updatedAt");
            var dir: u8[>..] = [];
            var archived = false;
            var pinned = false;
            var custom_title: u8[>..] = [];
            if locate_session_dir(state, cwd, native, dir) {
                thread_flags(dir, archived, pinned);
                thread_title(dir, custom_title);
            }
            let prompt = value::text(item, "firstPrompt");
            let item_summary = value::text(item, "summary");
            var fallback_title: u8[>..] = [];
            if custom_title.len == 0 && item_summary.len == 0 && prompt.len > 0 {
                default_title_from_text(prompt, fallback_title);
            }
            let summary_title = if custom_title.len > 0 { custom_title[..] }
                else if item_summary.len > 0 { item_summary }
                else if fallback_title.len > 0 { fallback_title[..] }
                else { "" };
            format(out, "{\"id\":", value::quoted(str("aster:", native))[..],
                ",\"agentId\":\"aster\",\"nativeId\":", value::quoted(native)[..],
                ",\"title\":", value::quoted(summary_title)[..],
                ",\"preview\":", value::quoted(if prompt.len > 0 { prompt } else { summary_title })[..],
                ",\"cwd\":", value::quoted(cwd)[..], ",\"createdAt\":null,\"updatedAt\":", updated,
                ",\"source\":\"aster\",\"origin\":null,\"status\":\"idle\",\"live\":false,\"resumable\":true,",
                "\"parent\":null,\"childCount\":0,\"model\":null,\"archived\":", archived, ",\"pinned\":", pinned, ",\"internal\":false,\"unseenFailureId\":null,");
            format(out, "\"firstPrompt\":", value::quoted(prompt)[..],
                ",\"numMessages\":", value::number(item, "numMessages"), "}");
        }
    }
}

fn list_threads_into(cwd: const u8[:], state: const u8[:], seen_ids: u8[>..]&, first: bool&, out: u8[>..]&,
                     include_aster: bool = true, include_claude: bool = true, include_codex: bool = true) {
    if include_aster {
        append_listed_store(state, cwd, state, seen_ids, first, out);
        var quick_root: u8[>..] = [];
        desktopacp::quick_chat_root(state, quick_root);
        if quick_root[..] != state {
            append_listed_store(quick_root[..], cwd, state, seen_ids, first, out);
        }
        let ws_state = config::join_path(cwd, ".aster");
        if ws_state[..] != state {
            append_listed_store(ws_state, cwd, state, seen_ids, first, out);
        }
        let projects = saved_workspaces(state, cwd);
        for project in split(projects[..], 0) {
            if project.len > 0 {
                append_listed_store(config::join_path(project, ".aster"), project, state, seen_ids, first, out);
            }
        }
    }
    if include_claude || include_codex {
        desktophistory::list_into(seen_ids, first, out, cwd,
            include_claude && desktopharness::settings(state, "claude").access.history,
            include_codex && desktopharness::settings(state, "codex").access.history);
    }
}

fn list_threads(cwd: const u8[:], state: const u8[:], out: u8[>..]&) -> bool {
    var seen_ids: u8[>..] = [];
    var first = true;
    out.append("{\"threads\":[");
    list_threads_into(cwd, state, seen_ids, first, out);
    out.append("],\"nextCursor\":null}");
    return true;
}

fn sidebar_state_file(state: const u8[:]) -> u8[>..] {
    return config::join_path(state, "desktop-sidebar-groups.jsonl");
}

fn read_sidebar_state(state: const u8[:], out: u8[>..]&) {
    out.clear();
    store::read_bounded(sidebar_state_file(state), 65536, out);
}

fn grouped_threads(cwd: const u8[:], state: const u8[:], out: u8[>..]&) -> bool {
    var flat: u8[>..] = [];
    if !list_threads(cwd, state, flat) { return false; }
    var saved: u8[>..] = [];
    read_sidebar_state(state, saved);
    return session_groups::grouped_json(flat[..], saved[..], out);
}

fn sidebar_group_update(state: const u8[:], key: const u8[:], collapsed: bool, hidden: bool,
                        out: u8[>..]&) -> bool {
    var saved: u8[>..] = [];
    read_sidebar_state(state, saved);
    var next: u8[>..] = [];
    if !session_groups::append_state(saved[..], key, collapsed, hidden, next) { return false; }
    if !store::private_dir(state) || !store::write_private(sidebar_state_file(state), next[..]) { return false; }
    format(out, "{\"key\":", value::quoted(key)[..], ",\"collapsed\":", collapsed,
        ",\"hidden\":", hidden, "}");
    return true;
}

fn thread_items_array(native: const u8[:], cwd: const u8[:], state: const u8[:], out: u8[>..]&, dir_out: u8[>..]&, agent: const u8[:] = "aster") -> bool {
    dir_out.clear();
    if agent != "aster" {
        return desktophistory::items_array(agent, native, out);
    }
    if !locate_session_dir(state, cwd, native, dir_out) || dir_out.len == 0 {
        out.append("[]");
        return false;
    }
    // Prefer rich desktop-items.json directly without double JSON parse/re-encode.
    var rich: u8[>..] = [];
    if store::read_bounded(config::join_path(dir_out, "desktop-items.json"), store::MAX_HISTORY, rich) && rich.len > 1 {
        let trimmed = trim(rich);
        if trimmed.len >= 2 && trimmed[0] == '[' && trimmed[trimmed.len - 1] == ']' {
            out.append(trimmed);
            return true;
        }
    }
    var wrap: u8[>..] = [];
    thread_items(native, cwd, state, wrap);
    let prefix = "{\"items\":";
    let suffix = ",\"hasMore\":false}";
    if starts_with(wrap, prefix) && ends_with(wrap, suffix) && wrap.len >= prefix.len + suffix.len {
        out.append(wrap[prefix.len..wrap.len - suffix.len]);
    } else {
        out.append("[]");
    }
    return true;
}

fn thread_items(native: const u8[:], cwd: const u8[:], state: const u8[:], out: u8[>..]&, agent: const u8[:] = "aster") -> bool {
    if agent != "aster" {
        return desktophistory::items_wrap(agent, native, out);
    }
    var dir: u8[>..] = [];
    if !locate_session_dir(state, cwd, native, dir) || dir.len == 0 {
        out.append("{\"items\":[],\"hasMore\":false}");
        return true;
    }
    // Prefer rich desktop-items.json (preserves streamed tool calls, reasoning, turn_end) when present.
    var rich: u8[>..] = [];
    if store::read_bounded(config::join_path(dir, "desktop-items.json"), store::MAX_HISTORY, rich) && rich.len > 1 {
        var rnodes: json::Node[>..] = [];
        var rbuf: u8[>..] = [];
        let parsed, rerr = json::parse(rich, rnodes, rbuf);
        if rerr.len == 0 && value::is_array(parsed) {
            format(out, "{\"items\":", rich[..], ",\"hasMore\":false}");
            return true;
        }
    }
    var raw: u8[>..] = [];
    let file = config::join_path(dir, str(native, ".jsonl"));
    if !store::read_bounded(file, store::MAX_HISTORY, raw) {
        out.append("{\"items\":[],\"hasMore\":false}");
        return true;
    }
    out.append("{\"items\":[");
    var first = true;
    var prompt: u8[>..] = [];
    for line in split(raw, '\n') {
        if line.len == 0 { continue; }
        var nodes: json::Node[>..] = [];
        var decoded: u8[>..] = [];
        let fact, issue = json::parse(line, nodes, decoded);
        if issue.len != 0 { continue; }
        let kind = value::text(fact, "type");
        let payload = json::member(fact, "payload");
        let seq = value::number(fact, "seq", -1);
        let key = value::text(fact, "key");
        if seq < 1 || key.len == 0 || !payload { continue; }
        let text = value::text(payload, "text");
        if kind == "model.failed" {
            let status = value::number(payload, "http_status", -1);
            if status < 400 || status > 599 { continue; }
            if !first { out.push(','); }
            first = false;
            let turn_id = if prompt.len > 0 { value::quoted(prompt) } else { str("null") };
            format(out, "{\"id\":", value::quoted(key)[..], ",\"ordinal\":", seq,
                ",\"ts\":null,\"turnId\":", turn_id[..], ",\"type\":\"notice\",\"level\":\"error\",\"text\":\"Model request failed (HTTP ",
                status, ").\"}");
            continue;
        }
        if kind == "model.turn" {
            if value::text(payload, "kind") != "text" { continue; }
        } else if kind != "user.message" || text.len == 0 { continue; }
        if !first { out.push(','); }
        first = false;
        if kind == "user.message" {
            format(out, "{\"id\":", value::quoted(key)[..], ",\"ordinal\":", seq,
                ",\"ts\":null,\"turnId\":", value::quoted(key)[..],
                ",\"type\":\"user_message\",\"content\":[{\"type\":\"text\",\"text\":",
                value::quoted(text)[..], "}]}");
            let saved = str(key);
            prompt.clear();
            prompt.append(saved);
        } else {
            format(out, "{\"id\":", value::quoted(key)[..], ",\"ordinal\":", seq,
                ",\"ts\":null,\"turnId\":null,\"type\":\"agent_message\",\"text\":",
                value::quoted(text)[..], ",\"streaming\":false}");
        }
    }
    out.append("],\"hasMore\":false}");
    return true;
}

fn thread_turns(native: const u8[:], cwd: const u8[:], state: const u8[:], out: u8[>..]&) -> bool {
    var dir: u8[>..] = [];
    if !locate_session_dir(state, cwd, native, dir) || dir.len == 0 { out.append("{\"turns\":[]}"); return true; }
    var raw: u8[>..] = [];
    if !store::read_bounded(config::join_path(dir, str(native, ".jsonl")), store::MAX_HISTORY, raw) { out.append("{\"turns\":[]}"); return true; }
    out.append("{\"turns\":[");
    var first = true;
    var prompt_id: u8[>..] = [];
    var prompt: u8[>..] = [];
    var reply: u8[>..] = [];
    var prompt_ordinal: i64 = 0;
    for line in split(raw, '\n') {
        if line.len == 0 { continue; }
        var nodes: json::Node[>..] = [];
        var decoded: u8[>..] = [];
        let fact, issue = json::parse(line, nodes, decoded);
        if issue.len != 0 { continue; }
        let kind = value::text(fact, "type");
        let payload = json::member(fact, "payload");
        if !payload || value::text(payload, "kind") != "text" { continue; }
        let text = value::text(payload, "text");
        if kind == "user.message" {
            if prompt_id.len > 0 {
                if !first { out.push(','); }
                first = false;
                let reply_json: u8[>..] = if reply.len > 0 { value::quoted(reply)[..] } else { str("null") };
                format(out, "{\"itemId\":", value::quoted(prompt_id)[..], ",\"ordinal\":", prompt_ordinal,
                    ",\"prompt\":", value::quoted(prompt)[..], ",\"reply\":", reply_json[..], "}");
            }
            let next_id = str(value::text(fact, "key"));
            let next_prompt = str(text);
            prompt_id.clear(); prompt_id.append(next_id[..]);
            prompt.clear(); prompt.append(next_prompt[..]); reply.clear(); prompt_ordinal = value::number(fact, "seq");
        } else if kind == "model.turn" && prompt_id.len > 0 { reply.append(text); }
    }
    if prompt_id.len > 0 {
        if !first { out.push(','); }
        let reply_json: u8[>..] = if reply.len > 0 { value::quoted(reply)[..] } else { str("null") };
        format(out, "{\"itemId\":", value::quoted(prompt_id)[..], ",\"ordinal\":", prompt_ordinal,
            ",\"prompt\":", value::quoted(prompt)[..], ",\"reply\":", reply_json[..], "}");
    }
    out.append("]}");
    return true;
}

fn thread_find(native: const u8[:], cwd: const u8[:], state: const u8[:], query: const u8[:], out: u8[>..]&) -> bool {
    var dir: u8[>..] = [];
    if !locate_session_dir(state, cwd, native, dir) || dir.len == 0 || query.len == 0 || query.len > 4096 {
        out.append("{\"matches\":[]}");
        return true;
    }
    var needle = str(query); to_lower(needle[..]);
    var items_wrap: u8[>..] = [];
    if !thread_items(native, cwd, state, items_wrap) { out.append("{\"matches\":[]}"); return true; }
    var inodes: json::Node[>..] = [];
    var ibuf: u8[>..] = [];
    let root, err = json::parse(items_wrap, inodes, ibuf);
    if err.len != 0 { out.append("{\"matches\":[]}"); return true; }
    let list = json::member(root, "items");
    guard list else { out.append("{\"matches\":[]}"); return true; }
    if !value::is_array(list) { out.append("{\"matches\":[]}"); return true; }
    out.append("{\"matches\":[");
    var first = true;
    json::each(list) { item =>
        let itype = value::text(item, "type");
        var text: u8[>..] = [];
        if itype == "user_message" {
            let content = json::member(item, "content");
            if content && value::is_array(content) {
                json::each(content) { part => if value::text(part, "type") == "text" { text.append(value::text(part, "text")); } }
            }
        } else if itype == "agent_message" || itype == "reasoning" {
            text.append(value::text(item, "text"));
        }
        if text.len > 0 {
            to_lower(text[..]);
            var count: i64 = 0;
            var at = 0;
            while at < text.len {
                let found = find(text[at..], needle[..]);
                if found < 0 { break; }
                count++; at += found + needle.len;
            }
            if count > 0 {
                if !first { out.push(','); }
                first = false;
                format(out, "{\"itemId\":", value::quoted(value::text(item, "id"))[..],
                    ",\"ordinal\":", value::number(item, "ordinal"), ",\"count\":", count, "}");
            }
        }
    }
    out.append("]}");
    return true;
}

fn thread_raw(native: const u8[:], cwd: const u8[:], state: const u8[:], out: u8[>..]&) -> bool {
    var dir: u8[>..] = [];
    if !locate_session_dir(state, cwd, native, dir) || dir.len == 0 { out.append("{\"entries\":[]}"); return true; }
    var raw: u8[>..] = [];
    if !store::read_bounded(config::join_path(dir, str(native, ".jsonl")), store::MAX_HISTORY, raw) {
        out.append("{\"entries\":[]}");
        return true;
    }
    out.append("{\"entries\":[");
    var first = true;
    for line in split(raw, '\n') {
        if line.len == 0 { continue; }
        var fact_nodes: json::Node[>..] = [];
        var fact_decoded: u8[>..] = [];
        let fact, fact_issue = json::parse(line, fact_nodes, fact_decoded);
        if fact_issue.len != 0 { continue; }
        let kind = value::text(fact, "type");
        let direction = if kind == "user.message" { "sent" } else if kind == "model.turn" { "received" } else { "" };
        if direction.len == 0 { continue; }
        if !first { out.push(','); }
        first = false;
        format(out, "{\"ts\":0,\"direction\":", value::quoted(direction)[..],
            ",\"text\":", value::quoted(value::text(json::member(fact, "payload"), "text"))[..], "}");
    }
    out.append("]}");
    return true;
}

fn thread_delete(native: const u8[:], cwd: const u8[:], state: const u8[:]) -> bool {
    var dir: u8[>..] = [];
    if !locate_session_dir(state, cwd, native, dir) || dir.len == 0 { return true; }
    return remove_dir_all(dir);
}

fn thread_update(native: const u8[:], cwd: const u8[:], state: const u8[:], params: json::Node?, out: u8[>..]&) -> bool {
    var dir: u8[>..] = [];
    if !locate_session_dir(state, cwd, native, dir) || dir.len == 0 { return false; }
    var archived = false;
    var pinned = false;
    thread_flags(dir, archived, pinned);
    if json::member(params, "archived") { archived = value::flag(params, "archived"); }
    if json::member(params, "pinned") { pinned = value::flag(params, "pinned"); }
    let flags = str("{\"archived\":", archived, ",\"pinned\":", pinned, "}");
    if !store::write_private(config::join_path(dir, "desktop-state.json"), flags) { return false; }
    var title: u8[>..] = [];
    title.append(trim(value::text(params, "title")));
    if title.len == 0 { thread_title(dir, title); }
    if title.len > 0 {
        if title.len > 512 || !unicode::valid_utf8(title) || !store::write_private(
            config::join_path(dir, "automatic-title.json"), value::quoted(title)) { return false; }
    }
    format(out, "{\"thread\":{\"id\":", value::quoted(str("aster:", native))[..],
        ",\"agentId\":\"aster\",\"nativeId\":", value::quoted(native)[..],
        ",\"title\":", value::quoted(title)[..], ",\"cwd\":", value::quoted(cwd)[..],
        ",\"createdAt\":null,\"updatedAt\":0,\"source\":\"aster\",\"origin\":null,",
        "\"status\":\"idle\",\"live\":false,\"resumable\":true,\"parent\":null,\"childCount\":0,\"model\":null,",
        "\"archived\":", archived, ",\"pinned\":", pinned, ",\"internal\":false,\"unseenFailureId\":null}}");
    return true;
}

fn search_threads(cwd: const u8[:], state: const u8[:], query: const u8[:], out: u8[>..]&) {
    out.append("{\"hits\":[]}");
    if query.len == 0 || query.len > 256 { return; }
    var threads_json: u8[>..] = [];
    if !list_threads(cwd, state, threads_json) { return; }
    var tnodes: json::Node[>..] = [];
    var tbuf: u8[>..] = [];
    let root, err = json::parse(threads_json, tnodes, tbuf);
    if err.len != 0 { return; }
    let list = json::member(root, "threads");
    guard list else { return; }
    if !value::is_array(list) { return; }
    var needle = str(query); to_lower(needle[..]);
    out.clear();
    out.append("{\"hits\":[");
    var first = true;
    json::each(list) { th =>
        let title = value::text(th, "title");
        let preview = value::text(th, "preview");
        var hay = str(title, "\n", preview);
        to_lower(hay[..]);
        if find(hay[..], needle[..]) >= 0 {
            if !first { out.push(','); }
            first = false;
            format(out, "{\"thread\":", value::encode(th)[..], ",\"snippet\":", value::quoted(if title.len > 0 { title } else { preview })[..], "}");
        }
    }
    out.append("]}");
}

// Dynamic model & permission mode catalog loaded directly from K aster_core.config + accounts!
struct CatalogIssue {
    code: u8[] = "invalid_config",
    message: u8[>..] = [],
}

fn agent_options(cwd: const u8[:], state: const u8[:], product: const u8[:], out: u8[>..]&, active_mode: const u8[:] = "yolo", active_model: const u8[:] = "") -> CatalogIssue {
    var cat = config::Catalog { desktop: true, .. };
    let pref = desktopharness::settings(state, "aster");
    cat.imports = pref.imports;
    cat.deny_imports = pref.deny;
    if desktopacp::strict_isolation(state) { config::enable_strict_isolation(cat); }
    var overlays: u8[][>..] = [];
    var cfg_file: u8[>..] = [];
    if !env("ASTER_CONFIG", cfg_file) && product == "ToWork" {
        env("TOWORK_ACL", cfg_file);
    }
    let overlay = desktopconnections::file(state);
    if stat_kind(overlay, false) == 1 { overlays.push(overlay[..]); }
    config::load(cat, cwd, cfg_file[..], overlays);
    if cat.error.len > 0 {
        // Reading saved threads must remain possible without a usable catalogue.
        out.append("{\"options\":[],\"commands\":[],\"needsSession\":false}");
        return CatalogIssue { message: copy(cat.error), .. };
    }
    var home: u8[>..] = [];
    desktopacp::quick_chat_root(state, home);
    if !cat.deny_imports {
        var prefs: desktopharness::Preference[>..] = [];
        desktopharness::read_preferences(state, prefs);
        for client in prefs {
            if !client.access.managed { continue; }
            if client.id == "codex" { cat.imports.codex = client.access.credentials; }
            if client.id == "cursor" { cat.imports.cursor = client.access.credentials; }
            if client.id == "grok" { cat.imports.grok = client.access.credentials; }
            if client.id == "quark" { cat.imports.quark = client.access.credentials; }
        }
    }
    accounts::load(cat, home, pref.version);
    let selected = pref.model[..];
    if selected.len > 0 {
        cat.current = config::lookup(cat, selected);
        if cat.current < 0 {
            out.append("{\"options\":[],\"commands\":[],\"needsSession\":false}");
            return CatalogIssue { message: str("Desktop startup model is unavailable: ", selected[..]), .. };
        }
    } else {
        config::select_default(cat);
        if cat.preferred.len > 0 && config::lookup(cat, cat.preferred) < 0 {
            var declared = false;
            for i in cat.models.len {
                if config::model_id(cat, i)[..] == cat.preferred[..] { declared = true; break; }
            }
            var pinned: u8[>..] = [];
            if !declared && (!env("ASTER_DEFAULT_MODEL", pinned) || pinned.len == 0) {
                out.append("{\"options\":[],\"commands\":[],\"needsSession\":false}");
                return CatalogIssue { code: "missing_default_model",
                    message: str("default_model is not declared: ", cat.preferred[..]) };
            }
        }
    }

    var current_model: u8[>..] = [];
    if active_model.len > 0 {
        current_model.append(active_model);
    } else if cat.current >= 0 && cat.current < cat.models.len {
        current_model.append(config::model_id(cat, cat.current)[..]);
    }
    let mode_val = if active_mode.len > 0 { active_mode } else { "yolo" };
    var description: u8[>..] = [];
    for failure in cat.import_failures {
        if description.len > 0 { description.push('\n'); }
        format(description, desktopharness::name(failure.source), " · ");
        if failure.issue == .Credentials { description.append("Sign in to the client and refresh models."); }
        else if failure.issue == .Client { description.append("Install the CLI and check its executable path."); }
        else if failure.issue == .Models { description.append("Could not load the model list. Refresh it in the client and retry."); }
        else if failure.issue == .Version { description.append("No model list for the pinned version. Refresh that client or clear the pin."); }
        else if failure.issue == .Disabled { description.append("Account import is disabled in the host environment."); }
        else { description.append("Check for a conflicting provider in the configuration."); }
    }
    out.append("{\"options\":[{\"id\":\"model\",\"name\":\"Model\",\"description\":");
    if description.len > 0 { out.append(value::quoted(description)); } else { out.append("null"); }
    out.append(",\"category\":\"model\",\"currentValue\":");
    if current_model.len > 0 { out.append(value::quoted(current_model)[..]); }
    else { out.append("\"\""); }
    out.append(",\"choices\":[");
    var first = true;
    for i in cat.models.len {
        if !config::visible(cat, i) { continue; }
        if !first { out.push(','); }
        first = false;
        let m = cat.models[i];
        let p = cat.providers[m.provider];
        let mid = config::model_id(cat, i);
        let display = if m.name.len > 0 { m.name[..] } else { m.id[..] };
        let conn = config::connection(p, m);
        let host = config::service_host(conn.url);
        let src = if p.imported && !m.has_key { p.id[..] } else { "configured" };
        format(out, "{\"value\":", value::quoted(mid)[..],
            ",\"name\":", value::quoted(display)[..],
            ",\"description\":null,\"group\":", value::quoted(p.id)[..],
            ",\"danger\":false,\"credentialSource\":", value::quoted(src)[..]);
        if host.len > 0 { format(out, ",\"serviceHost\":", value::quoted(host)[..]); }
        out.push('}');
    }
    format(out, "]},{\"id\":\"mode\",\"name\":\"Permission mode\",\"description\":null,\"category\":\"mode\",\"currentValue\":",
        value::quoted(mode_val)[..], ",\"choices\":[");
    out.append("{\"value\":\"default\",\"name\":\"Normal\",\"description\":\"Allow workspace reads; ask before changes and commands; host execution requires approval\",\"group\":null,\"danger\":false},");
    out.append("{\"value\":\"accept_edits\",\"name\":\"Accept Edits\",\"description\":\"Allow workspace edits and sandboxed commands; host execution and network grants require approval\",\"group\":null,\"danger\":false},");
    out.append("{\"value\":\"plan\",\"name\":\"Plan\",\"description\":\"Read and plan without workspace writes\",\"group\":null,\"danger\":false},");
    out.append("{\"value\":\"yolo\",\"name\":\"YOLO\",\"description\":\"Run local commands on the host without sandboxing or approval prompts; explicit tool denies still apply\",\"group\":null,\"danger\":true}");
    out.append("]}],\"commands\":[");
    out.append("{\"name\":\"compact\",\"description\":\"Summarize the conversation to free up context\",\"inputHint\":null},");
    out.append("{\"name\":\"clear\",\"description\":\"Clear current conversation\",\"inputHint\":null},");
    out.append("{\"name\":\"status\",\"description\":\"Show current session status\",\"inputHint\":null},");
    out.append("{\"name\":\"help\",\"description\":\"Show available commands\",\"inputHint\":null}");
    out.append("],\"needsSession\":false}");
    return CatalogIssue { .. };
}

struct Notifications {
    mode: u8[..32] = "notifications",
    complete: bool = true,
    input: bool = true,
    error: bool = true,
    background: bool = true,
    badge: bool = true,
    scope: u8[..20] = "attention",
    clear: u8[..20] = "on_thread_open",
}

fn patch_notifications(current: Notifications&, patch: json::Node?) -> bool {
    var next = copy(current);
    let enabled = json::member(patch, "notificationsEnabled");
    if enabled {
        let flag, valid = json::as_bool(enabled);
        if !valid { return false; }
        next.mode.clear();
        next.mode.append(if flag { "notifications" } else { "off" });
    }
    let settings = json::member(patch, "notifications");
    if settings {
        if !value::is_object(settings) || !value::fields(settings, " mode onComplete onInput onError backgroundOnly badgeEnabled badgeScope badgeClear ") { return false; }
        if json::member(settings, "mode") {
            let mode = value::text(settings, "mode");
            if mode != "off" && mode != "notifications" && mode != "sound" && mode != "notifications_and_sound" { return false; }
            next.mode.clear();
            next.mode.append(mode);
        }
        if json::member(settings, "badgeScope") {
            let scope = value::text(settings, "badgeScope");
            if scope != "attention" && scope != "needs_input" { return false; }
            next.scope.clear();
            next.scope.append(scope);
        }
        if json::member(settings, "badgeClear") {
            let clear = value::text(settings, "badgeClear");
            if clear != "on_thread_open" && clear != "on_window_focus" { return false; }
            next.clear.clear();
            next.clear.append(clear);
        }
        for name in ["onComplete", "onInput", "onError", "backgroundOnly", "badgeEnabled"] {
            let field = json::member(settings, name);
            if !field { continue; }
            let flag, valid = json::as_bool(field);
            if !valid { return false; }
            if name == "onComplete" { next.complete = flag; }
            else if name == "onInput" { next.input = flag; }
            else if name == "onError" { next.error = flag; }
            else if name == "backgroundOnly" { next.background = flag; }
            else { next.badge = flag; }
        }
    }
    current = next;
    return true;
}

fn read_settings_patches(state: const u8[:], idle: i64&, close: bool&, timeout: i64&, port: i64&, resume: bool&, editor: u8[>..]&, notifications: Notifications&, auto_title: bool&, strict_isolation: bool&) {
    var raw: u8[>..] = [];
    if !store::read_bounded(config::join_path(state, "desktop-settings.jsonl"), 1048576, raw) { return; }
    for line in split(raw, '\n') {
        if line.len == 0 { continue; }
        var nodes: json::Node[>..] = [];
        var decoded: u8[>..] = [];
        let request, issue = json::parse(line, nodes, decoded);
        if issue.len != 0 { continue; }
        let patch = json::member(json::member(request, "params"), "patch");
        if !patch { continue; }
        if json::member(patch, "idleReleaseMinutes") { idle = value::number(patch, "idleReleaseMinutes", idle); }
        if json::member(patch, "closeToTray") { close = value::flag(patch, "closeToTray"); }
        if json::member(patch, "confirmationTimeoutSecs") { timeout = value::number(patch, "confirmationTimeoutSecs", timeout); }
        if json::member(patch, "port") { port = value::number(patch, "port", port); }
        if json::member(patch, "remoteResume") { resume = value::flag(patch, "remoteResume"); }
        if json::member(patch, "externalEditor") { editor.clear(); editor.append(value::text(patch, "externalEditor")); }
        patch_notifications(notifications, patch);
        if json::member(patch, "autoTitle") { auto_title = value::flag(patch, "autoTitle"); }
        if json::member(patch, "strictIsolation") {
            let value, valid = json::as_bool(json::member(patch, "strictIsolation"));
            if valid { strict_isolation = value; }
        }
    }
}

fn settings_get(state: const u8[:], out: u8[>..]&, local: bool) {
    var idle: i64 = 30;
    var close = true;
    var timeout: i64 = 1800;
    var port: i64 = 0;
    var resume = false;
    var editor: u8[>..] = [];
    var notifications = Notifications { .. };
    var auto_title = false;
    var strict_isolation = false;
    read_settings_patches(state, idle, close, timeout, port, resume, editor, notifications, auto_title, strict_isolation);
    let editor_json: u8[>..] = if editor.len > 0 { value::quoted(editor)[..] } else { str("null") };
    out.append("{\"agents\":");
    desktopharness::settings_json(state, local, out);
    if local { desktopharness::access_json(state, out); }
    out.append(str(",\"customAcpAgents\":[],\"idleReleaseMinutes\":", idle,
        ",\"closeToTray\":", close, ",\"confirmationTimeoutSecs\":", timeout, ",\"port\":", port,
        ",\"remoteResume\":", resume, ",\"externalEditor\":", editor_json[..],
        ",\"notificationsEnabled\":", notifications.mode[..] != "off",
        ",\"notifications\":{\"mode\":", value::quoted(notifications.mode)[..],
        ",\"onComplete\":", notifications.complete, ",\"onInput\":", notifications.input,
        ",\"onError\":", notifications.error, ",\"backgroundOnly\":", notifications.background,
        ",\"badgeEnabled\":", notifications.badge, ",\"badgeScope\":", value::quoted(notifications.scope)[..],
        ",\"badgeClear\":", value::quoted(notifications.clear)[..], "},\"autoTitle\":", auto_title,
        ",\"strictIsolation\":", strict_isolation || config::env_flag("ASTER_STRICT_ISOLATION"), "}"));
}

fn settings_update(payload: const u8[:], state: const u8[:], out: u8[>..]&, local: bool) -> bool {
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let request, issue = json::parse(payload, nodes, decoded);
    let patch = json::member(json::member(request, "params"), "patch");
    if issue.len != 0 || !value::fields(patch,
        " agents clientAccess customAcpAgents idleReleaseMinutes closeToTray confirmationTimeoutSecs port remoteResume externalEditor notificationsEnabled notifications autoTitle strictIsolation ") { return false; }
    var notifications = Notifications { .. };
    if !patch_notifications(notifications, patch) { return false; }
    if json::member(patch, "strictIsolation") {
        let _, valid = json::as_bool(json::member(patch, "strictIsolation"));
        if !valid { return false; }
    }
    if !local && !value::fields(patch, " agents notifications notificationsEnabled idleReleaseMinutes ") { return false; }
    var prefs: desktopharness::Preference[>..] = [];
    if !desktopharness::read_preferences(state, prefs) ||
       !desktopharness::patch_agents(prefs, json::member(patch, "agents"), local) ||
       !desktopharness::patch_access(prefs, json::member(patch, "clientAccess")) { return false; }
    if !store::private_dir(state) { return false; }
    let file = config::join_path(state, "desktop-settings.jsonl");
    var raw: u8[>..] = [];
    if stat_kind(file, false) != 0 && !store::read_bounded(file, 1048576, raw) { return false; }
    format(raw, "{\"launchSettingsV1\":true,\"clientAccessV1\":true,\"params\":{\"patch\":", value::encode(patch)[..], "}}\n");
    if raw.len > 1048576 || !store::write_private(file, raw) { return false; }
    if json::member(patch, "clientAccess") || json::member(patch, "strictIsolation") {
        let audit_file = config::join_path(state, "access-audit.jsonl");
        var audit_raw: u8[>..] = [];
        if stat_kind(audit_file, false) != 0 { store::read_bounded(audit_file, 262144, audit_raw); }
        let iso_node = json::member(patch, "strictIsolation");
        let access_node = json::member(patch, "clientAccess");
        var entry: u8[>..] = [];
        format(entry, "{\"at\":", time::wall_ns() / 1000000, ",\"event\":\"access_policy_updated\"");
        if iso_node { format(entry, ",\"strictIsolation\":", value::flag(patch, "strictIsolation")); }
        if access_node { format(entry, ",\"clientAccess\":", value::encode(access_node)[..]); }
        entry.append("}\n");
        if audit_raw.len + entry.len > 262144 { audit_raw.clear(); }
        audit_raw.append(entry[..]);
        store::write_private(audit_file, audit_raw);
    }
    settings_get(state, out, local);
    return true;
}

fn prefs_get(state: const u8[:], out: u8[>..]&) {
    var raw: u8[>..] = [];
    if store::read_bounded(config::join_path(state, "desktop-prefs.json"), 1048576, raw) && raw.len > 1 {
        var nodes: json::Node[>..] = [];
        var buf: u8[>..] = [];
        let parsed, err = json::parse(raw, nodes, buf);
        if err.len == 0 && parsed {
            format(out, "{\"prefs\":", raw[..], "}");
            return;
        }
    }
    out.append("{\"prefs\":{}}");
}

fn prefs_set(state: const u8[:], params: json::Node?) -> bool {
    let p = json::member(params, "prefs");
    if !p { return false; }
    if !store::private_dir(state) { return false; }
    return store::write_private(config::join_path(state, "desktop-prefs.json"), value::encode(p));
}

// Desktop-only folders are kept in a small host-owned record. The K host uses
// the selected quick-chat folder for future storage operations while retaining
// the main data directory as the authority for settings and agent state.
fn storage_status(state: const u8[:], out: u8[>..]&) {
    var quick: u8[>..] = [];
    desktopacp::storage_config(state, quick);
    let quick_path = if quick.len > 0 { quick[..] } else { state };
    let quick_custom = quick.len > 0;
    format(out, "{\"data\":{\"path\":", value::quoted(state)[..],
        ",\"bytes\":0,\"custom\":false},\"quickChats\":{\"path\":",
        value::quoted(quick_path)[..], ",\"bytes\":0,\"custom\":", quick_custom,
        "},\"earlierQuickChats\":[],\"dataParts\":[]}");
}

fn storage_set(state: const u8[:], params: json::Node?, out: u8[>..]&) -> bool {
    let kind = value::text(params, "kind");
    if kind != "quick_chats" { return false; }
    let requested = trim(value::text(params, "path"));
    var selected: u8[>..] = [];
    if requested.len > 0 {
        if !path::is_abs(requested) || requested.len > 4096 || contains(requested, 0) { return false; }
        if stat_kind(requested, false) == 0 && !store::private_dir(requested) { return false; }
        if stat_kind(requested, false) != 2 || !realpath(requested, selected) || selected.len == 0 { return false; }
        if selected[..] == state { return false; }
        var entries: dirscan::Entry[>..] = [];
        if !dirscan::read(selected[..], entries) || entries.len != 0 { return false; }
    }
    if !store::private_dir(state) { return false; }
    let folder: u8[>..] = if selected.len > 0 { value::quoted(selected)[..] } else { str("null") };
    let record = str("{\"quickChats\":", folder[..], "}");
    if !store::write_private(config::join_path(state, "desktop-storage.json"), record[..]) { return false; }
    storage_status(state, out);
    return true;
}

fn storage_clear_diagnostics(state: const u8[:], out: u8[>..]&) -> bool {
    let logs = config::join_path(state, "logs");
    if stat_kind(logs, false) == 2 && !remove_dir_all(logs) { return false; }
    storage_status(state, out);
    return true;
}

fn append_saved_projects(list: json::Node?, workspace: const u8[:], has_workspace: bool&, extra: u8[>..]&) {
    guard list else { return; }
    if !value::is_array(list) { return; }
    json::each(list) { p =>
        let pp = value::text(p, "path");
        if pp.len > 0 {
            if pp == workspace { has_workspace = true; }
            if extra.len > 0 { extra.push(','); }
            let exists = stat_kind(pp, false) == 2;
            format(extra, "{\"path\":", value::quoted(pp)[..],
                ",\"name\":", value::quoted(path::base(pp))[..],
                ",\"exists\":", exists,
                ",\"pinned\":", value::flag(p, "pinned"),
                ",\"hidden\":", value::flag(p, "hidden"),
                ",\"added\":", value::flag(p, "added"),
                ",\"threadCount\":0,\"lastActivityAt\":null,\"rootThreadCount\":0,\"lastRootActivityAt\":null}");
        }
    }
}

fn append_existing_projects(list: json::Node?, resolved: const u8[:], found: bool&, first: bool&, next: u8[>..]&) {
    guard list else { return; }
    if !value::is_array(list) { return; }
    json::each(list) { p =>
        if value::text(p, "path") == resolved { found = true; }
        if !first { next.push(','); }
        first = false;
        next.append(value::encode(p)[..]);
    }
}

fn projects_list(workspace: const u8[:], state: const u8[:], out: u8[>..]&) {
    var raw: u8[>..] = [];
    var extra: u8[>..] = [];
    var has_workspace = false;
    if store::read_bounded(config::join_path(state, "desktop-projects.json"), 262144, raw) && raw.len > 1 {
        var nodes: json::Node[>..] = [];
        var buf: u8[>..] = [];
        let list, err = json::parse(raw, nodes, buf);
        if err.len == 0 {
            append_saved_projects(list, workspace, has_workspace, extra);
        }
    }
    out.append("{\"projects\":[");
    if !has_workspace {
        format(out, "{\"path\":", value::quoted(workspace)[..],
            ",\"name\":", value::quoted(path::base(workspace))[..],
            ",\"exists\":true,\"pinned\":false,\"hidden\":false,\"added\":false,\"threadCount\":0,\"lastActivityAt\":null,\"rootThreadCount\":0,\"lastRootActivityAt\":null}");
        if extra.len > 0 { out.push(','); }
    }
    out.append(extra[..]);
    out.append("]}");
}

fn projects_add(state: const u8[:], req_path: const u8[:], out: u8[>..]&) -> bool {
    var resolved: u8[>..] = [];
    if req_path.len == 0 || !realpath(req_path, resolved) || stat_kind(resolved, false) != 2 { return false; }
    var raw: u8[>..] = [];
    var next = str("[");
    var found = false;
    var first = true;
    if store::read_bounded(config::join_path(state, "desktop-projects.json"), 262144, raw) && raw.len > 1 {
        var nodes: json::Node[>..] = [];
        var buf: u8[>..] = [];
        let list, err = json::parse(raw, nodes, buf);
        if err.len == 0 {
            append_existing_projects(list, resolved[..], found, first, next);
        }
    }
    if !found {
        if !first { next.push(','); }
        format(next, "{\"path\":", value::quoted(resolved)[..], ",\"pinned\":false,\"hidden\":false,\"added\":true}");
    }
    next.push(']');
    if !store::private_dir(state) || !store::write_private(config::join_path(state, "desktop-projects.json"), next) { return false; }
    format(out, "{\"path\":", value::quoted(resolved)[..],
        ",\"name\":", value::quoted(path::base(resolved))[..],
        ",\"exists\":true,\"pinned\":false,\"hidden\":false,\"added\":true,\"threadCount\":0,\"lastActivityAt\":null,\"rootThreadCount\":0,\"lastRootActivityAt\":null}");
    return true;
}

fn projects_remove(state: const u8[:], req_path: const u8[:]) -> bool {
    var raw: u8[>..] = [];
    if !store::read_bounded(config::join_path(state, "desktop-projects.json"), 262144, raw) || raw.len <= 1 { return true; }
    var nodes: json::Node[>..] = [];
    var buf: u8[>..] = [];
    let list, err = json::parse(raw, nodes, buf);
    guard list else { return true; }
    if err.len != 0 || !value::is_array(list) { return true; }
    var next = str("[");
    var first = true;
    json::each(list) { p =>
        if value::text(p, "path") != req_path {
            if !first { next.push(','); }
            first = false;
            next.append(value::encode(p)[..]);
        }
    }
    next.push(']');
    return store::write_private(config::join_path(state, "desktop-projects.json"), next);
}

fn fs_list(requested: const u8[:], workspace: const u8[:], out: u8[>..]&) -> bool {
    let source = if requested.len > 0 { requested } else { workspace };
    var resolved: u8[>..] = [];
    if !realpath(source, resolved) || stat_kind(resolved, false) != 2 { return false; }
    var rows: dirscan::Entry[>..] = [];
    if !dirscan::read(resolved, rows) || rows.len > 10000 { return false; }
    sort(rows[..]) { a, b => (a.kind == 2 && b.kind != 2) || (a.kind == b.kind && compare(a.name[..], b.name[..]) < 0) }
    out.append("{\"path\":"); out.append(value::quoted(resolved)[..]);
    let parent = path::dir(resolved);
    if parent.len == 0 || parent[..] == resolved[..] { out.append(",\"parent\":null"); }
    else { out.append(",\"parent\":"); out.append(value::quoted(parent)[..]); }
    out.append(",\"entries\":[");
    var first = true;
    for row in rows {
        if !first { out.push(','); }
        first = false;
        let full = config::join_path(resolved, row.name);
        format(out, "{\"name\":", value::quoted(row.name)[..], ",\"path\":",
            value::quoted(full)[..], ",\"isDir\":", if row.kind == 2 { "true" } else { "false" }, "}");
    }
    out.append("]}");
    return true;
}

fn admitted_workspace_root(cwd_raw: const u8[:], workspace: const u8[:], state: const u8[:], root: u8[>..]&) -> bool {
    root.clear();
    var ws_canon: u8[>..] = [];
    if !realpath(workspace, ws_canon) || stat_kind(ws_canon, false) != 2 { return false; }
    if cwd_raw.len == 0 {
        root.append(ws_canon[..]);
        return true;
    }
    var cand: u8[>..] = [];
    if !realpath(cwd_raw, cand) || stat_kind(cand, false) != 2 { return false; }
    if within_root(ws_canon[..], cand[..]) {
        root.append(cand[..]);
        return true;
    }
    if state.len > 0 {
        var raw: u8[>..] = [];
        if store::read_bounded(config::join_path(state, "desktop-projects.json"), 262144, raw) && raw.len > 1 {
            var nodes: json::Node[>..] = [];
            var buf: u8[>..] = [];
            let list, err = json::parse(raw, nodes, buf);
            if err.len == 0 && list && value::is_array(list) {
                var allowed = false;
                json::each(list) { p =>
                    if !allowed {
                        let pp = value::text(p, "path");
                        var proj: u8[>..] = [];
                        if pp.len > 0 && realpath(pp, proj) && within_root(proj[..], cand[..]) {
                            allowed = true;
                        }
                    }
                }
                if allowed {
                    root.append(cand[..]);
                    return true;
                }
            }
        }
    }
    return false;
}

fn language_for(lower: const u8[:]) -> const u8[:] {
    if ends_with(lower, ".md") || ends_with(lower, ".markdown") { return "markdown"; }
    if ends_with(lower, ".ts") || ends_with(lower, ".tsx") { return "typescript"; }
    if ends_with(lower, ".js") || ends_with(lower, ".jsx") || ends_with(lower, ".mjs") { return "javascript"; }
    if ends_with(lower, ".py") { return "python"; }
    if ends_with(lower, ".rs") || ends_with(lower, ".k") { return "rust"; }
    if ends_with(lower, ".json") { return "json"; }
    if ends_with(lower, ".css") { return "css"; }
    if ends_with(lower, ".html") || ends_with(lower, ".htm") { return "html"; }
    if ends_with(lower, ".sh") || ends_with(lower, ".zsh") || ends_with(lower, ".bash") { return "bash"; }
    if ends_with(lower, ".yaml") || ends_with(lower, ".yml") { return "yaml"; }
    if ends_with(lower, ".toml") { return "toml"; }
    return "";
}

fn workspace_file(requested: const u8[:], cwd_raw: const u8[:], workspace: const u8[:], out: u8[>..]&, state: const u8[:] = "") -> bool {
    if requested.len == 0 || requested.len > 4096 || contains(requested, 0) { return false; }
    var root: u8[>..] = [];
    if !admitted_workspace_root(cwd_raw, workspace, state, root) { return false; }
    let candidate = if path::is_abs(requested) { str(requested) } else { config::join_path(root[..], requested) };
    var resolved: u8[>..] = [];
    if !realpath(candidate, resolved) || !within_root(root[..], resolved[..]) { return false; }
    if stat_kind(resolved, false) == 2 {
        out.append(str("{\"path\":", value::quoted(requested)[..], ",\"resolvedPath\":", value::quoted(resolved)[..],
            ",\"sizeBytes\":0,\"content\":{\"kind\":\"directory\"}}"));
        return true;
    }
    if stat_kind(resolved, false) != 1 { return false; }
    let sz = stat_size(resolved, false);
    var lower = str(resolved); to_lower(lower[..]);
    if ends_with(lower, ".docx") || ends_with(lower, ".xlsx") || ends_with(lower, ".pptx") {
        out.append(str("{\"path\":", value::quoted(requested)[..], ",\"resolvedPath\":", value::quoted(resolved)[..],
            ",\"sizeBytes\":", sz, ",\"content\":{\"kind\":\"office\"}}"));
        return true;
    }
    if ends_with(lower, ".pdf") {
        out.append(str("{\"path\":", value::quoted(requested)[..], ",\"resolvedPath\":", value::quoted(resolved)[..],
            ",\"sizeBytes\":", sz, ",\"content\":{\"kind\":\"pdf\"}}"));
        return true;
    }
    if sz > 262144 { return false; }
    var text: u8[>..] = [];
    if !store::read_bounded(resolved, 262144, text) || !unicode::valid_utf8(text) { return false; }
    let lang = language_for(lower[..]);
    let lang_json = if lang.len > 0 { value::quoted(lang) } else { str("null") };
    out.append(str("{\"path\":", value::quoted(requested)[..], ",\"resolvedPath\":", value::quoted(resolved)[..],
        ",\"sizeBytes\":", sz, ",\"content\":{\"kind\":\"text\",\"text\":",
        value::quoted(text)[..], ",\"language\":", lang_json[..], ",\"truncated\":false}}"));
    return true;
}

fn workspace_save(params: json::Node?, workspace: const u8[:], state: const u8[:] = "") -> bool {
    let requested = value::text(params, "path");
    let original = value::text(params, "original");
    let text = value::text(params, "text");
    let cwd_raw = value::text(params, "cwd");
    if requested.len == 0 || requested.len > 4096 || text.len > 262144 || !unicode::valid_utf8(text) { return false; }
    var workspace_root: u8[>..] = [];
    if !admitted_workspace_root(cwd_raw, workspace, state, workspace_root) { return false; }
    let candidate = if path::is_abs(requested) { str(requested) } else { config::join_path(workspace_root[..], requested) };
    var resolved: u8[>..] = [];
    if !realpath(candidate, resolved) || stat_kind(resolved, false) != 1 { return false; }
    if !within_root(workspace_root[..], resolved[..]) { return false; }
    var current: u8[>..] = [];
    if !store::read_bounded(resolved, 262144, current) || current[..] != original[..] { return false; }
    return store::write_private(resolved, text) && sync_file(resolved);
}

fn within_root(root: const u8[:], candidate: const u8[:]) -> bool {
    let slash_root = str(root, "/");
    let backslash_root = str(root, "\\");
    return desktop_policy::path_within_workspace(
        candidate == root,
        starts_with(candidate, slash_root[..]),
        starts_with(candidate, backslash_root[..])
    );
}

fn workspace_entry(params: json::Node?, workspace: const u8[:], state: const u8[:] = "") -> bool {
    let action = value::text(params, "action");
    let req_path = value::text(params, "path");
    let cwd_raw = value::text(params, "cwd");
    if req_path.len == 0 || req_path.len > 4096 || contains(req_path, 0) || find(req_path, "..") >= 0 { return false; }
    var root: u8[>..] = [];
    if !admitted_workspace_root(cwd_raw, workspace, state, root) { return false; }
    let target = if path::is_abs(req_path) { str(req_path) } else { config::join_path(root, req_path) };
    if action == "create" {
        let parent_dir = path::dir(target);
        var resolved_parent: u8[>..] = [];
        if parent_dir.len == 0 || !realpath(parent_dir, resolved_parent) || !within_root(root[..], resolved_parent[..]) { return false; }
        let clean_target = config::join_path(resolved_parent, path::base(target));
        if stat_kind(clean_target, false) != 0 { return false; }
        if value::flag(params, "directory") {
            return store::private_dir(clean_target);
        }
        return store::write_private(clean_target, "") && sync_file(clean_target);
    }
    if action == "trash" {
        var resolved: u8[>..] = [];
        if !realpath(target, resolved) || resolved[..] == root[..] || !within_root(root[..], resolved[..]) { return false; }
        if stat_kind(resolved, false) == 1 { return delete_file(resolved); }
        return false;
    }
    if action == "move" {
        let dest_req = value::text(params, "destination");
        if dest_req.len == 0 || dest_req.len > 4096 || contains(dest_req, 0) || find(dest_req, "..") >= 0 { return false; }
        var resolved_src: u8[>..] = [];
        if !realpath(target, resolved_src) || resolved_src[..] == root[..] || !within_root(root[..], resolved_src[..]) { return false; }
        let dest = if path::is_abs(dest_req) { str(dest_req) } else { config::join_path(root, dest_req) };
        let dest_parent = path::dir(dest);
        var resolved_dp: u8[>..] = [];
        if dest_parent.len == 0 || !realpath(dest_parent, resolved_dp) || !within_root(root[..], resolved_dp[..]) { return false; }
        let clean_dest = config::join_path(resolved_dp, path::base(dest));
        return rename_file(resolved_src, clean_dest);
    }
    return false;
}

fn fs_find(cwd_raw: const u8[:], query: const u8[:], workspace: const u8[:], out: u8[>..]&) -> bool {
    let base = if cwd_raw.len > 0 { cwd_raw } else { workspace };
    if query.len == 0 || query.len > 256 { return false; }
    var root: u8[>..] = [];
    if !realpath(base, root) || stat_kind(root, false) != 2 { return false; }
    var needle = str(query); to_lower(needle[..]);
    var paths: u8[>..] = [];
    var directories: u8[>..] = [];
    var queue: u8[>..] = [];
    queue.append(root[..]);
    queue.push(0);
    var cursor: i64 = 0;
    var visited: i64 = 0;
    var count: i64 = 0;
    var first_path = true;
    var first_directory = true;
    while cursor < queue.len && count < 100 && visited < 512 {
        var end = cursor;
        while end < queue.len && queue[end] != 0 { end++; }
        let directory = str(queue[cursor..end]);
        cursor = end + 1;
        visited++;
        var rows: dirscan::Entry[>..] = [];
        if !dirscan::read(directory[..], rows) { continue; }
        for row in rows {
            if count >= 100 { break; }
            if row.name == ".git" || row.name == "node_modules" || row.name == "target" || row.name == ".next" || row.name == "dist" { continue; }
            let full = config::join_path(directory[..], row.name);
            var relative: u8[>..] = [];
            if !path::relative(root, full, relative) { continue; }
            var lowered = str(relative[..]);
            to_lower(lowered[..]);
            if find(lowered[..], needle) >= 0 {
                if row.kind == 2 {
                    if !first_directory { directories.push(','); }
                    first_directory = false;
                    directories.append(value::quoted(relative)[..]);
                } else {
                    if !first_path { paths.push(','); }
                    first_path = false;
                    paths.append(value::quoted(relative)[..]);
                }
                count++;
            }
            if row.kind == 2 && queue.len < 262144 {
                queue.append(full[..]);
                queue.push(0);
            }
        }
    }
    format(out, "{\"paths\":[", paths[..], "],\"directories\":[", directories[..], "]}");
    return true;
}

fn normalize_git_status(code: const u8[:]) -> const u8[:] {
    if code == "??" { return "untracked"; }
    if contains(code, 'R') || contains(code, 'C') { return "renamed"; }
    if contains(code, 'D') { return "deleted"; }
    if contains(code, 'A') { return "added"; }
    return "modified";
}

fn git_status(cwd_raw: const u8[:], workspace: const u8[:], out: u8[>..]&) {
    let base = if cwd_raw.len > 0 { cwd_raw } else { workspace };
    var stdout: u8[>..] = [];
    var stderr: u8[>..] = [];
    let code = process::run("git\0--no-pager\0-c\0core.hooksPath=/dev/null\0-c\0core.fsmonitor=false\0-c\0protocol.allow=never\0-c\0submodule.recurse=false\0status\0--porcelain=v1\0-b\0\0", base, " ", 5000, 262144, sync::cancel_token_none(), stdout, stderr);
    if code != 0 {
        out.append("{\"isRepo\":false,\"root\":null,\"branch\":null,\"dirty\":false,\"files\":[]}");
        return;
    }
    var branch: u8[>..] = [];
    var files_json: u8[>..] = [];
    var first = true;
    var dirty = false;
    for line in split(stdout, '\n') {
        if line.len < 3 { continue; }
        if starts_with(line, "## ") {
            let b = trim(line[3..]);
            let dots = find(b, "...");
            let trimmed = if dots >= 0 { b[..dots] } else { b };
            let head, _, _ = split_once(trimmed, ' ');
            branch.clear(); branch.append(head);
            continue;
        }
        let raw_code = trim(line[..2]);
        let file = trim(line[3..]);
        if file.len == 0 { continue; }
        dirty = true;
        if !first { files_json.push(','); }
        first = false;
        let norm = normalize_git_status(raw_code);
        format(files_json, "{\"path\":", value::quoted(file)[..], ",\"status\":", value::quoted(norm)[..], ",\"additions\":null,\"deletions\":null}");
    }
    var root_canon: u8[>..] = [];
    let root_val = if realpath(base, root_canon) { root_canon[..] } else { base };
    out.append("{\"isRepo\":true,\"root\":");
    out.append(value::quoted(root_val)[..]);
    out.append(",\"branch\":");
    if branch.len > 0 { out.append(value::quoted(branch)[..]); } else { out.append("null"); }
    format(out, ",\"dirty\":", dirty, ",\"files\":[", files_json[..], "]}");
}

fn git_diff(cwd_raw: const u8[:], rel: const u8[:], workspace: const u8[:], out: u8[>..]&) {
    if contains(rel, 0) {
        format(out, "{\"path\":", value::quoted(rel)[..], ",\"unified\":\"\",\"oldText\":null,\"newText\":null,\"binary\":false,\"truncated\":false}");
        return;
    }
    let base = if cwd_raw.len > 0 { cwd_raw } else { workspace };
    var argv = str("git\0--no-pager\0-c\0core.hooksPath=/dev/null\0-c\0core.fsmonitor=false\0-c\0protocol.allow=never\0-c\0submodule.recurse=false\0diff\0--no-ext-diff\0--no-textconv\0HEAD\0--\0", rel, "\0\0");
    var stdout: u8[>..] = [];
    var stderr: u8[>..] = [];
    let code = process::run(argv[..], base, " ", 5000, 524288, sync::cancel_token_none(), stdout, stderr);
    if code != 0 || stdout.len == 0 {
        stdout.clear(); stderr.clear();
        var fallback = str("git\0--no-pager\0-c\0core.hooksPath=/dev/null\0-c\0core.fsmonitor=false\0-c\0protocol.allow=never\0-c\0submodule.recurse=false\0diff\0--no-ext-diff\0--no-textconv\0--\0", rel, "\0\0");
        process::run(fallback[..], base, " ", 5000, 524288, sync::cancel_token_none(), stdout, stderr);
    }
    format(out, "{\"path\":", value::quoted(rel)[..], ",\"unified\":", value::quoted(stdout[..])[..],
        ",\"oldText\":null,\"newText\":null,\"binary\":false,\"truncated\":false}");
}

fn git_worktrees(cwd_raw: const u8[:], workspace: const u8[:], out: u8[>..]&) {
    let base = if cwd_raw.len > 0 { cwd_raw } else { workspace };
    var stdout: u8[>..] = [];
    var stderr: u8[>..] = [];
    let code = process::run("git\0--no-pager\0-c\0core.hooksPath=/dev/null\0-c\0core.fsmonitor=false\0-c\0protocol.allow=never\0-c\0submodule.recurse=false\0worktree\0list\0--porcelain\0\0", base, " ", 5000, 131072, sync::cancel_token_none(), stdout, stderr);
    if code != 0 {
        out.append("{\"isRepo\":false,\"mainRoot\":null,\"worktrees\":[]}");
        return;
    }
    var main_root: u8[>..] = [];
    var entries: u8[>..] = [];
    var cur_path: u8[>..] = [];
    var cur_branch: u8[>..] = [];
    var first = true;
    for line in split(stdout, '\n') {
        let t = trim(line);
        if starts_with(t, "worktree ") {
            if cur_path.len > 0 {
                if !first { entries.push(','); }
                first = false;
                let bjson: u8[>..] = if cur_branch.len > 0 { value::quoted(cur_branch)[..] } else { str("null") };
                format(entries, "{\"path\":", value::quoted(cur_path)[..], ",\"branch\":", bjson[..], "}");
                cur_path.clear(); cur_branch.clear();
            }
            cur_path.append(t[9..]);
            if main_root.len == 0 { main_root.append(t[9..]); }
        } else if starts_with(t, "branch refs/heads/") {
            cur_branch.clear(); cur_branch.append(t[18..]);
        }
    }
    if cur_path.len > 0 {
        if !first { entries.push(','); }
        let bjson: u8[>..] = if cur_branch.len > 0 { value::quoted(cur_branch)[..] } else { str("null") };
        format(entries, "{\"path\":", value::quoted(cur_path)[..], ",\"branch\":", bjson[..], "}");
    }
    let root_json: u8[>..] = if main_root.len > 0 { value::quoted(main_root)[..] } else { str("null") };
    format(out, "{\"isRepo\":true,\"mainRoot\":", root_json[..], ",\"worktrees\":[", entries[..], "]}");
}

fn catalog_config(argv: u8[>..]&, product: const u8[:]) {
    var file: u8[>..] = [];
    if !env("ASTER_CONFIG", file) && product == "ToWork" { env("TOWORK_ACL", file); }
    if file.len == 0 {
        let home = config::home();
        if home.len > 0 { file = config::join_path(home, ".aster/config.acl"); }
    }
    if file.len > 0 { argv.append("--config\0"); argv.append(file[..]); argv.push(0); }
    argv.push(0);
}

fn provider_file_action(params: json::Node?, cwd: const u8[:], product: const u8[:], out: u8[>..]&) -> bool {
    var binary: u8[>..] = [];
    if !desktopacp::find_acp_binary(binary) { return false; }
    let encoded = value::encode(params);
    var argv = str(binary[..], "\0--desktop-catalog\0--provider-file\0", encoded[..], "\0");
    catalog_config(argv, product);
    var stdout: u8[>..] = [];
    var stderr: u8[>..] = [];
    let code = process::run(argv[..], cwd, " ", 10000, 1048576, sync::cancel_token_none(), stdout, stderr);
    if code != 0 || stdout.len == 0 { return false; }
    out.append(trim(stdout));
    return true;
}

fn providers_native(cwd: const u8[:], product: const u8[:], out: u8[>..]&) -> bool {
    var binary: u8[>..] = [];
    if !desktopacp::find_acp_binary(binary) { out.append("[]"); return true; }
    var argv = str(binary[..], "\0--desktop-catalog\0--list-provider-settings\0");
    catalog_config(argv, product);
    var stdout: u8[>..] = [];
    var stderr: u8[>..] = [];
    let code = process::run(argv[..], cwd, " ", 10000, 1048576, sync::cancel_token_none(), stdout, stderr);
    if code != 0 || stdout.len == 0 { out.append("[]"); return true; }
    out.push('[');
    for line in split(stdout, '\n') {
        let entry = trim(line);
        if entry.len == 0 { continue; }
        if out.len > 1 { out.push(','); }
        out.append(entry);
    }
    out.push(']');
    return true;
}

fn host_windows() -> bool {
    var platform: u8[>..] = [];
    return host_os(platform) && platform[..] == "windows";
}

fn launch_open(argv: const u8[:], cwd: const u8[:]) -> bool {
    var stdout: u8[>..] = [];
    var stderr: u8[>..] = [];
    return process::run(argv, cwd, " ", 8000, 65536, sync::cancel_token_none(), stdout, stderr) == 0;
}

fn executable_name(file: const u8[:]) -> bool {
    var lower = str(file);
    to_lower(lower[..]);
    return ends_with(lower, ".exe") || ends_with(lower, ".bat") || ends_with(lower, ".cmd") ||
        ends_with(lower, ".com") || ends_with(lower, ".msi") || ends_with(lower, ".ps1") ||
        ends_with(lower, ".vbs") || ends_with(lower, ".js") || ends_with(lower, ".lnk") ||
        ends_with(lower, ".scr") || ends_with(lower, ".app") || ends_with(lower, ".command") ||
        ends_with(lower, ".sh") || ends_with(lower, ".desktop") || ends_with(lower, ".run");
}

fn resolve_open_target(params: json::Node?, workspace: const u8[:], cwd_out: u8[>..]&, path_out: u8[>..]&) -> bool {
    cwd_out.clear(); path_out.clear();
    let raw_cwd = value::text(params, "cwd");
    let raw_path = value::text(params, "path");
    if raw_cwd.len == 0 && raw_path.len == 0 { return false; }
    if raw_cwd.len > 0 {
        var resolved_cwd: u8[>..] = [];
        if contains(raw_cwd, 0) || !realpath(raw_cwd, resolved_cwd) || stat_kind(resolved_cwd, false) != 2 { return false; }
        cwd_out.append(resolved_cwd[..]);
    }
    if raw_path.len == 0 { return cwd_out.len > 0; }
    if contains(raw_path, 0) || raw_path.len > 4096 { return false; }
    var candidate: u8[>..] = [];
    if path::is_abs(raw_path) { candidate.append(raw_path); }
    else if cwd_out.len > 0 { candidate.append(config::join_path(cwd_out[..], raw_path)); }
    else { return false; }
    var resolved: u8[>..] = [];
    if !realpath(candidate, resolved) { return false; }
    if cwd_out.len > 0 && !within_root(cwd_out[..], resolved[..]) { return false; }
    if cwd_out.len == 0 {
        if stat_kind(resolved, false) == 2 { cwd_out.append(resolved[..]); }
        else { cwd_out.append(path::dir(resolved)); }
    }
    path_out.append(resolved[..]);
    return cwd_out.len > 0;
}

fn preferred_editor(state: const u8[:], out: u8[>..]&) {
    out.clear();
    var raw: u8[>..] = [];
    if store::read_bounded(config::join_path(state, "desktop-prefs.json"), 1048576, raw) && raw.len > 1 {
        var nodes: json::Node[>..] = [];
        var buf: u8[>..] = [];
        let parsed, err = json::parse(raw, nodes, buf);
        if err.len == 0 {
            let local = json::member(parsed, "local");
            let editor = value::text(if local { local } else { parsed }, "externalEditor");
            if editor.len > 0 { out.append(editor); return; }
        }
    }
    out.append("auto");
}

fn workspace_open_external(params: json::Node?, workspace: const u8[:], state: const u8[:]) -> bool {
    let target = value::text(params, "target");
    if target != "folder" && target != "terminal" && target != "editor" { return false; }
    var cwd: u8[>..] = [];
    var resolved: u8[>..] = [];
    if !resolve_open_target(params, workspace, cwd, resolved) { return false; }
    let windows = host_windows();
    var platform: u8[>..] = [];
    host_os(platform);
    if target == "folder" {
        if resolved.len > 0 && stat_kind(resolved, false) == 1 {
            if windows { return launch_open(str("explorer.exe\0/select,", resolved[..], "\0\0"), cwd[..]); }
            if platform[..] == "darwin" { return launch_open(str("open\0-R\0", resolved[..], "\0\0"), cwd[..]); }
            return launch_open(str("xdg-open\0", path::dir(resolved), "\0\0"), cwd[..]);
        }
        let folder = if resolved.len > 0 && stat_kind(resolved, false) == 2 { resolved[..] } else { cwd[..] };
        if windows { return launch_open(str("explorer.exe\0", folder, "\0\0"), cwd[..]); }
        if platform[..] == "darwin" { return launch_open(str("open\0", folder, "\0\0"), cwd[..]); }
        return launch_open(str("xdg-open\0", folder, "\0\0"), cwd[..]);
    }
    if target == "terminal" {
        if windows {
            if launch_open(str("wt.exe\0-d\0", cwd[..], "\0\0"), cwd[..]) { return true; }
            return launch_open(str("powershell.exe\0\0"), cwd[..]);
        }
        if platform[..] == "darwin" { return launch_open(str("open\0-a\0Terminal\0", cwd[..], "\0\0"), cwd[..]); }
        if launch_open(str("x-terminal-emulator\0\0"), cwd[..]) { return true; }
        if launch_open(str("gnome-terminal\0--working-directory\0", cwd[..], "\0\0"), cwd[..]) { return true; }
        return launch_open(str("xterm\0\0"), cwd[..]);
    }
    var editor_pref: u8[>..] = [];
    preferred_editor(state, editor_pref);
    let open_path = if resolved.len > 0 { resolved[..] } else { cwd[..] };
    let names: u8[>..] = if editor_pref[..] == "cursor" { str("cursor") }
        else if editor_pref[..] == "code" { str("code") }
        else if editor_pref[..] == "zed" { str("zed") }
        else if editor_pref[..] == "system" { str("") }
        else { str("cursor code zed") };
    for name in split(names[..], ' ') {
        if name.len == 0 { continue; }
        var program: u8[>..] = [];
        if !desktopharness::find_on_path(name, program) { continue; }
        var argv: u8[>..] = [];
        argv.append(program[..]); argv.push(0);
        if stat_kind(open_path, false) == 1 && name != "zed" {
            argv.append("-g\0");
            let line = value::number(params, "line", 0);
            if line > 0 { argv.append(str(open_path, ":", line, "\0")); }
            else { argv.append(open_path); argv.push(0); }
        } else {
            argv.append(open_path); argv.push(0);
        }
        argv.push(0);
        if launch_open(argv[..], cwd[..]) { return true; }
    }
    if stat_kind(open_path, false) == 2 { return false; }
    if executable_name(open_path) { return false; }
    if windows { return launch_open(str("explorer.exe\0", open_path, "\0\0"), cwd[..]); }
    if platform[..] == "darwin" { return launch_open(str("open\0", open_path, "\0\0"), cwd[..]); }
    return launch_open(str("xdg-open\0", open_path, "\0\0"), cwd[..]);
}
