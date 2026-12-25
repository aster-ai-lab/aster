// Only synthetic-only DNS answers can trigger encrypted DNS fallback. Accept
// no mixed answers. All connections are pinned to prevalidated numeric hosts.
namespace web;
import std;
import aster_http;
import http.client;
import json;
import .pinned_posix;
import time;
import sync;
import .fetch;
import .proxy;

fn synthetic(ip: const u8[:]) -> bool {
    var parts: u8[4] = [0; 4];
    return http::parse_ipv4(ip, parts) && parts[0] == 198 && (parts[1] == 18 || parts[1] == 19);
}

fn decode_answers(raw: const u8[:], addresses: u8[>..]&) -> bool {
    var nodes: json::Node[>..] = [];
    var buf: u8[>..] = [];
    let root, err = json::parse(raw, nodes, buf);
    let status, ok = json::as_i64(json::member(root, "Status"));
    if err.len != 0 || !ok || status != 0 { return false; }
    let answers = json::member(root, "Answer");
    guard answers else { return false; }
    json::each(answers) { row =>
        let kind, is_num = json::as_i64(json::member(row, "type"));
        if is_num && (kind == 1 || kind == 28) {
            let ip, valid = json::as_string(json::member(row, "data"));
            if !valid || ip.len > 45 || contains(ip, 0) || contains(ip, '\n') || !public_ip(ip) { return false; }
            addresses.append(ip);
            addresses.push('\n');
        }
    }
    return addresses.len > 0;
}

fn resolve_checked(host: const u8[:], cancel: sync::CancelToken, deadline: i64, out: u8[>..]&) -> bool {
    var raw: u8[>..] = [];
    if !agent_http::resolve(host, raw) || raw.len == 0 { return false; }
    var translated = false;
    var direct = false;
    for ip in split(raw[..], '\n') {
        if ip.len == 0 { continue; }
        if synthetic(ip) { translated = true; }
        else if public_ip(ip) { direct = true; }
        else { return false; }
    }
    if direct && !translated { out.append(raw[..]); return true; }
    if direct || !translated || contains(host, ':') { return false; }
    var numeric = true;
    for c in host {
        if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') { numeric = false; break; }
    }
    if numeric { return false; }
    for endpoint in ["https://1.1.1.1/dns-query", "https://8.8.8.8/resolve", "https://223.5.5.5/resolve"] {
        let ms = http::remaining_ms(deadline, 3000);
        if ms < 1 || sync::cancel_token_is_canceled(cancel) { return false; }
        var req = http::Request { connect_timeout_ms: ms, timeout_ms: ms, max_response_bytes: 65536, .. };
        format(req.url, endpoint, "?name=", host, "&type=A");
        req.headers.append("Accept: application/dns-json\r\n");
        var s = agent_http::Stream { .. };
        // These fixed DNS gateways use numeric public IP literals.
        var response_headers: u8[>..] = [];
        if agent_http::open_request(req, cancel, s, response_headers) <= 0 { continue; }
        defer agent_http::stream_close(s);
        if s.status != 200 { continue; }
        var body: u8[>..] = [];
        let stop = min(deadline, time::monotonic_ns() + 3000000000);
        var buf: u8[4096] = [0; 4096];
        while body.len < 65536 {
            let left = http::remaining_ms(stop, 3000);
            if left <= 0 { break; }
            let n = agent_http::stream_read(s, buf[..], left);
            if n < 0 { break; }
            if n == 0 {
                var addresses: u8[>..] = [];
                if decode_answers(body, addresses) { out.append(addresses[..]); return true; }
                break;
            }
            body.append(buf[..n]);
        }
    }
    return false;
}

fn start(req: const http::Request&, cancel: sync::CancelToken, stream: agent_http::Stream&, proxy: const u8[:] = "") -> bool {
    var headers: u8[>..] = [];
    return start_with_headers(req, cancel, stream, headers, proxy);
}
