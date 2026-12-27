// The reader owns a single connection's inbound bytes. All WebSocket writes
// after the HTTP upgrade are serialized with ACP output by the main thread.
namespace agentws;
import std;
import os;
import net;
import net.ws;
import url;
import text.unicode;
import aster_core;

const ACCEPTED = -1;
const OPENED = -2;
const DISCONNECTED = -3;
const CONTROL = -4;
const MAX_HEADER = 32768;
const MAX_FRAME = 16777216;
const KEEPALIVE_NS = 15000000000;

fn send(socket: i64, opcode: u8, data: const u8[:]) -> bool {
    var frame: u8[>..] = [];
    ws::encode_frame(opcode, data, true, false, [0; 4], frame);
    return net::write(socket, frame) == frame.len;
}

fn reject(socket: i64, status: const u8[:], body: const u8[:]) -> bool {
    net::write(socket, str("HTTP/1.1 ", status, "\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: ",
        body.len, "\r\nConnection: close\r\n\r\n", body));
    return false;
}

fn token(list: const u8[:], expected: const u8[:]) -> bool {
    for part in split(list, ',') {
        var field = str(trim(part));
        to_lower(field[..]);
        if field[..] == expected { return true; }
    }
    return false;
}

fn authorization(query: const u8[:], header: const u8[:], expected: const u8[:]) -> i32 {
    var seen = false;
    var value: u8[>..] = [];
    defer secure_zero(value[..]);
    for pair in split(query, '&') {
        let key, raw, _ = split_once(pair, '=');
        var name: u8[>..] = [];
        if !url::percent_decode_query(key, name) || name[..] != "server-key" { continue; }
        if seen || !url::percent_decode_query(raw, value) || !unicode::valid_utf8(value) { return 400; }
        seen = true;
    }
    let bearer = starts_with(header, "Bearer ");
    let valid = policy::agent_credential(bearer, bearer && header[7..] == expected, seen, value[..] == expected);
    return if valid { 101 } else { 401 };
}

fn upgrade(socket: i64, raw: const u8[:], secret: const u8[:]) -> bool {
    let request, headers, found = split_once(raw, '\n');
    let method, rest, one = split_once(request, ' ');
    let uri, version, two = split_once(rest, ' ');
    if !found || !one || !two || trim(version) != "HTTP/1.1" { return reject(socket, "400 Bad Request", ""); }
    let path, query, _ = split_once(uri, '?');
    if path != "/ws" { return reject(socket, "404 Not Found", ""); }
    if method != "GET" { return reject(socket, "405 Method Not Allowed", ""); }
    var ws_key: u8[>..] = [];
    var auth: u8[>..] = [];
    defer secure_zero(auth[..]);
    var ws13 = false;
    var connection = false;
    var websocket = false;
    for line in split(headers, '\n') {
        if trim(line).len == 0 { continue; }
        let field, data, colon = split_once(line, ':');
        if !colon || field.len == 0 || trim(field) != field { return reject(socket, "400 Bad Request", ""); }
        var key = str(field);
        to_lower(key[..]);
        let value = trim(data);
        if key[..] == "connection" { connection = token(value, "upgrade"); }
        if key[..] == "upgrade" { websocket = token(value, "websocket"); }
        if key[..] == "sec-websocket-version" { ws13 = value == "13"; }
        if key[..] == "sec-websocket-key" && ws_key.len == 0 { ws_key.append(value); }
        if key[..] == "authorization" && auth.len == 0 { auth.append(value); }
    }
    if !connection || !websocket || !ws13 || ws_key.len == 0 { return reject(socket, "400 Bad Request", ""); }
    let status = authorization(query, auth, secret);
    if status == 400 { return reject(socket, "400 Bad Request", "Failed to deserialize query string"); }
    if status != 101 { return reject(socket, "401 Unauthorized", "Invalid or missing authorization token"); }
    var accept: u8[>..] = [];
    ws::accept_key(ws_key, accept);
    let answer = str("HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Accept: ",
        accept[..], "\r\n\r\n");
    return net::write(socket, answer) == answer.len;
}

fn handshake(socket: i64, secret: const u8[:], buffered: u8[>..]&) -> bool {
    var header: u8[>..] = [];
    defer secure_zero(header[..]);
    let until = clock_ns() + 10000000000;
    while header.len < MAX_HEADER {
        let left = until - clock_ns();
        if left <= 0 || net::poll_read(socket, min(10000, left / 1000000) as! i32) <= 0 { return false; }
        let start = max(0, header.len - 3);
        if net::read(socket, header, min(8192, MAX_HEADER - header.len)) <= 0 { return false; }
        let end = find(header[start..], "\r\n\r\n");
        if end < 0 { continue; }
        let offset = start + end + 4;
        if !upgrade(socket, header[..offset], secret) { return false; }
        buffered.append(header[offset..]);
        return true;
    }
    return reject(socket, "431 Request Header Fields Too Large", "");
}

fn control(owner: i64, opcode: u8, bytes: const u8[:]) {
    agent::post(agent::Event { kind: CONTROL, owner: owner, data: bytes, turns: opcode, .. });
}

fn message(owner: i64, data: const u8[:], binary: bool) -> bool {
    if !unicode::valid_utf8(data) {
        if binary { return true; }
        control(owner, ws::OP_CLOSE, "\x03\xef");
        return false;
    }
    var end = data.len;
    while end > 0 && (data[end-1] == '\n' || data[end-1] == '\r') { end--; }
    if end == 0 || data[..end] == "ping" { return true; }
    for line in split(data[..end], '\n') {
        if line.len > 0 { agent::post(agent::Event { kind: agent::INPUT, owner: owner, data: line, .. }); }
    }
    return true;
}

fn receive(socket: i64, owner: i64, raw: u8[>..]&) {
    var fragment = 0;
    var payload: u8[>..] = [];
    var frame = ws::Frame { .. };
    var next_ping = clock_ns();
    var cursor = 0;
    loop {
        let now = clock_ns();
        if now >= next_ping {
            control(owner, ws::OP_PING, "");
            next_ping = now + KEEPALIVE_NS;
        }
        let ok = ws::decode_frame(raw[cursor..], MAX_FRAME, frame);
        if ok == 0 {
            if cursor > 0 {
                var remainder = str(raw[cursor..]);
                raw.clear();
                raw.append(remainder[..]);
                cursor = 0;
            }
            if raw.len > MAX_FRAME + 14 { control(owner, ws::OP_CLOSE, "\x03\xf1"); return; }
            let ready = net::poll_read(socket, min(15000, (next_ping-now) / 1000000) as! i32);
            if ready < 0 { return; }
            if ready > 0 && net::read(socket, raw, 65536) <= 0 { return; }
            continue;
        }
        if ok < 0 || !frame.masked || frame.consumed <= 0 { control(owner, ws::OP_CLOSE, "\x03\xea"); return; }
        cursor += frame.consumed;
        let op = frame.opcode;
        if op == ws::OP_CLOSE {
            if frame.payload.len == 1 { control(owner, ws::OP_CLOSE, "\x03\xea"); }
            else { control(owner, ws::OP_CLOSE, frame.payload); }
            return;
        }
        if op == ws::OP_PING { control(owner, ws::OP_PONG, frame.payload); continue; }
        if op == ws::OP_PONG { continue; }
        fragment = policy::agent_fragment(fragment, op);
        if fragment < 0 {
            control(owner, ws::OP_CLOSE, "\x03\xea");
            return;
        }
        if !policy::frame_fits(payload.len, frame.payload.len) { control(owner, ws::OP_CLOSE, "\x03\xf1"); return; }
        if payload.len == 0 && frame.fin {
            if !message(owner, frame.payload, fragment == ws::OP_BINARY) { return; }
        } else {
            payload.append(frame.payload[..]);
            if !frame.fin { continue; }
            if !message(owner, payload, fragment == ws::OP_BINARY) { return; }
            payload.clear();
        }
        fragment = 0;
    }
}

thread_fn read_client(socket: i64, owner: i64, secret: u8[]) {
    defer agent::post(agent::Event { kind: DISCONNECTED, owner: owner, .. });
    var buffered: u8[>..] = [];
    if !net::set_timeout(socket, 10000, 5000) || !handshake(socket, secret, buffered) { return; }
    agent::post(agent::Event { kind: OPENED, owner: owner, .. });
    receive(socket, owner, buffered);
}

thread_fn accept_loop(listener: i64) {
    loop {
        let socket = net::accept(listener, -1);
        if socket < 0 {
            agent::post(agent::Event { kind: agent::CLOSED, .. });
            return;
        }
        if socket > 0 { agent::post(agent::Event { kind: ACCEPTED, owner: socket, .. }); }
    }
}
