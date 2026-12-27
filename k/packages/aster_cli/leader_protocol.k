// Local leader IPC uses length-prefixed JSON, independently of the ACP transport.
namespace leaderwire;
import std;
import time;
import binary;
import json;
import aster_json;
import aster_os;

const LIMIT = 67108864;
const REGISTER = "\",\"mode\":\"stdio\",\"capabilities\":{\"yolo_mode\":false,\"auto_mode\":false,\"default_model\":null,\"client_version\":null,\"code_nav_enabled\":false,\"terminal\":false,\"fs_read\":false,\"fs_write\":false,\"status_line\":false,\"user_message_echo\":false}}";
const INFO = "{\"type\":\"control\",\"request_id\":\"1\",\"command\":{\"type\":\"get_leader_info\"}}";

enum State { Stale, Unreachable, UnsupportedProtocol, Reachable }

root struct Reply {
    client_id: i64 = -1,
    peer: i64 = -1,
    pid: i64 = -1,
    suffix: u8[>..] = [],
    info: u8[>..] = [],
    text: u8[>..] = [],
}

fn send(channel: const duplex::Endpoint&, text: const u8[:]) -> bool {
    var bytes: u8[>..] = [];
    for i in 4 { bytes.push(((text.len >> (24 - 8 * i)) & 255) as! u8); }
    bytes.append(text);
    var start = 0;
    let before = time::monotonic_ns();
    while start < bytes.len {
        let size = duplex::push(channel, bytes[start..], 50);
        if size < 0 || time::monotonic_ns() - before > 10000000000 { return false; }
        start += size;
    }
    return true;
}

// A partial length prefix and several coalesced messages can share a read.
fn receive(channel: const duplex::Endpoint&, raw: u8[>..]&, start: i64&, limit_ms: i64) -> bool {
    let before = time::monotonic_ns();
    loop {
        if raw.len - start >= 4 {
            let size = binary::u32be(raw, start) as i64;
            if size == 0 || size > LIMIT || start > LIMIT - size { return false; }
            if raw.len - start - 4 >= size { start += 4 + size; return true; }
        }
        if time::monotonic_ns() - before > limit_ms * 1000000 || duplex::pull(channel, raw, 100) < 0 {
            return false;
        }
    }
}

fn query(endpoint: const u8[:], discovery: bool, reply: Reply&) -> State {
    var channel = duplex::Endpoint { .. };
    if !duplex::connect_local(channel, endpoint) { return .Unreachable; }
    defer duplex::close(channel);
    reply.peer = duplex::peer_pid(channel);
    let name = if discovery { "grok-leader-discovery" } else { "aster-leader-cli" };
    if !send(channel, str("{\"type\":\"register\",\"client_type\":\"", name, REGISTER)) { return .Unreachable; }
    var raw: u8[>..] = [];
    var start = 0;
    var ready = false;
    var supports = false;
    var future = false;
    let timeout: i64 = if discovery { 2000 } else { 10000 };
    if !receive(channel, raw, start, timeout) { return .Unreachable; }
    {
        var nodes: json::Node[>..] = [];
        var strings: u8[>..] = [];
        let reg, err = json::parse(raw[4..start], nodes, strings);
        if err.len != 0 || value::text(reg, "type") != "registered" { return .Unreachable; }
        reply.client_id = value::number(reg, "client_id", -1);
        if reply.client_id < 0 { return .Unreachable; }
        let version = value::number(reg, "leader_protocol_version", -1);
        let caps = json::member(reg, "leader_capabilities");
        future = version > 1;
        supports = version >= 1 && version <= 4294967295 && value::flag(caps, "control_v1");
        ready = !json::member(reg, "ready") || value::flag(reg, "ready");
    }
    if !ready {
        let first = start + 4;
        if !receive(channel, raw, start, timeout) { return .Unreachable; }
        var nodes: json::Node[>..] = [];
        var strings: u8[>..] = [];
        let msg, err = json::parse(raw[first..start], nodes, strings);
        if err.len != 0 || value::text(msg, "type") != "leader_ready" { return .Unreachable; }
    }
    defer send(channel, "{\"type\":\"disconnect\"}");
    if !supports { return .UnsupportedProtocol; }
    // Send a control request only when the wire version matches.
    if future { return .UnsupportedProtocol; }
    if !send(channel, INFO) { return .Unreachable; }
    let until = time::monotonic_ns() + timeout * 1000000;
    loop {
        if time::monotonic_ns() > until { return .Unreachable; }
        let first = start + 4;
        if !receive(channel, raw, start, timeout) { return .Unreachable; }
        var nodes: json::Node[>..] = [];
        var strings: u8[>..] = [];
        let msg, err = json::parse(raw[first..start], nodes, strings);
        if err.len != 0 { return .Unreachable; }
        let typ = value::text(msg, "type");
        if typ == "acp" || typ == "pong" { continue; }
        if typ != "control_result" { return .Unreachable; }
        if value::text(msg, "request_id") != "1" { continue; }
        let result = json::member(msg, "result");
        let data = json::member(result, "Ok");
        if json::member(result, "Err") { return .UnsupportedProtocol; }
        if !value::is_object(data) { return .Unreachable; }
        if value::text(data, "type") != "leader_info" { return .UnsupportedProtocol; }
        if !decode(data, reply, discovery) { return .Unreachable; }
        return .Reachable;
    }
}

fn optional_text(item: json::Node?) -> bool {
    guard item else { return true; }
    match item.val {
        Null => { return true; },
        Str => { return true; },
        _ => { return false; },
    }
}

fn decode(data: json::Node?, reply: Reply&, discovery: bool) -> bool {
    for name in split("pid leader_protocol_version", ' ') {
        let number = value::number(data, name, -1);
        if number < 0 || number > 4294967295 { return false; }
    }
    for name in split("socket_path lock_path ws_url_suffix leader_binary_version", ' ') {
        let _, ok = json::as_string(json::member(data, name));
        if !ok { return false; }
    }
    for name in split("profiling_supported profiling_compiled_in cpu_profile_active cpu_profile_stopping", ' ') {
        let field = json::member(data, name);
        if !field && name == "cpu_profile_stopping" { continue; }
        let _, ok = json::as_bool(field);
        if !ok { return false; }
    }
    let formats = json::member(data, "profile_formats");
    if !value::is_array(formats) || !optional_text(json::member(data, "profile_started_at")) { return false; }
    guard formats else { return false; }
    json::each(formats) { entry =>
        let name, _ = json::as_string(entry);
        if name != "svg" && name != "folded" { return false; }
    }
    reply.pid = value::number(data, "pid");
    reply.suffix.append(value::text(data, "ws_url_suffix"));
    if !discovery { render(data, reply); }
    return true;
}

fn render(data: json::Node?, reply: Reply&) {
    reply.info.append("{\"type\":\"leader_info\"");
    reply.text.append("LeaderInfo {\n");
    for name in split("pid socket_path lock_path ws_url_suffix leader_protocol_version leader_binary_version profiling_supported profiling_compiled_in cpu_profile_active cpu_profile_stopping profile_started_at profile_formats cursor_worker", ' ') {
        let field = json::member(data, name);
        format(reply.info, ",\"", name, "\":");
        format(reply.text, "    ", name, ": ");
        var raw = value::encode(field);
        if name == "cpu_profile_stopping" && !field { raw = str("false"); }
        reply.info.append(raw[..]);
        if name == "profile_started_at" || name == "cursor_worker" {
            if raw[..] == "null" { reply.text.append("None"); }
            else { format(reply.text, "Some(\n        ", raw[..], ",\n    )"); }
        } else if name == "profile_formats" {
            reply.text.push('[');
            guard field else { return; }
            json::each(field) { entry =>
                let kind, _ = json::as_string(entry);
                format(reply.text, "\n        ", if kind == "svg" { "Svg" } else { "Folded" }, ",");
            }
            if raw[..] != "[]" { reply.text.append("\n    "); }
            reply.text.push(']');
        } else { reply.text.append(raw[..]); }
        reply.text.append(",\n");
    }
    reply.info.push('}');
    reply.text.append("}\n");
}
