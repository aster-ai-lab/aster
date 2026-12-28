namespace desktopdata;

import std;
import json;
import time;
import aster_core.session_catalog;
import aster_core.store;
import aster_core.config;
import aster_core.value;

fn epoch_ms(item: json::Node?, key: const u8[:]) -> i64 {
    let raw = value::text(item, key);
    var seconds = 0;
    if raw.len == 0 || !time::parse_rfc3339(raw, seconds) { return 0; }
    return seconds * 1000;
}

fn list_threads(cwd: const u8[:], state: const u8[:], out: u8[>..]&) -> bool {
    var query = inventory::Query { shell: false, limit: 100, .. };
    var sessions: u8[>..] = [];
    if !inventory::list(state, cwd, query, sessions) { return false; }
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let root, err = json::parse(sessions, nodes, strings);
    if err.len > 0 { return false; }
    let entries = json::member(root, "sessions");
    guard entries else { return false; }
    if !value::is_array(entries) { return false; }
    out.append("{\"threads\":[");
    var first = true;
    json::each(entries) { item =>
        if !first { out.push(','); }
        first = false;
        let native = value::text(item, "id");
        let updated = epoch_ms(item, "updatedAt");
        format(out, "{\"id\":", value::quoted(str("aster:", native))[..],
            ",\"agentId\":\"aster\",\"nativeId\":", value::quoted(native)[..],
            ",\"title\":", value::quoted(value::text(item, "summary"))[..],
            ",\"preview\":", value::quoted(value::text(item, "firstPrompt"))[..],
            ",\"cwd\":", value::quoted(cwd)[..], ",\"createdAt\":null,\"updatedAt\":", updated,
            ",\"source\":\"aster\",\"origin\":null,\"status\":\"idle\",\"live\":false,\"resumable\":true,",
            "\"parent\":null,\"childCount\":0,\"model\":null,\"archived\":false,\"pinned\":false,\"internal\":false,\"unseenFailureId\":null,");
        let prompt = value::text(item, "firstPrompt");
        format(out, "\"firstPrompt\":", value::quoted(prompt)[..],
            ",\"numMessages\":", value::number(item, "numMessages"), "}");
    }
    out.append("],\"nextCursor\":null}");
    return true;
}

fn thread_items(native: const u8[:], cwd: const u8[:], state: const u8[:], out: u8[>..]&) -> bool {
    var dir: u8[>..] = [];
    if !store::locate(state, cwd, native, dir) { out.append("{\"items\":[],\"hasMore\":false}"); return true; }
    if dir.len == 0 { out.append("{\"items\":[],\"hasMore\":false}"); return true; }
    var raw: u8[>..] = [];
    let file = config::join_path(dir, str(native, ".jsonl"));
    if !store::read_bounded(file, store::MAX_HISTORY, raw) { return false; }
    out.append("{\"items\":[");
    var first = true;
    for line in split(raw, '\n') {
        if line.len == 0 { continue; }
        var nodes: json::Node[>..] = [];
        var decoded: u8[>..] = [];
        let fact, issue = json::parse(line, nodes, decoded);
        if issue.len != 0 { return false; }
        let kind = value::text(fact, "type");
        let payload = json::member(fact, "payload");
        let seq = value::number(fact, "seq", -1);
        let key = value::text(fact, "key");
        if seq < 1 || key.len == 0 || !payload { return false; }
        let text = value::text(payload, "text");
        if (kind != "user.message" && kind != "model.turn") || value::text(payload, "kind") != "text" { continue; }
        if !first { out.push(','); }
        first = false;
        if kind == "user.message" {
            format(out, "{\"id\":", value::quoted(key)[..], ",\"ordinal\":", seq,
                ",\"ts\":null,\"turnId\":", value::quoted(key)[..],
                ",\"type\":\"user_message\",\"content\":[{\"type\":\"text\",\"text\":",
                value::quoted(text)[..], "}]}");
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
    if !store::locate(state, cwd, native, dir) || dir.len == 0 { out.append("{\"turns\":[]}"); return true; }
    var raw: u8[>..] = [];
    if !store::read_bounded(config::join_path(dir, str(native, ".jsonl")), store::MAX_HISTORY, raw) { return false; }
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
        if issue.len != 0 { return false; }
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
                    ",\"prompt\":", value::quoted(prompt)[..], ",\"reply\":",
                    reply_json[..], "}");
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
        format(out, "{\"itemId\":", value::quoted(prompt_id)[..], ",\"ordinal\":", prompt_ordinal, ",\"prompt\":", value::quoted(prompt)[..],
            ",\"reply\":", reply_json[..], "}");
    }
    out.append("]}");
    return true;
}
