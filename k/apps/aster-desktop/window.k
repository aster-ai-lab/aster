// Loopback bridge from the K Desktop Host to the Tauri window layer.
namespace desktopwindow;

import std;
import os;
import net;
import json;
import aster_core.value;

fn bridge_ready() -> bool {
    var bridge: u8[>..] = [];
    var token: u8[>..] = [];
    return env("ASTER_WINDOW_BRIDGE", bridge) && env("ASTER_WINDOW_TOKEN", token) &&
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

fn request(method: const u8[:], extra: const u8[:], timeout_ms: i64, out: u8[>..]&) -> bool {
    out.clear();
    if !bridge_ready() { return false; }
    var bridge: u8[>..] = [];
    var token: u8[>..] = [];
    env("ASTER_WINDOW_BRIDGE", bridge);
    env("ASTER_WINDOW_TOKEN", token);
    let port = parse_port(bridge[..]);
    if port < 0 { return false; }
    let socket = net::connect_tcp("127.0.0.1", port, 2000);
    if socket <= 0 { return false; }
    defer net::close(socket);
    if !net::set_timeout(socket, timeout_ms as! i32, 5000) { return false; }
    let payload = if extra.len > 0 {
        str("{\"token\":", value::quoted(token[..])[..], ",\"method\":", value::quoted(method)[..], ",", extra, "}\n")
    } else {
        str("{\"token\":", value::quoted(token[..])[..], ",\"method\":", value::quoted(method)[..], "}\n")
    };
    var sent = 0;
    while sent < payload.len {
        let n = net::write(socket, payload[sent..]);
        if n <= 0 { return false; }
        sent += n;
    }
    var raw: u8[>..] = [];
    loop {
        let ready = net::poll_read(socket, timeout_ms as! i32);
        if ready <= 0 { return false; }
        let before = raw.len;
        let n = net::read(socket, raw, 1048576);
        if n <= 0 { break; }
        if raw.len > 1048576 { return false; }
        if find(raw[before..], "\n") >= 0 || find(raw, "\n") >= 0 { break; }
    }
    let line, _, _ = split_once(raw[..], '\n');
    if line.len == 0 { return false; }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let reply, err = json::parse(line, nodes, decoded);
    if err.len != 0 || !value::is_object(reply) { return false; }
    if !value::flag(reply, "ok") {
        out.append(value::text(reply, "error"));
        return false;
    }
    let result = json::member(reply, "result");
    if result { out.append(value::encode(result)); } else { out.append("{}"); }
    return true;
}
