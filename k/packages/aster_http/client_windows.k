// HTTP for the Windows targets of K 0.9.2. Use the OS certificate store,
// endpoint identity and TLS implementation, with no automatic redirects,
// ambient authentication, cookie store or implicit system proxy.
namespace agent_http;

import std;
import http.client;
import time;
import ffi;
import sync;
import aster_os;
import .win_async;
import .win_dns;

const DIAL_FAILED = -2;

struct Stream {
    session: u64 = 0,
    connection: u64 = 0,
    request: u64 = 0,
    context: u64 = 0,
    cancel: sync::CancelToken = sync::CancelToken { .. },
    status: i32 = 0,
    content_length: i64 = -1,
    chunked: bool = false,
    body_read: i64 = 0,
    eof: bool = false,
    aborted: bool = false,
    worker: i64 = -1,
    stop: sync::CancelToken = sync::CancelToken { .. },
}

extern "winhttp" {
    fn WinHttpOpen(agent: u64, access: u32, proxy: u64, bypass: u64, flags: u32) -> u64;
    fn WinHttpSetTimeouts(handle: u64, resolve: i32, connect: i32, send: i32, receive: i32) -> i32;
    fn WinHttpConnect(session: u64, host: u64, port: u16, reserved: u32) -> u64;
    fn WinHttpOpenRequest(conn: u64, verb: u64, path: u64, version: u64, referrer: u64, types: u64, flags: u32) -> u64;
    fn WinHttpSendRequest(request: u64, headers: u64, length: u32, body: u64, bytes: u32, total: u32, context: u64) -> i32;
    fn WinHttpReceiveResponse(request: u64, reserved: u64) -> i32;
    fn WinHttpQueryOption(request: u64, option: u32, value: u32&, bytes: u32&) -> i32;
    fn WinHttpQueryHeaders(request: u64, info: u32, name: u64, buffer: u64, bytes: u32&, index: u64) -> i32;
    fn WinHttpReadData(request: u64, buffer: u64, count: u32, read: u64) -> i32;
}

fn stream_status(stream: const Stream&) -> i64 { return stream.status; }

fn stream_close(stream: Stream&) {
    if stream.worker >= 0 { sync::cancel_token_cancel(stream.stop); }
    if stream.request != 0 { win_http::WinHttpCloseHandle(stream.request); }
    if stream.connection != 0 { win_http::WinHttpCloseHandle(stream.connection); }
    if stream.session != 0 { win_http::WinHttpCloseHandle(stream.session); }
    if stream.worker >= 0 { thread_wait(stream.worker); }
    stream.worker = -1;
    sync::cancel_token_release(stream.stop);
    sync::cancel_token_release(stream.cancel);
    stream.request = 0;
    stream.context = 0;
    stream.connection = 0;
    stream.session = 0;
    stream.aborted = true;
}

fn reset_stream(stream: Stream&) {
    stream_close(stream);
    stream = Stream { .. };
}

fn stream_read(stream: Stream&, dst: u8[:], timeout: i32) -> i64 {
    if stream.aborted || sync::cancel_token_is_canceled(stream.cancel) || timeout < 1 { return -1; }
    if stream.eof || dst.len == 0 { return 0; }
    if stream.request == 0 || stream.context == 0 { return -2; }
    let limit = min(win_http::BUFFER, dst.len);
    let deadline = time::monotonic_ns() + (timeout as i64) * 1000000;
    let data = stream.context + win_http::PREFIX;
    if WinHttpReadData(stream.request, data, limit as u32, 0) == 0 ||
        !win_http::await_status(stream.context, win_http::READ_COMPLETE, stream.cancel, deadline) {
        stream.aborted = true;
        return -1;
    }
    let count = ffi::load_u32(stream.context + 12) as i64;
    if count > limit || (stream.content_length >= 0 && stream.body_read + count > stream.content_length) { return -2; }
    if count > 0 {
        let bytes = ffi::bytes(data, count);
        if bytes.len != count { return -2; }
        for byte, i in bytes { dst[i] = byte; }
        stream.body_read += count;
    }
    if count == 0 && stream.content_length >= 0 && stream.body_read != stream.content_length { return -2; }
    stream.eof = count == 0 || stream.content_length == stream.body_read;
    return count;
}

fn response_headers(request: u64, raw: u8[>..]&, headers: http::ParsedHeaders&) -> bool {
    var n: u32 = 0;
    WinHttpQueryHeaders(request, 22, 0, 0, n, 0);
    if n == 0 || n > 131074 || n % 2 != 0 { return false; }
    let buf = ffi::alloc(n);
    if buf == 0 { return false; }
    defer ffi::free(buf);
    if WinHttpQueryHeaders(request, 22, 0, buf, n, 0) == 0 || n == 0 || n > 131072 || n % 2 != 0 { return false; }
    // WinHTTP exposes headers as Latin-1 code points widened to UTF-16.
    for i in (n as i64) / 2 {
        let word = buf + ((2 * i) as u64);
        let first = ffi::load_u8(word);
        if first == 0 || ffi::load_u8(word + 1) != 0 { return false; }
        raw.push(first);
    }
    return http::parse_response_headers(raw, headers) && headers.status >= 200 &&
        !(headers.chunked && headers.content_length >= 0);
}

fn open_at(req: const http::Request&, target: const http::ParsedUrl&, pinned: const u8[:], proxy: const u8[:],
           token: sync::CancelToken, stream: Stream&, raw: u8[>..]&) -> i64 {
    if stream.session != 0 || sync::cancel_token_is_canceled(token) || !req.verify_tls || req.gzip_body ||
        req.cert_file.len != 0 || req.key_file.len != 0 || req.ca_file.len != 0 || req.use_env_proxy ||
        req.follow_redirects || req.timeout_ms < 1 || req.connect_timeout_ms < 1 || target.port <= 0 || target.port > 65535 ||
        contains(req.url[..], 0) || contains(req.method[..], 0) || contains(req.headers[..], 0) ||
        (pinned.len == 0 && proxy.len == 0) || (pinned.len > 0 && proxy.len > 0) { return -1; }
    let deadline = time::monotonic_ns() + (req.timeout_ms as i64) * 1000000;
    let relay = duplex::wide(proxy);
    let proxy_addr: u64 = if proxy.len > 0 { ffi::slice_ptr(relay) } else { 0 };
    stream.session = WinHttpOpen(0, if proxy.len == 0 { 1 } else { 3 }, proxy_addr, 0, 0x10000000);
    if stream.session == 0 { return -1; }
    var handed_off = false;
    defer { if !handed_off { stream_close(stream); } }
    let ms = min(req.connect_timeout_ms, req.timeout_ms);
    if WinHttpSetTimeouts(stream.session, ms, ms, req.timeout_ms, req.timeout_ms) == 0 { return -1; }
    if target.is_https && !win_http::option(stream.session, 84, 0x2800) && !win_http::option(stream.session, 84, 0x800) { return -1; }
    let host = duplex::wide(target.host);
    stream.connection = WinHttpConnect(stream.session, ffi::slice_ptr(host), target.port as u16, 0);
    if stream.connection == 0 { return 0; }
    let path = duplex::wide(target.path);
    let verb = duplex::wide(req.method);
    stream.request = WinHttpOpenRequest(stream.connection, ffi::slice_ptr(verb), ffi::slice_ptr(path), 0, 0, 0,
        if target.is_https { 0x00800040 } else { 0x40 });
    let request = stream.request;
    if request == 0 || !win_http::option(request, 63, 7) || !win_http::option(request, 88, 0) { return -1; }
    // A host name must resolve only once. Keep the original host in the
    // connection for SNI/verification and deny systems without address pinning.
    let address = duplex::wide(pinned);
    if pinned.len > 0 && target.host[..] != pinned &&
        win_http::WinHttpSetOption(request, 165, ffi::slice_ptr(address), (address.len - 2) as u32) == 0 { return -1; }
    var clean: u8[>..] = [];
    http::append_custom_headers(clean, req.headers, false);
    let headers = duplex::wide(clean);
    let context = win_http::attach(request, req.body, headers);
    if context == 0 { return -1; }
    stream.context = context;
    let size = req.body.len as u32;
    let payload = context + win_http::PAYLOAD;
    let start: u64 = if size == 0 { 0 } else { payload };
    if WinHttpSendRequest(request, payload + size, (headers.len / 2 - 1) as u32, start, size, size, context) == 0 ||
        !win_http::await_status(context, win_http::SEND_COMPLETE, token, deadline) ||
        WinHttpReceiveResponse(request, 0) == 0 ||
        !win_http::await_status(context, win_http::HEADERS_AVAILABLE, token, deadline) {
        let error = ffi::load_u32(context + 16);
        if error == 12029 || error == 12007 { return DIAL_FAILED; }
        if error == 12175 || error == 12037 || error == 12038 || error == 12045 || sync::cancel_token_is_canceled(token) { return -1; }
        return 0;
    }
    // WinHTTP can expose a rejected CONNECT as an ordinary response. Only
    // hand off HTTPS proxy traffic after the tunnel has negotiated TLS.
    if proxy.len > 0 && target.is_https {
        var flags: u32 = 0;
        var size: u32 = 4;
        if WinHttpQueryOption(request, 31, flags, size) == 0 || size != 4 || (flags & 1) == 0 { return -1; }
    }
    var parsed = http::ParsedHeaders { .. };
    if !response_headers(request, raw, parsed) { return -1; }
    stream.status = parsed.status;
    stream.content_length = parsed.content_length;
    stream.chunked = parsed.chunked;
    stream.eof = parsed.content_length == 0;
    stream.cancel = sync::cancel_token_clone(token);
    handed_off = true;
    return stream.status;
}

fn open_request(req: const http::Request&, token: sync::CancelToken, stream: Stream&, raw: u8[>..]&) -> i64 {
    var target = http::ParsedUrl { .. };
    if !http::parse_url(req.url, target) || sync::cancel_token_is_canceled(token) { return -1; }
    var pin: u8[>..] = [];
    if !approved(target.host, req.allow_private, pin) { return -1; }
    return open_at(req, target, pin, "", token, stream, raw);
}

fn request(req: const http::Request&, response: http::Response&, error: u8[>..]&) -> bool {
    var stream = Stream { .. };
    defer stream_close(stream);
    let end = time::monotonic_ns() + (req.timeout_ms as i64) * 1000000;
    if open_request(req, sync::cancel_token_none(), stream, response.headers_raw) <= 0 { return false; }
    response.status = stream.status;
    response.content_length = stream.content_length;
    if stream.content_length > req.max_response_bytes { return false; }
    var buf: u8[16384] = [0; 16384];
    loop {
        let left = http::remaining_ms(end, req.timeout_ms);
        if left < 1 { return false; }
        let n = stream_read(stream, buf[..], left);
        if n == 0 { return true; }
        if n < 0 || response.body.len + n > req.max_response_bytes { return false; }
        response.body.append(buf[..n]);
    }
}
