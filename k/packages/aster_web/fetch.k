// No configuration, model headers, proxy credentials or browser storage are
// available in this package. Validate the address again at connect time.
namespace web;
import std;
import aster_http;
import .resolve;
import .retry;
import time;
import os;
import sync;
import http.client;
import text.unicode;

const MAX_PAGE = 5242880;

// Only status and request-independent labels can cross the tool boundary.
// Never copy headers, proxy addresses, redirect locations or error bodies.
fn failure_kind(code: i64) -> const u8[:] {
    if code == -8 { return "challenge"; }
    if code == -7 { return "circuit_open"; }
    if code == -6 { return "browser"; }
    if code == -4 { return "timeout"; }
    if code == -5 { return "http_decode"; }
    if code == -3 { return "invalid_response"; }
    if code == -2 { return "network"; }
    if code == -1 || code == 401 || code == 403 { return "permission_denied"; }
    if code == 404 { return "not_found"; }
    if code == 429 { return "rate_limited"; }
    if code == 408 || code == 425 || code == 500 || code == 502 || code == 503 || code == 504 { return "http_unavailable"; }
    if code == 200 { return "parse"; }
    return "http_status";
}

fn transitory(kind: const u8[:]) -> bool {
    return kind == "challenge" || kind == "circuit_open" || kind == "timeout" || kind == "network" || kind == "http_unavailable" || kind == "rate_limited";
}

fn status_json(code: i64) -> u8[>..] {
    if code >= 100 && code < 600 { return str(code); }
    return str("null");
}

fn public_ip(ip: const u8[:]) -> bool {
    if !http::is_ip_allowed(ip, false) { return false; }
    if contains(ip, ':') {
        // Only route native unicast addresses. Exclude all transition,
        // mapped, documentation and translation mechanisms.
        if ip.len < 6 || (ip[0] != '2' && ip[0] != '3') || ip[4] != ':' || contains(ip, '.') || contains(ip, '%') { return false; }
        if starts_with(ip, "2002:") || starts_with(ip, "2001:0:") || starts_with(ip, "2001::") ||
           starts_with(ip, "2001:db8:") || starts_with(ip, "2001:0db8:") { return false; }
        return true;
    }
    var v: u8[4] = [0;4];
    if !http::parse_ipv4(ip, v) { return false; }
    if v[0] == 198 && (v[1] == 18 || v[1] == 19 || (v[1] == 51 && v[2] == 100)) { return false; }
    if v[0] == 192 && ((v[1] == 0 && (v[2] == 0 || v[2] == 2)) || (v[1] == 88 && v[2] == 99)) { return false; }
    return !(v[0] == 203 && v[1] == 0 && v[2] == 113);
}

fn public_url(raw: const u8[:]) -> bool {
    if raw.len > 2048 || contains(raw, '\\') || contains(raw, '#') || contains(raw, 0) { return false; }
    for c in raw { if c <= 32 || c == 127 { return false; } }
    var target = http::ParsedUrl { .. };
    if !http::parse_url(raw, target) || target.port != (if target.is_https { 443 } else { 80 }) { return false; }
    var host: u8[>..] = [];
    for c in target.host {
        if c < 33 || c > 126 { return false; }
        host.push(http::ascii_lower(c));
    }
    if contains(host[..], ':') { return public_ip(host); }
    if host.len > 253 || !contains(host[..], '.') { return false; }
    if ends_with(host[..], ".localhost") || ends_with(host[..], ".local") || ends_with(host[..], ".internal") ||
       ends_with(host[..], ".home.arpa") || ends_with(host[..], ".lan") { return false; }
    var numeric = true;
    for label in split(host[..], '.') {
        if label.len == 0 || label.len > 63 || label[0] == '-' || label[label.len - 1] == '-' { return false; }
        for c in label {
            if c >= '0' && c <= '9' { continue; }
            if c != '-' && (c < 'a' || c > 'z') { return false; }
            numeric = false;
        }
    }
    return !numeric || public_ip(host);
}

fn get(address: const u8[:], duration: i64, token: sync::CancelToken, out: u8[>..]&, proxy: const u8[:] = "") -> i64 {
    var delay: i64 = -1;
    return get_with_delay(address, duration, token, out, proxy, delay);
}

// Search endpoints can return a 2xx interstitial. Reading the body
// does not establish success: the provider parser must validate it.
fn read_search_body(status: i64, search: bool) -> bool {
    return status == 200 || (search && status >= 200 && status < 300);
}

fn get_with_delay(address: const u8[:], duration: i64, token: sync::CancelToken, out: u8[>..]&, proxy: const u8[:], delay: i64&, search: bool = false) -> i64 {
    delay = -1;
    if !public_url(address) || duration < 1 || duration > 120000 || sync::cancel_token_is_canceled(token) { return -1; }
    let started = clock_ns();
    var req = http::Request { connect_timeout_ms: min(duration, 8000) as i32, timeout_ms: duration as i32, max_response_bytes: MAX_PAGE, .. };
    req.url.append(address);
    req.headers.append("Accept: text/html, text/plain, application/json, application/rss+xml, application/xml;q=0.9, */*;q=0.1\r\nAccept-Encoding: identity\r\nUser-Agent: AsterCode/9.5 (workspace web tool)\r\n");
    var stream = agent_http::Stream { .. };
    defer agent_http::stream_close(stream);
    var headers: u8[>..] = [];
    if !start_with_headers(req, token, stream, headers, proxy) { return -2; }
    let status = agent_http::stream_status(stream);
    if !read_search_body(status, search) {
        delay = retry_delay(headers, time::wall_ns() / 1000000);
        return status;
    }
    if stream.content_length > MAX_PAGE { return -3; }
    var buf: u8[16384] = [0; 16384];
    loop {
        let left = duration - (clock_ns() - started) / 1000000;
        if left < 1 || sync::cancel_token_is_canceled(token) { return -4; }
        let n = agent_http::stream_read(stream, buf[..], left as i32);
        if n == 0 { break; }
        if n < 0 || n > MAX_PAGE - out.len { return -3; }
        out.append(buf[..n]);
    }
    if (stream.content_length >= 0 && stream.content_length != out.len) || out.len == 0 { return -3; }
    if !unicode::valid_utf8(out) || contains(out[..], 0) { return -5; }
    return status;
}
