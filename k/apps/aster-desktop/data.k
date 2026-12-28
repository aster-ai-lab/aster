namespace desktopdata;

import std;
import json;
import time;
import aster_core.session_catalog;
import aster_core.store;
import aster_core.config;
import aster_core.process;
import aster_core.stdio_rpc;
import aster_core.value;
import sync;
import uuid;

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

fn thread_title(dir: const u8[:], out: u8[>..]&) {
    var data: u8[>..] = [];
    if !store::read_bounded(config::join_path(dir, "automatic-title.json"), 4096, data) { return; }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let title, issue = json::parse(data, nodes, decoded);
    if issue.len == 0 { let value, ok = json::as_string(title); if ok { out.append(trim(value)); } }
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
        var dir: u8[>..] = [];
        var archived = false;
        var pinned = false;
        if store::locate(state, cwd, native, dir) { thread_flags(dir, archived, pinned); }
        format(out, "{\"id\":", value::quoted(str("aster:", native))[..],
            ",\"agentId\":\"aster\",\"nativeId\":", value::quoted(native)[..],
            ",\"title\":", value::quoted(value::text(item, "summary"))[..],
            ",\"preview\":", value::quoted(value::text(item, "firstPrompt"))[..],
            ",\"cwd\":", value::quoted(cwd)[..], ",\"createdAt\":null,\"updatedAt\":", updated,
            ",\"source\":\"aster\",\"origin\":null,\"status\":\"idle\",\"live\":false,\"resumable\":true,",
            "\"parent\":null,\"childCount\":0,\"model\":null,\"archived\":", archived, ",\"pinned\":", pinned, ",\"internal\":false,\"unseenFailureId\":null,");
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

fn thread_find(native: const u8[:], cwd: const u8[:], state: const u8[:], payload: const u8[:], out: u8[>..]&) -> bool {
    var dir: u8[>..] = [];
    if !store::locate(state, cwd, native, dir) || dir.len == 0 { out.append("{\"matches\":[]}"); return true; }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let request, issue = json::parse(payload, nodes, decoded);
    if issue.len != 0 { return false; }
    let params = json::member(request, "params");
    guard params else { return false; }
    let query_node = json::member(params, "query");
    guard query_node else { return false; }
    let query, valid_query = json::as_string(query_node);
    if !valid_query || query.len == 0 || query.len > 4096 { out.append("{\"matches\":[]}"); return true; }
    var needle = str(query); to_lower(needle[..]);
    var raw: u8[>..] = [];
    if !store::read_bounded(config::join_path(dir, str(native, ".jsonl")), store::MAX_HISTORY, raw) { return false; }
    out.append("{\"matches\":[");
    var first = true;
    for line in split(raw, '\n') {
        if line.len == 0 { continue; }
        var fact_nodes: json::Node[>..] = [];
        var fact_decoded: u8[>..] = [];
        let fact, fact_issue = json::parse(line, fact_nodes, fact_decoded);
        if fact_issue.len != 0 { return false; }
        let kind = value::text(fact, "type");
        if kind != "user.message" && kind != "model.turn" { continue; }
        let text = value::text(json::member(fact, "payload"), "text");
        var lowered = str(text); to_lower(lowered[..]);
        var count: i64 = 0;
        var at = 0;
        while at < lowered.len {
            let found = find(lowered[at..], needle[..]);
            if found < 0 { break; }
            count++; at += found + needle.len;
        }
        if count == 0 { continue; }
        if !first { out.push(','); }
        first = false;
        format(out, "{\"itemId\":", value::quoted(value::text(fact, "key"))[..],
            ",\"ordinal\":", value::number(fact, "seq"), ",\"count\":", count, "}");
    }
    out.append("]}");
    return true;
}

fn thread_raw(native: const u8[:], cwd: const u8[:], state: const u8[:], out: u8[>..]&) -> bool {
    var dir: u8[>..] = [];
    if !store::locate(state, cwd, native, dir) || dir.len == 0 { out.append("{\"entries\":[]}"); return true; }
    var raw: u8[>..] = [];
    if !store::read_bounded(config::join_path(dir, str(native, ".jsonl")), store::MAX_HISTORY, raw) { return false; }
    out.append("{\"entries\":[");
    var first = true;
    for line in split(raw, '\n') {
        if line.len == 0 { continue; }
        var fact_nodes: json::Node[>..] = [];
        var fact_decoded: u8[>..] = [];
        let fact, issue = json::parse(line, fact_nodes, fact_decoded);
        if issue.len != 0 { return false; }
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
    if !store::locate(state, cwd, native, dir) || dir.len == 0 { return true; }
    return remove_dir_all(dir);
}

fn thread_update(native: const u8[:], cwd: const u8[:], state: const u8[:], payload: const u8[:], out: u8[>..]&) -> bool {
    var dir: u8[>..] = [];
    if !store::locate(state, cwd, native, dir) || dir.len == 0 { return false; }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let request, issue = json::parse(payload, nodes, decoded);
    if issue.len != 0 { return false; }
    let params = json::member(request, "params");
    guard params else { return false; }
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
        ",\"status\":\"idle\",\"live\":false,\"resumable\":true,\"archived\":", archived, ",\"pinned\":", pinned, "}}" );
    return true;
}

fn content_text(payload: const u8[:], out: u8[>..]&) -> bool {
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root, issue = json::parse(payload, nodes, decoded);
    if issue.len != 0 { return false; }
    let params = json::member(root, "params");
    let content = json::member(params, "content");
    guard content else { return false; }
    if !value::is_array(content) { return false; }
    json::each(content) { part =>
        if value::text(part, "type") == "text" { out.append(value::text(part, "text")); }
    }
    return out.len > 0 && out.len <= 1048576;
}

fn thread_start(payload: const u8[:], cwd: const u8[:], state: const u8[:], out: u8[>..]&, used_read: bool&) -> bool {
    var text: u8[>..] = [];
    if !content_text(payload, text) { return false; }
    var id: u8[>..] = [];
    uuid::format(uuid::v4(), id);
    let key = str("m-1");
    let facts = str("{\"seq\":1,\"type\":\"user.message\",\"key\":", value::quoted(key)[..],
        ",\"cause\":null,\"payload\":{\"kind\":\"text\",\"text\":", value::quoted(text)[..], "}}\n");
    let history = str("{\"role\":\"user\",\"content\":", value::quoted(text)[..], "}");
    var dir: u8[>..] = [];
    if !store::create(state, cwd, id, "k", dir, "interactive", facts, history) { return false; }
    var answer: u8[>..] = [];
    if acp_answer(cwd, id, text, answer, true, used_read) && answer.len > 0 {
        var model_dir: u8[>..] = [];
        if !store::locate(state, cwd, id, model_dir) { return false; }
        let model_file = config::join_path(model_dir, str(id, ".jsonl"));
        let model_fact = str("{\"seq\":2,\"type\":\"model.turn\",\"key\":\"model-2\",\"cause\":null,\"payload\":{\"kind\":\"text\",\"text\":", value::quoted(answer)[..], "}}\n");
        if !append_file(model_file, model_fact) || !sync_file(model_file) { return false; }
    }
    let thread_id = str("aster:", id[..]);
    var items: u8[>..] = [];
    if !thread_items(id, cwd, state, items) { return false; }
    var summary: u8[>..] = [];
    format(summary, "{\"id\":", value::quoted(thread_id)[..], ",\"agentId\":\"aster\",\"nativeId\":", value::quoted(id)[..],
        ",\"title\":\"\",\"preview\":", value::quoted(text)[..], ",\"cwd\":", value::quoted(cwd)[..],
        ",\"createdAt\":null,\"updatedAt\":0,\"source\":\"aster\",\"origin\":null,\"status\":\"idle\",\"live\":false,\"resumable\":true,",
        "\"parent\":null,\"childCount\":0,\"model\":null,\"archived\":false,\"pinned\":false,\"internal\":false,\"unseenFailureId\":null}");
    format(out, "{\"thread\":", summary[..], ",\"items\":", items[..], "}");
    return true;
}

fn thread_send(native: const u8[:], payload: const u8[:], cwd: const u8[:], state: const u8[:]) -> bool {
    var text: u8[>..] = [];
    if !content_text(payload, text) { return false; }
    var dir: u8[>..] = [];
    if !store::locate(state, cwd, native, dir) || dir.len == 0 { return false; }
    var raw: u8[>..] = [];
    let file = config::join_path(dir, str(native, ".jsonl"));
    if !store::read_bounded(file, store::MAX_HISTORY - 4096, raw) { return false; }
    var count: i64 = 0;
    for line in split(raw, '\n') { if line.len > 0 { count++; } }
    let seq = count + 1;
    let key = str("m-", seq);
    let fact = str("{\"seq\":", seq, ",\"type\":\"user.message\",\"key\":", value::quoted(key)[..],
        ",\"cause\":null,\"payload\":{\"kind\":\"text\",\"text\":", value::quoted(text)[..], "}}\n");
    if !append_file(file, fact) || !sync_file(file) { return false; }
    var answer: u8[>..] = [];
    var session = str(native);
    var used_read = false;
    if acp_answer(cwd, session, text, answer, false, used_read) && answer.len > 0 {
        var model_dir: u8[>..] = [];
        if !store::locate(state, cwd, native, model_dir) { return false; }
        let model_file = config::join_path(model_dir, str(native, ".jsonl"));
        let model_key = str("model-", seq + 1);
        let model_fact = str("{\"seq\":", seq + 1, ",\"type\":\"model.turn\",\"key\":", value::quoted(model_key)[..],
            ",\"cause\":null,\"payload\":{\"kind\":\"text\",\"text\":", value::quoted(answer)[..], "}}\n");
        if !append_file(model_file, model_fact) || !sync_file(model_file) { return false; }
    }
    return true;
}

fn acp_answer(cwd: const u8[:], session: u8[>..]&, text: const u8[:], answer: u8[>..]&, new_session: bool, used_read: bool&) -> bool {
    var binary: u8[>..] = [];
    if !env("ASTER_ACP_AGENT_BIN", binary) || stat_kind(binary, true) != 1 {
        binary.clear();
        var home: u8[>..] = [];
        if env("ASTER_HOME", home) {
            let candidate = config::join_path(home, "../../bin/aster-acp");
            if stat_kind(candidate, true) == 1 { binary.append(candidate[..]); }
        }
        if binary.len == 0 { return false; }
    }
    let argv = str(binary[..], "\0--cwd\0", cwd, "\0--always-approve\0\0");
    var environment: u8[>..] = [];
    for key in ["ASTER_CONFIG", "ASTER_HOME", "ASTER_STATE_HOME", "ASTER_DEFAULT_MODEL", "ASTER_PERMISSION_ASK_TIMEOUT_SECS",
        "ASTER_DISABLE_GROK_ACCOUNT", "ASTER_DISABLE_CURSOR_ACCOUNT", "ASTER_DISABLE_CODEX_ACCOUNT", "ASTER_DISABLE_QUARK_ACCOUNT"] {
        var value: u8[>..] = [];
        if env(key, value) && !contains(value[..], 0) { format(environment, key, "=", value[..], "\0"); }
    }
    let init = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":1,\"clientCapabilities\":{}}}";
    var peer = rpc::Peer { .. };
    if !rpc::open(peer, argv, cwd, sync::cancel_token_none(), 3600000, false, environment[..]) { return false; }
    defer rpc::close(peer);
    var response: u8[>..] = [];
    if !rpc::send(peer, init) || !rpc::reply(peer, 1, response) { return false; }
    response.clear();
    if new_session {
        let create = str("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/new\",\"params\":{\"cwd\":", value::quoted(cwd)[..], ",\"mcpServers\":[]}}");
        if !rpc::send(peer, create[..]) || !rpc::reply(peer, 2, response) { return false; }
        var nodes: json::Node[>..] = [];
        var decoded: u8[>..] = [];
        let result, issue = json::parse(response, nodes, decoded);
        if issue.len != 0 { return false; }
        session.clear();
        session.append(value::text(result, "sessionId"));
        if session.len == 0 { return false; }
    } else {
        let load = str("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/load\",\"params\":{\"cwd\":", value::quoted(cwd)[..],
            ",\"sessionId\":", value::quoted(session)[..], ",\"mcpServers\":[],\"_meta\":{\"noReplay\":true}}}");
        if !rpc::send(peer, load[..]) || !rpc::reply(peer, 2, response) { return false; }
    }
    let prompt = str("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"session/prompt\",\"params\":{\"sessionId\":",
        value::quoted(session)[..], ",\"prompt\":[{\"type\":\"text\",\"text\":", value::quoted(text)[..], "}]}}");
    if !rpc::send(peer, prompt[..]) { return false; }
    for _ in 0..8192 {
        var line: u8[>..] = [];
        if !rpc::receive(peer, line) { return false; }
        var nodes: json::Node[>..] = [];
        var decoded: u8[>..] = [];
        let packet, issue = json::parse(line, nodes, decoded);
        if issue.len != 0 { return false; }
        let method = value::text(packet, "method");
        if method.len > 0 {
            if json::member(packet, "id") { return false; }
            if method == "session/update" {
                let update = json::member(json::member(packet, "params"), "update");
                if value::text(update, "sessionUpdate") == "tool_call" &&
                    (value::text(update, "kind") == "read" || value::text(update, "title") == "read") { used_read = true; }
                if value::text(update, "sessionUpdate") == "agent_message_chunk" {
                    answer.append(value::text(json::member(update, "content"), "text"));
                    if answer.len > 67108864 { return false; }
                }
            }
            continue;
        }
        if value::number(packet, "id", -1) != 3 { return false; }
        return !json::member(packet, "error") && answer.len > 0;
    }
    return false;
}
