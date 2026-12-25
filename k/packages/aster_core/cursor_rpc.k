namespace model;
import std;
import json;
import .stream;
import .value;
import .store;
import .cursor;

struct ConversationBlob { key: u8[], data: u8[] }

root struct CursorSession {
    blobs: ConversationBlob[>..] = [],
    catalog_calls: i64 = 0,
    expected: i64 = -1,
    pending: bool = false,
    thinking: bool = false,
    step_complete: bool = false,
    done: bool = false,
    last_text: i64 = 0,
    bytes: i64 = 0,
}

fn cursor_id(req: json::Node?) -> i64 {
    if !json::member(req, "id") { return 0; }
    let id = value::number(req, "id", -1);
    return if id > 4294967295 { -1 } else { id };
}

fn cursor_blob(state: CursorSession&, req: json::Node?, send: u8[>..]&) -> bool {
    let id = cursor_id(req);
    let save = json::member(req, "setBlobArgs");
    let read = json::member(req, "getBlobArgs");
    if id < 0 || (save != null) == (read != null) { return false; }
    let key, supplied = json::as_string(json::member(if save { save } else { read }, "blobId"));
    if !supplied || key.len > CONNECT_LIMIT { return false; }
    if save {
        let data, valid = json::as_string(json::member(save, "blobData"));
        if !valid { return false; }
        var total = key.len + data.len;
        var next: ConversationBlob[>..] = [];
        for item in state.blobs {
            if item.key != key {
                total += item.key.len + item.data.len;
                if total > CONNECT_LIMIT { return false; }
                next.push(copy(item));
            }
        }
        if next.len >= 256 || total > CONNECT_LIMIT { return false; }
        next.push(ConversationBlob { key: key, data: data });
        state.blobs = copy(next);
        format(send, "{\"kvClientMessage\":{\"id\":", id, ",\"setBlobResult\":{}}}");
        return true;
    }
    for item in state.blobs {
        if item.key == key {
            format(send, "{\"kvClientMessage\":{\"id\":", id, ",\"getBlobResult\":{\"blobData\":", value::quoted(item.data)[..], "}}}");
            return true;
        }
    }
    return false;
}

fn cursor_allowed(tools: json::Node?, name: const u8[:]) -> bool {
    guard tools else { return false; }
    if name.len == 0 || !value::is_array(tools) { return false; }
    json::each(tools) { tool =>
        if value::text(tool, "name") == name && value::text(tool, "providerIdentifier") == "aster" { return true; }
    }
    return false;
}

fn cursor_native_call(reply: Completion&, args: json::Node?, tools: json::Node?) -> bool {
    let tool = value::text(args, "toolName");
    let approve = json::member(args, "smartModeApprovalOnly");
    let only, known = json::as_bool(approve);
    if !cursor_allowed(tools, tool) || value::text(args, "providerIdentifier") != "aster" ||
        (approve && (!known || only)) || (json::member(args, "serverIdentifier") && value::text(args, "serverIdentifier") != "aster") { return false; }
    let input = json::member(args, "args");
    if input && !value::is_object(input) { return false; }
    let data = if input { value::encode(input) } else { str("{}") };
    return fragment(reply, reply.calls.len, store::unique(), tool, data, "");
}

fn cursor_exec(state: CursorSession&, reply: Completion&, req: json::Node?, tools: json::Node?, send: u8[>..]&) -> bool {
    let catalog = json::member(req, "mcpStateExecArgs");
    let context = json::member(req, "requestContextArgs");
    let call = json::member(req, "mcpArgs");
    let field = if call { "mcpArgs" } else if catalog { "mcpStateExecArgs" } else { "requestContextArgs" };
    if !value::fields(req, str(" id execId machineId spanContext acceptHookAdditionalContexts ", field, " ")) ||
        !value::is_object(json::member(req, field)) { return false; }
    let id = cursor_id(req);
    let exec_id, valid = json::as_string(json::member(req, "execId"));
    if id < 0 || (json::member(req, "execId") && !valid) || exec_id.len > 1024 { return false; }
    if call {
        if reply.calls.len + state.catalog_calls >= 64 { return false; }
        return cursor_native_call(reply, call, tools);
    }
    format(send, "{\"execClientMessage\":{\"id\":", id, ",\"execId\":", value::quoted(exec_id)[..]);
    if context {
        format(send, ",\"requestContextResult\":{\"success\":{\"requestContext\":", EMPTY_CONTEXT, "}}}}");
    } else {
        let servers = json::member(catalog, "serverIdentifiers");
        if servers {
            if !value::is_array(servers) { return false; }
            json::each(servers) { server =>
                let name, ok = json::as_string(server);
                if !ok || name != "aster" { return false; }
            }
        }
        if reply.calls.len + state.catalog_calls >= 64 { return false; }
        state.catalog_calls++;
        format(send, ",\"mcpStateExecResult\":{\"success\":{\"servers\":[{\"serverName\":\"aster\",\"serverIdentifier\":\"aster\",\"tools\":",
            value::encode(tools)[..], "}]}}}}");
    }
    return true;
}

fn cursor_count(node: json::Node?, field: const u8[:]) -> i64 {
    let item = json::member(node, field);
    if !item { return 0; }
    let text, valid = json::as_string(item);
    if valid {
        if text.len == 0 || text.len > 18 { return -1; }
        for ch in text { if ch < '0' || ch > '9' { return -1; } }
        let n, ok = parse_int(text);
        return if ok && n >= 0 && n <= 4294967295 { n } else { -1 };
    }
    let n, ok = json::as_i64(item);
    return if ok && n >= 0 && n <= 4294967295 { n } else { -1 };
}

fn cursor_update(state: CursorSession&, reply: Completion&, packet: json::Node?, now: i64) -> bool {
    if !value::is_object(packet) { return false; }
    if json::member(packet, "stepStarted") {
        state.expected = -1;
        state.pending = false;
        state.step_complete = false;
        state.catalog_calls = 0;
    }
    if json::member(packet, "stepCompleted") { state.step_complete = true; }
    let thought = json::member(packet, "thinkingDelta");
    if thought {
        state.thinking = true;
        if !chunk(reply, -1, value::text(thought, "text"), true) { return false; }
    }
    if json::member(packet, "thinkingCompleted") { state.thinking = false; }
    if json::member(packet, "partialToolCall") || json::member(packet, "toolCallStarted") { state.pending = true; }
    if json::member(packet, "toolCallCompleted") && reply.calls.len == 0 {
        state.pending = false;
        state.expected = -1;
        state.catalog_calls = 0;
    }
    let listed = json::member(packet, "toolRequestsListed");
    if listed {
        if !value::is_object(listed) { return false; }
        let n = if json::member(listed, "callCount") { value::number(listed, "callCount", -1) } else { 0 };
        if n < 0 || n > 64 || (state.expected >= 0 && state.expected != n) { return false; }
        state.expected = n;
    }
    let piece = json::member(packet, "textDelta");
    if piece && !value::flag(piece, "isServerNotice") {
        let text, ok = json::as_string(json::member(piece, "text"));
        if !ok || !chunk(reply, -1, text, false) { return false; }
        if text.len > 0 { state.last_text = now; }
    }
    let end = json::member(packet, "turnEnded");
    if end {
        if !value::is_object(end) { return false; }
        let input = cursor_count(end, "inputTokens");
        let output = cursor_count(end, "outputTokens");
        let read = cursor_count(end, "cacheReadTokens");
        let write = cursor_count(end, "cacheWriteTokens");
        if input < 0 || output < 0 || read < 0 || write < 0 || read + write > input { return false; }
        reply.input = input;
        reply.output = output;
        reply.cached = read;
        reply.cache_written = write;
        reply.has_cache = json::member(end, "cacheReadTokens") != null;
        reply.has_write = json::member(end, "cacheWriteTokens") != null;
        reply.has_usage = json::member(end, "inputTokens") != null && json::member(end, "outputTokens") != null;
        state.done = true;
    }
    return true;
}

fn cursor_frame(state: CursorSession&, reply: Completion&, payload: const u8[:], last: bool, tools: json::Node?, now: i64, send: u8[>..]&) -> bool {
    if payload.len == 0 || payload.len > CONNECT_LIMIT || state.done || state.bytes > 67108864 - payload.len { return false; }
    state.bytes += payload.len;
    var table: json::Node[>..] = [];
    var bytes: u8[>..] = [];
    let data, err = json::parse(payload, table, bytes);
    if err.len > 0 || !value::is_object(data) || json::member(data, "interactionQuery") ||
        (json::member(data, "error") && value::encode(json::member(data, "error"))[..] != "null") { return false; }
    let blob = json::member(data, "kvServerMessage");
    let exec = json::member(data, "execServerMessage");
    let update = json::member(data, "interactionUpdate");
    if (exec && (update || blob)) || (blob && update) { return false; }
    if last {
        if !value::fields(data, " error metadata ") { return false; }
        state.done = true;
    } else if blob {
        if !cursor_blob(state, blob, send) { return false; }
    } else if exec {
        if !cursor_exec(state, reply, exec, tools, send) { return false; }
    } else if update && !cursor_update(state, reply, update, now) { return false; }
    if productive_bytes(reply) > CONNECT_LIMIT { return false; }
    let received = state.catalog_calls + reply.calls.len;
    if state.expected >= 0 && received > state.expected { return false; }
    if reply.calls.len > 0 && received == state.expected { state.done = true; }
    return true;
}
