// MCP Streamable HTTP and the older same-origin endpoint event handshake.
// HTTP credentials stay on the configured origin. JSON-RPC ids, deadlines,
// size limits and cancellation apply to JSON and SSE replies alike.
namespace bridge_http;
import std;
import aster_http;
import json;
import sync;
import http.client;
import .retry;
import .connectors;
import .value;

const MAX_BODY = 4194304;
const MAX_FEED = 8388608;

root struct Feed {
    bytes: u8[>..] = [],
    read: i64 = 0,
}

fn remaining(until: i64) -> i32 {
    return clamp((until - clock_ns()) / 1000000, 0, 3600000) as i32;
}

fn header(raw: const u8[:], name: const u8[:]) -> const u8[:] {
    for line in split(raw, '\n') {
        let key, val, found = split_once(line, ':');
        if found && http::eq_ci(key, name) { return trim(val); }
    }
    return "";
}

fn same_origin(url: const u8[:], location: const u8[:], out: u8[>..]&) -> bool {
    var source = http::ParsedUrl { .. };
    var peer = http::ParsedUrl { .. };
    if !http::parse_url(url, source) || location.len > 2048 || !http::resolve_redirect_url(source, location, out) ||
        !connector::target(out) || !http::parse_url(out, peer) { return false; }
    return peer.is_https == source.is_https && peer.port == source.port && http::eq_ci(peer.host, source.host);
}

fn token_ok(s: const u8[:]) -> bool {
    if s.len < 1 || s.len > 1024 { return false; }
    for c in s { if c < 33 || c > 126 { return false; } }
    return true;
}

fn open(method: const u8[:], url: const u8[:], headers: const u8[:], body: const u8[:], session: const u8[:],
        version: const u8[:], token: sync::CancelToken, until: i64, stream: agent_http::Stream&, received: u8[>..]&) -> i64 {
    let left = remaining(until);
    if left == 0 || !connector::target(url) || method.len > 16 || sync::cancel_token_is_canceled(token) { return -1; }
    var req = http::Request { allow_private: true, connect_timeout_ms: min(left, 5000), timeout_ms: left, max_response_bytes: MAX_FEED, .. };
    req.method.clear();
    req.method.append(method);
    req.url.append(url);
    req.headers.append(headers);
    if method == "POST" {
        req.headers.append("Content-Type: application/json\r\nAccept: application/json, text/event-stream\r\n");
        req.body.append(body);
    } else if method == "GET" { req.headers.append("Accept: text/event-stream\r\n"); }
    if session.len > 0 { format(req.headers, "Mcp-Session-Id: ", session, "\r\n"); }
    if version.len > 0 { format(req.headers, "MCP-Protocol-Version: ", version, "\r\n"); }
    return model::open_once(req, token, stream, received);
}

// Returns 1 for the requested object, 0 for a notification, -1 for an error.
fn packet(raw: const u8[:], id: i64, result: u8[>..]&) -> i64 {
    if raw.len == 0 || raw.len > MAX_BODY { return -1; }
    var fields: json::Node[>..] = [];
    var buf: u8[>..] = [];
    let obj, err = json::parse(raw, fields, buf);
    if err.len > 0 || value::text(obj, "jsonrpc") != "2.0" { return -1; }
    if !json::member(obj, "id") && value::text(obj, "method").len > 0 { return 0; }
    let response = json::member(obj, "result");
    if value::number(obj, "id", -1) != id || json::member(obj, "error") || !value::is_object(response) { return -1; }
    value::write(result, response);
    return 1;
}

fn receive(stream: agent_http::Stream&, feed: Feed&, until: i64, sse: bool, id: i64, result: u8[>..]&) -> bool {
    var buf: u8[8192] = [0; 8192];
    var kind: u8[>..] = [];
    var data: u8[>..] = [];
    var start = feed.read;
    while remaining(until) > 0 {
        if sse {
            while feed.read < feed.bytes.len {
                let index = feed.read;
                feed.read++;
                if feed.bytes[index] != '\n' { continue; }
                let line = trim(feed.bytes[start..index]);
                start = index + 1;
                if line.len == 0 {
                    if data.len > 0 {
                        if id == 0 {
                            if kind[..] != "endpoint" || data.len > 2048 { return false; }
                            result.append(data[..]);
                            return true;
                        }
                        let outcome = packet(data, id, result);
                        if outcome != 0 { return outcome == 1; }
                    }
                    kind.clear();
                    data.clear();
                } else if starts_with(line, "event:") {
                    if kind.len > 0 || line.len > 128 { return false; }
                    kind.append(trim(line[6..]));
                } else if starts_with(line, "data:") {
                    if data.len > 0 { data.push('\n'); }
                    data.append(trim(line[5..]));
                }
            }
        }
        let left = remaining(until);
        if left == 0 { return false; }
        let n = agent_http::stream_read(stream, buf[..], left);
        if n < 0 || n > MAX_FEED - feed.bytes.len { return false; }
        if n == 0 {
            if !sse { return packet(feed.bytes, id, result) == 1; }
            return id > 0 && data.len > 0 && packet(data, id, result) == 1;
        }
        feed.bytes.append(buf[..n]);
    }
    return false;
}

fn post(url: const u8[:], headers: const u8[:], token: sync::CancelToken, until: i64, session: u8[>..]&, version: const u8[:],
        body: const u8[:], id: i64, out: u8[>..]&) -> bool {
    var stream = agent_http::Stream { .. };
    var raw: u8[>..] = [];
    let status = open("POST", url, headers, body, session, version, token, until, stream, raw);
    if status <= 0 { return false; }
    defer agent_http::stream_close(stream);
    if status < 200 || status >= 300 { return false; }
    let sid = header(raw, "Mcp-Session-Id");
    if sid.len > 0 {
        if !token_ok(sid) || (session.len > 0 && session[..] != sid) { return false; }
        if session.len == 0 { session.append(sid); }
    }
    if id == 0 { return true; }
    let content, _, _ = split_once(header(raw, "Content-Type"), ';');
    let sse = http::eq_ci(trim(content), "text/event-stream");
    var feed = Feed { .. };
    return receive(stream, feed, until, sse, id, out);
}

fn protocol(raw: const u8[:]) -> u8[>..] {
    var table: json::Node[>..] = [];
    var buf: u8[>..] = [];
    let obj, err = json::parse(raw, table, buf);
    let version = value::text(obj, "protocolVersion");
    if err.len > 0 || version.len > 64 || !token_ok(version) { return str(""); }
    return str(version);
}

fn legacy(item: const connector::Declaration&, token: sync::CancelToken, until: i64, initial: const u8[:],
          ready: const u8[:], request: const u8[:], result: u8[>..]&) -> bool {
    var stream = agent_http::Stream { .. };
    var raw: u8[>..] = [];
    let status = open("GET", item.url, item.headers, "", "", "", token, until, stream, raw);
    if status <= 0 { return false; }
    defer agent_http::stream_close(stream);
    var feed = Feed { .. };
    var url: u8[>..] = [];
    var path: u8[>..] = [];
    var sid: u8[>..] = [];
    var welcome: u8[>..] = [];
    var ignored: u8[>..] = [];
    if status != 200 || !receive(stream, feed, until, true, 0, path) || !same_origin(item.url, path, url) ||
        !post(url, item.headers, token, until, sid, "", initial, 0, ignored) ||
        !receive(stream, feed, until, true, 1, welcome) || protocol(welcome).len == 0 { return false; }
    return post(url, item.headers, token, until, sid, "", ready, 0, ignored) &&
        post(url, item.headers, token, until, sid, "", request, 0, ignored) && receive(stream, feed, until, true, 2, result);
}

fn exchange(item: const connector::Declaration&, token: sync::CancelToken, timeout: i64, result: u8[>..]&,
            initial: const u8[:], ready: const u8[:], request: const u8[:]) -> bool {
    if timeout < 1 || timeout > 3600000 { return false; }
    let until = clock_ns() + timeout * 1000000;
    if item.legacy { return legacy(item, token, until, initial, ready, request, result); }
    var sid: u8[>..] = [];
    var welcome: u8[>..] = [];
    var ignored: u8[>..] = [];
    if !post(item.url, item.headers, token, until, sid, "", initial, 1, welcome) { return false; }
    let version = protocol(welcome);
    defer {
        if sid.len > 0 {
            var finish = agent_http::Stream { .. };
            var raw: u8[>..] = [];
            let stop = min(until, clock_ns() + 1000000000);
            if open("DELETE", item.url, item.headers, "", sid, version, token, stop, finish, raw) > 0 { agent_http::stream_close(finish); }
        }
    }
    return version.len > 0 && post(item.url, item.headers, token, until, sid, version, ready, 0, ignored) &&
        post(item.url, item.headers, token, until, sid, version, request, 2, result);
}
