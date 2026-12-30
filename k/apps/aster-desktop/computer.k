// Loopback bridge from the K Desktop Host to the Tauri Computer Use controller.
namespace desktopcomputer;

import std;
import os;
import net;
import json;
import aster_core.value;

fn bridge_ready() -> bool {
    var bridge: u8[>..] = [];
    var token: u8[>..] = [];
    return env("ASTER_COMPUTER_BRIDGE", bridge) && env("ASTER_COMPUTER_TOKEN", token) &&
        bridge.len > 0 && token.len > 0 && !contains(bridge[..], 0) && !contains(token[..], 0) &&
        starts_with(bridge, "127.0.0.1:");
}

fn parse_port(bridge: const u8[:]) -> i32 {
    let _, port, found = split_once(bridge, ':');
    if !found || port.len == 0 || port.len > 5 { return -1; }
    var n: i32 = 0;
    for c in port {
        if c < '0' || c > '9' { return -1; }
        n = n * 10 + (c - '0');
    }
    if n <= 0 || n > 65535 { return -1; }
    return n;
}

fn request(params: json::Node?, auto_approve: bool, out: u8[>..]&) -> bool {
    out.clear();
    if !bridge_ready() {
        out.append("{\"ok\":false,\"unconfirmed\":true}");
        return false;
    }
    var bridge: u8[>..] = [];
    var token: u8[>..] = [];
    env("ASTER_COMPUTER_BRIDGE", bridge);
    env("ASTER_COMPUTER_TOKEN", token);
    let port = parse_port(bridge[..]);
    if port < 0 { out.append("{\"ok\":false}"); return false; }
    let socket = net::connect_tcp("127.0.0.1", port, 2000);
    if socket <= 0 { out.append("{\"ok\":false}"); return false; }
    defer net::close(socket);
    if !net::set_timeout(socket, 90000, 5000) { out.append("{\"ok\":false}"); return false; }
    let session = value::text(params, "sessionId");
    let action = json::member(params, "action");
    if session.len == 0 || !action {
        out.append("{\"ok\":false}");
        return false;
    }
    let payload = str("{\"token\":", value::quoted(token[..])[..],
        ",\"sessionId\":", value::quoted(session)[..],
        ",\"autoApprove\":", auto_approve,
        ",\"action\":", value::encode(action)[..], "}\n");
    var sent = 0;
    while sent < payload.len {
        let n = net::write(socket, payload[sent..]);
        if n <= 0 { out.append("{\"ok\":false,\"unconfirmed\":true}"); return false; }
        sent += n;
    }
    var raw: u8[>..] = [];
    loop {
        let ready = net::poll_read(socket, 90000);
        if ready <= 0 { out.append("{\"ok\":false,\"unconfirmed\":true}"); return false; }
        let before = raw.len;
        let n = net::read(socket, raw, 4194304);
        if n <= 0 { break; }
        if raw.len > 4194304 { out.append("{\"ok\":false}"); return false; }
        if find(raw[before..], "\n") >= 0 || find(raw, "\n") >= 0 { break; }
    }
    let line, _, _ = split_once(raw[..], '\n');
    if line.len == 0 { out.append("{\"ok\":false,\"unconfirmed\":true}"); return false; }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let reply, err = json::parse(line, nodes, decoded);
    if err.len != 0 || !value::is_object(reply) {
        out.append("{\"ok\":false,\"unconfirmed\":true}");
        return false;
    }
    out.append(line);
    return true;
}
