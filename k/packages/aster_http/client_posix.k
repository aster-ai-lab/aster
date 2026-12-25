// HTTP/1.1, certificate validation, cancellation and SSE via K stdlib.
namespace agent_http;

import std;
import time;
import sync;
import net;
import http.client;

const DIAL_FAILED = -2;

type Stream = http::Stream;

fn reset_stream(s: Stream&) { http::reset_stream(s); }
fn stream_close(s: Stream&) { http::stream_close(s); }
fn stream_read(s: Stream&, dst: u8[:], timeout: i32) -> i64 { return http::stream_read(s, dst, timeout); }
fn stream_status(s: const Stream&) -> i64 { return http::stream_status(s); }
fn resolve(host: const u8[:], raw: u8[>..]&) -> bool { return net::resolve(host, raw); }

fn request(req: const http::Request&, response: http::Response&, error: u8[>..]&) -> bool {
    return http::request(req, response, error);
}

fn open_request(req: const http::Request&, token: sync::CancelToken, stream: Stream&, raw: u8[>..]&) -> i64 {
    var target = http::ParsedUrl { .. };
    if !http::parse_url(req.url, target) { return -1; }
    let deadline = time::monotonic_ns() + (req.timeout_ms as i64) * 1000000;
    let fd = sync::cancel_token_poll_fd(token);
    var headers = http::ParsedHeaders { .. };
    var detail: u8[>..] = [];
    let allowed = req.allow_private;
    let state = http::connect_and_exchange_headers(req, req.method, target, req.body, false, deadline, token, fd, 0, stream.sock, stream.tls_conn, stream.is_tls, headers, raw, stream.raw_buf, detail) { ip => http::is_ip_allowed(ip, allowed) };
    if state != 1 {
        if find(detail[..], "blocked by policy") >= 0 { return -1; }
        if starts_with(detail, "failed to connect to ") || starts_with(detail, "DNS resolution failed for ") { return DIAL_FAILED; }
        if state < 0 || find(detail[..], "denied") >= 0 || find(detail[..], "certificate") >= 0 { return -1; }
        return 0;
    }
    stream.status = headers.status;
    stream.content_length = headers.content_length;
    stream.chunked = headers.chunked;
    stream.eof = headers.content_length == 0;
    stream.cancel = sync::cancel_token_clone(token);
    stream.cancel_fd = fd;
    return headers.status;
}
