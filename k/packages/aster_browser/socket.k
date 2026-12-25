namespace browser;
import std;
import aster_http;
import net.ws;
import http.client;
import os;
import time;
import base64;
import sync;
import text.unicode;
import .local;

type Socket = agent_http::Flow;
const LIMIT = 8388608;

fn upgraded(header: const u8[:], key: const u8[:]) -> bool {
    var fields = http::ParsedHeaders { .. };
    if !http::parse_response_headers(header, fields) || fields.status != 101 { return false; }
    var expected: u8[>..] = [];
    ws::accept_key(key, expected);
    var upgrade = false;
    var connection = false;
    var accepted = false;
    for line in split(header, '\n') {
        let name, body, valid = split_once(line, ':');
        if !valid { continue; }
        if http::eq_ci(name, "Upgrade") {
            if upgrade || !http::eq_ci(trim(body), "websocket") { return false; }
            upgrade = true;
        } else if http::eq_ci(name, "Connection") {
            for part in split(body, ',') { if http::eq_ci(trim(part), "upgrade") { connection = true; } }
        } else if http::eq_ci(name, "Sec-WebSocket-Accept") {
            if accepted || trim(body) != expected[..] { return false; }
            accepted = true;
        } else if http::eq_ci(name, "Sec-WebSocket-Extensions") || http::eq_ci(name, "Sec-WebSocket-Protocol") { return false; }
    }
    return upgrade && connection && accepted;
}

fn socket_read(sock: Socket&, token: sync::CancelToken, until: i64) -> bool {
    while !sync::cancel_token_is_canceled(token) {
        let wait = http::remaining_ms(until, 1000);
        if wait <= 0 { return false; }
        let n = agent_http::flow_receive(sock, token, wait);
        if n != -3 { return n > 0; }
    }
    return false;
}

fn socket_open(sock: Socket&, url: const http::ParsedUrl&, token: sync::CancelToken, until: i64) -> bool {
    if !agent_http::flow_open(sock, url, token, until, true, true, 5000) { return false; }
    var nonce: u8[16] = [0; 16];
    if !random_bytes(nonce[..]) { return false; }
    var key: u8[>..] = [];
    base64::encode(key, nonce[..]);
    let wire = str("GET ", url.path[..], " HTTP/1.1\r\nHost: ", url.host_header[..],
        "\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: ", key[..], "\r\n\r\n");
    if !agent_http::flow_send(sock, wire, token, until) { return false; }
    while sock.raw_buf.len <= 65536 && socket_read(sock, token, until) {
        let end = http::find_header_end(sock.raw_buf);
        if end < 0 { continue; }
        if end > 65536 || !upgraded(sock.raw_buf[..end], key) { return false; }
        sock.raw_pos = end;
        sock.status = 101;
        return true;
    }
    return false;
}

fn socket_send(sock: Socket&, payload: const u8[:], token: sync::CancelToken, until: i64, opcode: u8 = ws::OP_TEXT) -> bool {
    var mask: u8[4] = [0; 4];
    if payload.len > LIMIT || !random_bytes(mask[..]) || time::monotonic_ns() >= until { return false; }
    var wire: u8[>..] = [];
    ws::encode_frame(opcode, payload, true, true, mask, wire);
    return agent_http::flow_send(sock, wire, token, until);
}

fn socket_receive(sock: Socket&, token: sync::CancelToken, until: i64, message: u8[>..]&) -> bool {
    var started = false;
    var frame = ws::Frame { .. };
    while !sync::cancel_token_is_canceled(token) && time::monotonic_ns() < until {
        let status = ws::decode_frame(sock.raw_buf[sock.raw_pos..], LIMIT, frame);
        if status < 0 { return false; }
        if status == 0 {
            if sock.raw_pos > 0 {
                let tail = str(sock.raw_buf[sock.raw_pos..]);
                sock.raw_buf.clear();
                sock.raw_buf.append(tail[..]);
                sock.raw_pos = 0;
            }
            if sock.raw_buf.len > LIMIT + 14 || !socket_read(sock, token, until) { return false; }
            continue;
        }
        if frame.masked { return false; }
        sock.raw_pos += frame.consumed;
        if frame.opcode == ws::OP_PING {
            if !socket_send(sock, frame.payload, token, until, ws::OP_PONG) { return false; }
            continue;
        }
        if frame.opcode == ws::OP_PONG { continue; }
        if frame.opcode != (if started { ws::OP_CONT } else { ws::OP_TEXT }) || message.len + frame.payload.len > LIMIT { return false; }
        message.append(frame.payload[..]);
        if frame.fin { return unicode::valid_utf8(message); }
        started = true;
    }
    return false;
}

fn socket_close(sock: Socket&) {
    if sock.status == 101 {
        sock.eof = socket_send(sock, "", sync::cancel_token_none(), time::monotonic_ns() + 100000000, ws::OP_CLOSE);
    }
    agent_http::flow_close(sock);
}
