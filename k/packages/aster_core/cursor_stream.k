namespace model;
import std;
import time;
import json;
import sync;
import http.client;
import aster_http;
import aster_browser;
import .turn;
import .stream;
import .cursor;
import .cursor_rpc;
import .policy;
import .store;
import .value;
import .retry;

// Only the entire reply can be a structured document. Quoted commands,
// examples and other prose cannot be interpreted as an invocation.
fn cursor_document(reply: Completion&, tools: json::Node?) -> bool {
    let full = trim(reply.text[..]);
    if full.len == 0 { return reply.calls.len > 0; }
    var inner: const u8[:] = full;
    if starts_with(full, "```") && ends_with(full, "```") && full.len > 6 {
        let line, body, ok = split_once(full[..full.len - 3], '\n');
        if ok && (trim(line) == "```" || trim(line) == "```json") { inner = trim(body); }
    }
    if !starts_with(inner, "{") || !ends_with(inner, "}") { return true; }
    var nodes: json::Node[>..] = [];
    var bytes: u8[>..] = [];
    let data, err = json::parse(inner, nodes, bytes);
    let calls = json::member(data, "tool_calls");
    guard calls else { return true; }
    if err.len != 0 || !value::fields(data, " text tool_calls ") || !value::is_array(calls) || reply.calls.len > 0 { return false; }
    let text, ok = json::as_string(json::member(data, "text"));
    if !ok { return false; }
    json::each(calls) { call =>
        let name = value::text(call, "name");
        let input = json::member(call, "arguments");
        if !value::fields(call, " name arguments ") || !cursor_allowed(tools, name) || !value::is_object(input) ||
            reply.calls.len >= 64 || !fragment(reply, reply.calls.len, store::unique(), name, value::encode(input), "") { return false; }
    }
    var visible: u8[>..] = [];
    visible.append(text);
    reply.text.clear();
    reply.text.append(visible[..]);
    return reply.calls.len > 0 || trim(reply.text[..]).len > 0;
}

fn cursor_finish(state: const CursorSession&, reply: Completion&, tools: json::Node?, owner: i64, cancelled: bool) -> bool {
    if !policy::native_batch(state.done, state.pending, state.expected, reply.calls.len, state.catalog_calls, cancelled) ||
        !cursor_document(reply, tools) { return false; }
    reply.terminal = true;
    if !complete(reply) { reply.terminal = false; return false; }
    if owner >= 0 {
        if reply.thought.len > 0 { agent::post(agent::Event { kind: agent::THOUGHT, owner: owner, data: reply.thought[..], .. }); }
        if reply.text.len > 0 { agent::post(agent::Event { kind: agent::TEXT, owner: owner, data: reply.text[..], .. }); }
    }
    return true;
}

fn cursor_stream(stream: agent_http::Flow&, reply: Completion&, tools: json::Node?, owner: i64, idle: i32, deadline: i64) -> bool {
    var state = CursorSession { .. };
    var last = time::monotonic_ns();
    var pending: u8[>..] = [];
    var buf: u8[8192] = [0; 8192];
    while !state.done && !sync::cancel_token_is_canceled(stream.cancel) {
        let now = time::monotonic_ns();
        let quiet = state.last_text > 0 && pending.len == 0 && !state.thinking && !state.pending &&
            reply.calls.len == 0 && state.expected <= state.catalog_calls && trim(reply.text[..]).len > 0;
        let end = min(deadline, last + (idle as i64) * 1000000);
        if now >= end { return false; }
        let gap = state.last_text + 2500000000;
        if quiet && now >= gap {
            // An unclosed JSON document cannot stand in for a completed call.
            let raw = trim(reply.text[..]);
            let document = starts_with(raw, "{") && ends_with(raw, "}") && find(raw, "\"tool_calls\"") >= 0;
            if ((tools && !tools.first) || state.step_complete || document) && (!starts_with(raw, "{") || ends_with(raw, "}")) {
                state.done = true;
                break;
            }
            state.last_text = now;
            continue;
        }
        let left = http::remaining_ms(if quiet { min(end, gap) } else { end }, idle);
        if left <= 0 { continue; }
        let n = agent_http::duplex_read(stream, buf[..], left);
        if n == -3 { continue; }
        if n <= 0 || pending.len > CONNECT_LIMIT + 5 { return false; }
        pending.append(buf[..n]);
        var at = 0;
        while pending.len - at >= 5 && !state.done {
            let flags = pending[at];
            if flags != 0 && flags != 2 { return false; }
            var size = 0;
            for byte in pending[at + 1..at + 5] { size = (size << 8) | byte; }
            if size < 2 || size > CONNECT_LIMIT { return false; }
            if pending.len - at < 5 + size { break; }
            var send: u8[>..] = [];
            last = time::monotonic_ns();
            if !cursor_frame(state, reply, pending[at + 5..at + 5 + size], flags == 2, tools, last, send) { return false; }
            if send.len > 0 {
                var wire: u8[>..] = [];
                if !connect_frame(send, wire) || !agent_http::duplex_send(stream, wire, deadline) { return false; }
            }
            at += 5 + size;
        }
        if at > 0 {
            let tail = str(pending[at..]);
            pending.clear();
            pending.append(tail[..]);
        }
    }
    if sync::cancel_token_is_canceled(stream.cancel) { return false; }
    if !stream.eof { agent_http::duplex_send(stream, "", deadline); }
    return cursor_finish(state, reply, tools, owner, sync::cancel_token_is_canceled(stream.cancel));
}

fn account_exchange(req: http::Request&, run: const agent::Run&, reply: Completion&, owner: i64, token: sync::CancelToken,
        idle: i32, duration: i64) -> i64 {
    if run.provider.quark_account {
        let limit = time::monotonic_ns() + min(duration, 120000) * 1000000;
        var fields: json::Node[>..] = [];
        var decoded: u8[>..] = [];
        let payload, err = json::parse(req.body, fields, decoded);
        let prompt = value::text(payload, "prompt");
        let credentials = run.provider.key.len + run.provider.headers.len + run.provider.session_header.len + run.model.headers.len;
        let imported = run.provider.quark_account && run.provider.id[..] == "quark" && run.model.id[..] == "kbot";
        if err.len > 0 || !policy::browser_dispatch(imported, browser::origin(run.provider.url), run.model.text_only,
            credentials, prompt.len, !sync::cancel_token_is_canceled(token) && time::monotonic_ns() < limit, reply.text.len == 0) ||
            !browser::quark(run.provider.url, prompt, token, limit, reply.text) {
            return if time::monotonic_ns() >= limit { 0 } else { -1 };
        }
        let done = CursorSession { done: true, .. };
        reply.unmetered = true;
        return if cursor_finish(done, reply, json::member(payload, "tools"), owner, sync::cancel_token_is_canceled(token)) { 200 } else { -1 };
    }
    let end = time::monotonic_ns() + min(duration, 90000) * 1000000;
    let canonical = cursor_model(run, token, end);
    if sync::cancel_token_is_canceled(token) { return -1; }
    let request = str(req.body[..]);
    var nodes: json::Node[>..] = [];
    var bytes: u8[>..] = [];
    let config, err = json::parse(request, nodes, bytes);
    let tools = json::member(config, "tools");
    req.body.clear();
    if err.len > 0 || !cursor_request(req.body, value::text(config, "prompt"), tools, canonical) { return -1; }
    for i in 11 {
        if time::monotonic_ns() >= end || sync::cancel_token_is_canceled(token) { return 0; }
        var stream = agent_http::Flow { .. };
        var headers: u8[>..] = [];
        let status = agent_http::direct_post(req, token, stream, true, headers,
            min(end, time::monotonic_ns() + (req.timeout_ms as i64) * 1000000));
        if status == 200 {
            let ok = cursor_stream(stream, reply, tools, owner, idle, end);
            agent_http::flow_close(stream);
            return if ok { 200 } else { -2 };
        }
        if status > 0 { agent_http::flow_close(stream); }
        if !policy::retry(status, i + 1, 10, sync::cancel_token_is_canceled(token), false) { return status; }
        if owner >= 0 {
            let retry = str("{\"sessionUpdate\":\"retry_state\",\"type\":\"retrying\",\"attempt\":", i + 1, ",\"maxRetries\":10,\"reason\":\"Account transport interrupted\"}");
            agent::post(agent::Event { kind: agent::NOTICE, owner: owner, data: retry[..], .. });
        }
        if !backoff(i + 1, retry_after(headers), token, http::remaining_ms(end, 300000)) { return -1; }
    }
    return -1;
}
