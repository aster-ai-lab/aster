// Only local browser debugging origins, never remote account credentials.
namespace browser;
import std;
import json;
import http.client;
import sync;
import aster_http;
import aster_json;

fn local_url(raw: const u8[:], url: http::ParsedUrl&) -> bool {
    return !contains(raw, '@') && !contains(raw, '\\') && !contains(raw, '#') && !contains(raw, '?') &&
        http::parse_url(raw, url) && (http::eq_ci(url.host, "localhost") || agent_http::local_socket(url.host));
}

fn origin(raw: const u8[:]) -> bool {
    var url = http::ParsedUrl { .. };
    return raw.len <= 1984 && local_url(raw, url) && url.path[..] == "/";
}

fn debugger_url(raw: const u8[:], url: http::ParsedUrl&) -> bool {
    if !starts_with(raw, "ws://") && !starts_with(raw, "wss://") { return false; }
    let http_url = str("http", raw[2..]);
    return local_url(http_url, url) && starts_with(url.path[..], "/devtools/browser/") && url.path.len > 18;
}

fn discover(endpoint: const u8[:], token: sync::CancelToken, until: i64, url: http::ParsedUrl&) -> bool {
    let ms = http::remaining_ms(until, 5000);
    if ms <= 0 || sync::cancel_token_is_canceled(token) || !origin(endpoint) { return false; }
    var request = http::Request { timeout_ms: ms, connect_timeout_ms: ms, allow_private: true, .. };
    request.url.append(endpoint);
    if !ends_with(endpoint, "/") { request.url.push('/'); }
    request.url.append("json/version");
    var headers: u8[>..] = [];
    var stream = agent_http::Stream { .. };
    let status = agent_http::open_request(request, token, stream, headers);
    if status <= 0 { return false; }
    defer agent_http::stream_close(stream);
    if status != 200 { return false; }
    var response: u8[>..] = [];
    var chunk: u8[4096] = [0; 4096];
    loop {
        let wait = http::remaining_ms(until, 5000);
        if wait <= 0 || sync::cancel_token_is_canceled(token) { return false; }
        let n = agent_http::stream_read(stream, chunk[..], wait);
        if n < 0 || n + response.len > 65536 { return false; }
        if n == 0 { break; }
        response.append(chunk[..n]);
    }
    var nodes: json::Node[>..] = [];
    var bytes: u8[>..] = [];
    let version, err = json::parse(response, nodes, bytes);
    return err.len == 0 && debugger_url(value::text(version, "webSocketDebuggerUrl"), url);
}
