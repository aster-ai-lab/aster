// A bounded, cancelable stdio JSON-RPC peer. MCP uses one JSON frame per
// line, LSP uses byte-counted bodies. Never forward server requests to a
// model or grant access to a workspace on behalf of a peer.
namespace rpc;
import std;
import os;
import sync;
import json;
import aster_os;
import .process;
import .value;

root struct Peer {
    io: duplex::Endpoint = duplex::Endpoint { .. },
    incoming: u8[>..] = [],
    pos: i64 = 0,
    total: i64 = 0,
    lsp: bool = false,
    deadline: i64 = 0,
    token: sync::CancelToken = sync::CancelToken { .. },
    document: u8[>..] = [],
    diagnostics: u8[>..] = [],
    fail: u8[..32] = "",
}

fn set_fail(peer: Peer&, code: const u8[:]) {
    peer.fail.clear();
    if code.len <= peer.fail.cap { peer.fail.append(code); }
}

fn fail_code(peer: const Peer&) -> const u8[:] { return peer.fail[..]; }

fn set_timeout(peer: Peer&, timeout: i64) -> bool {
    peer.deadline = clock_ns() + timeout * 1000000;
    return true;
}

fn reset_deadline(peer: Peer&, timeout: i64) -> bool {
    if sync::cancel_token_is_canceled(peer.token) { set_fail(peer, "cancelled"); return false; }
    if timeout <= 0 || timeout > 3600000 { set_fail(peer, "invalid_timeout"); return false; }
    peer.fail.clear();
    return set_timeout(peer, timeout);
}

fn open(peer: Peer&, argv: const u8[:], dir: const u8[:], token: sync::CancelToken, timeout: i64, lsp: bool,
        env: const u8[:] = "", augment_path: bool = false) -> bool {
    peer.fail.clear();
    if sync::cancel_token_is_canceled(token) { set_fail(peer, "cancelled"); return false; }
    if timeout <= 0 || timeout > 3600000 { set_fail(peer, "invalid_timeout"); return false; }
    peer.lsp = lsp;
    set_timeout(peer, timeout);
    peer.token = token;
    let child_env = if augment_path { process::environment_with_augmented_path(env) } else { process::environment(env) };
    var child_argv: u8[>..] = [];
    if augment_path && !process::resolve_argv(argv, child_argv, env) { set_fail(peer, "resolve_failed"); return false; }
    let launch_argv = if augment_path { child_argv[..] } else { argv };
    if !duplex::create(peer.io, launch_argv, dir, child_env[..]) { set_fail(peer, "spawn_failed"); return false; }
    return true;
}

fn close(peer: Peer&) { duplex::close(peer.io); }

fn live(peer: const Peer&) -> bool {
    return clock_ns() < peer.deadline && !sync::cancel_token_is_canceled(peer.token);
}

fn mark_live(peer: Peer&) -> bool {
    if sync::cancel_token_is_canceled(peer.token) { set_fail(peer, "cancelled"); return false; }
    if clock_ns() >= peer.deadline { set_fail(peer, "timeout"); return false; }
    return true;
}

fn send(peer: Peer&, message: const u8[:]) -> bool {
    if message.len > 8388608 { set_fail(peer, "protocol_error"); return false; }
    if !mark_live(peer) { return false; }
    let frame = if peer.lsp { str("Content-Length: ", message.len, "\r\n\r\n", message) } else { str(message, "\n") };
    var sent = 0;
    while sent < frame.len && mark_live(peer) {
        let n = duplex::push(peer.io, frame[sent..], 20);
        if n < 0 {
            if !mark_live(peer) { return false; }
            set_fail(peer, "process_exited");
            return false;
        }
        sent += n;
    }
    if sent != frame.len { return mark_live(peer); }
    return true;
}

fn size(headers: const u8[:]) -> i64 {
    var length = -1;
    for row in split(headers, '\n') {
        let name, text, ok = split_once(row, ':');
        if !ok || (name != "Content-Length" && name != "content-length") { continue; }
        let n, parsed = parse_int(trim(text));
        if length >= 0 || !parsed || n <= 0 || n > 8388608 { return -1; }
        length = n;
    }
    return length;
}

fn receive(peer: Peer&, bytes: u8[>..]&) -> bool {
    loop {
        if !mark_live(peer) { return false; }
        let prefix = peer.pos;
        if peer.lsp {
            let end = find(peer.incoming[prefix..], "\r\n\r\n");
            if end > 8192 || (end < 0 && peer.incoming.len - prefix > 8192) { set_fail(peer, "protocol_error"); return false; }
            if end >= 0 {
                let count = size(peer.incoming[prefix..prefix + end]);
                if count < 0 { set_fail(peer, "protocol_error"); return false; }
                let start = prefix + end + 4;
                if peer.incoming.len >= start + count {
                    bytes.append(peer.incoming[start..start + count]);
                    peer.pos = start + count;
                    return true;
                }
            }
        } else {
            let end = find(peer.incoming[prefix..], "\n");
            if end >= 0 {
                bytes.append(trim(peer.incoming[prefix..prefix + end]));
                peer.pos = prefix + end + 1;
                if bytes.len == 0 { continue; }
                return true;
            }
        }
        if peer.incoming.len == peer.pos { peer.incoming.clear(); peer.pos = 0; }
        let n = duplex::pull(peer.io, peer.incoming, 20);
        if n < 0 {
            if !mark_live(peer) { return false; }
            set_fail(peer, "process_exited");
            return false;
        }
        peer.total += n;
        if peer.total > 16777216 || peer.incoming.len - peer.pos > 8404992 { set_fail(peer, "protocol_error"); return false; }
    }
}

// launch sends one didOpen at version 1 and never sends didChange.
// Unversioned diagnostics are valid. Ignore other revisions before replacing the cache.
fn current_diagnostics(version: json::Node?) -> bool {
    guard version else { return true; }
    match version.val {
        Null => { return true; },
        Int n => { return n.v == 1; },
        _ => { return false; },
    }
}

fn process_event(peer: Peer&, packet: json::Node?, method: const u8[:]) -> bool {
    let key = json::member(packet, "id");
    if !key {
        if peer.lsp && method == "textDocument/publishDiagnostics" {
            let params = json::member(packet, "params");
            let list = json::member(params, "diagnostics");
            if peer.document.len > 0 && value::text(params, "uri") == peer.document[..] && value::is_array(list)
               && current_diagnostics(json::member(params, "version")) {
                peer.diagnostics.clear();
                value::write(peer.diagnostics, list);
            }
        }
        return true;
    }
    let id = value::encode(key);
    if id.len > 1024 { return false; }
    var reply = str("{\"jsonrpc\":\"2.0\",\"id\":", id[..]);
    if method == "ping" { reply.append(",\"result\":{}}"); }
    else if peer.lsp && (method == "client/registerCapability" || method == "window/workDoneProgress/create") {
        reply.append(",\"result\":null}");
    } else if peer.lsp && method == "workspace/configuration" {
        let items = json::member(json::member(packet, "params"), "items");
        if !value::is_array(items) { return false; }
        reply.append(",\"result\":[");
        var count = 0;
        if items {
            json::each(items) { item =>
                if count > 0 { reply.push(','); }
                reply.append("null");
                count++;
            }
        }
        reply.append("]}");
    } else { reply.append(",\"error\":{\"code\":-32601,\"message\":\"Method unavailable\"}}"); }
    return send(peer, reply);
}

// A negative request id means wait for the matching diagnostic notification.
fn reply(peer: Peer&, id: i64, response: u8[>..]&) -> bool {
    for _ in 4096 {
        if !mark_live(peer) { return false; }
        if id < 0 && peer.diagnostics.len > 0 { response.append(peer.diagnostics[..]); return true; }
        var line: u8[>..] = [];
        if !receive(peer, line) { return false; }
        var nodes: json::Node[>..] = [];
        var buf: u8[>..] = [];
        let packet, err = json::parse(line, nodes, buf);
        if err.len != 0 || value::text(packet, "jsonrpc") != "2.0" { set_fail(peer, "protocol_error"); return false; }
        let method = str(value::text(packet, "method"));
        if method.len > 0 {
            if !process_event(peer, packet, method) {
                if peer.fail.len == 0 { set_fail(peer, "protocol_error"); }
                return false;
            }
            continue;
        }
        if id < 0 || value::number(packet, "id", -1) != id || json::member(packet, "error") { set_fail(peer, "call_failed"); return false; }
        let result = json::member(packet, "result");
        if !result { set_fail(peer, "protocol_error"); return false; }
        value::write(response, result);
        return mark_live(peer);
    }
    set_fail(peer, "protocol_error");
    return false;
}
