// HTTP/1.1, certificate validation, cancellation, SSE, and keep-alive connection pooling via K stdlib.
namespace agent_http;

import std;
import time;
import sync;
import net;
import tls;
import http.client;

const DIAL_FAILED = -2;
const POOL_CAP = 8;
const POOL_TTL_NS: i64 = 45000000000;

type Stream = http::Stream;

struct PooledConn {
    in_use: bool = false,
    idle: bool = false,
    sock: i64 = -1,
    tls_conn: tls::Conn = tls::Conn { .. },
    is_tls: bool = false,
    key: u8[..320] = "",
    last_ns: i64 = 0,
}

var pool_mu: sync::Mutex = sync::Mutex { .. };
var pool_ready: i64 = 0;
var pool_slots: PooledConn[POOL_CAP] = [PooledConn { .. }; POOL_CAP];

fn pool_lock() -> bool {
    if pool_ready == 0 {
        let m = sync::mutex_new();
        if m.h == 0 { return false; }
        pool_mu = m;
        pool_ready = 1;
    }
    sync::mutex_lock(pool_mu);
    return true;
}

fn pool_unlock() {
    if pool_ready != 0 { sync::mutex_unlock(pool_mu); }
}

fn close_raw(sock: i64, is_tls: bool, tc: tls::Conn) {
    if is_tls { tls::conn_close(tc, false); }
    if sock >= 0 { net::close(sock); }
}

fn make_pool_key(target: const http::ParsedUrl&, req: const http::Request&, out: u8[..320]&) -> bool {
    out.clear();
    if req.ca_file.len > 0 || req.cert_file.len > 0 || req.key_file.len > 0 || req.use_env_proxy { return false; }
    let key = str(if target.is_https { "S:" } else { "H:" }, target.host[..], ":", target.port,
        ":", if req.verify_tls { "1" } else { "0" }, ":", if req.allow_private { "1" } else { "0" });
    if key.len > out.cap { return false; }
    out.append(key[..]);
    return true;
}

fn pool_take(key: const u8[:], sock_out: i64&, tls_out: tls::Conn&, is_tls_out: bool&) -> bool {
    if !pool_lock() { return false; }
    defer pool_unlock();
    let now = time::monotonic_ns();
    for i in POOL_CAP {
        if !pool_slots[i].in_use || !pool_slots[i].idle { continue; }
        if now - pool_slots[i].last_ns > POOL_TTL_NS {
            close_raw(pool_slots[i].sock, pool_slots[i].is_tls, pool_slots[i].tls_conn);
            pool_slots[i] = PooledConn { .. };
            continue;
        }
        if pool_slots[i].key[..] == key {
            sock_out = pool_slots[i].sock;
            tls_out = pool_slots[i].tls_conn;
            is_tls_out = pool_slots[i].is_tls;
            pool_slots[i].idle = false;
            pool_slots[i].last_ns = now;
            return true;
        }
    }
    return false;
}

fn pool_register(sock: i64, is_tls: bool, tc: tls::Conn, key: const u8[:]) {
    if sock < 0 || key.len == 0 || !pool_lock() { return; }
    defer pool_unlock();
    let now = time::monotonic_ns();
    for i in POOL_CAP {
        if pool_slots[i].in_use && pool_slots[i].sock == sock {
            pool_slots[i].idle = false;
            pool_slots[i].tls_conn = tc;
            pool_slots[i].is_tls = is_tls;
            pool_slots[i].last_ns = now;
            return;
        }
    }
    var free_idx: i64 = -1;
    var oldest_idle: i64 = -1;
    var oldest_ns: i64 = now;
    for i in POOL_CAP {
        if !pool_slots[i].in_use { free_idx = i; break; }
        if pool_slots[i].idle && pool_slots[i].last_ns <= oldest_ns {
            oldest_ns = pool_slots[i].last_ns;
            oldest_idle = i;
        }
    }
    let idx = if free_idx >= 0 { free_idx } else { oldest_idle };
    if idx < 0 { return; }
    if pool_slots[idx].in_use && pool_slots[idx].idle {
        close_raw(pool_slots[idx].sock, pool_slots[idx].is_tls, pool_slots[idx].tls_conn);
    }
    var entry = PooledConn { in_use: true, idle: false, sock: sock, tls_conn: tc, is_tls: is_tls, last_ns: now, .. };
    entry.key.append(key[..min(key.len, entry.key.cap)]);
    pool_slots[idx] = entry;
}

fn pool_forget(sock: i64) {
    if sock < 0 || !pool_lock() { return; }
    defer pool_unlock();
    for i in POOL_CAP {
        if pool_slots[i].in_use && pool_slots[i].sock == sock {
            pool_slots[i] = PooledConn { .. };
            return;
        }
    }
}

fn pool_release(s: Stream&) -> bool {
    if s.sock < 0 || !s.eof || s.aborted || s.raw_pos != s.raw_buf.len { return false; }
    if !pool_lock() { return false; }
    defer pool_unlock();
    for i in POOL_CAP {
        if pool_slots[i].in_use && !pool_slots[i].idle && pool_slots[i].sock == s.sock {
            pool_slots[i].idle = true;
            pool_slots[i].tls_conn = s.tls_conn;
            pool_slots[i].last_ns = time::monotonic_ns();
            s.sock = -1;
            s.tls_conn = tls::Conn { .. };
            s.is_tls = false;
            if sync::cancel_token_valid(s.cancel) {
                sync::cancel_token_release(s.cancel);
                s.cancel = sync::CancelToken { .. };
            }
            s.cancel_fd = 0;
            return true;
        }
    }
    return false;
}

fn response_closes(raw_headers: const u8[:]) -> bool {
    let http10 = starts_with(raw_headers, "HTTP/1.0 ");
    var saw_keep_alive = false;
    var pos: i64 = 0;
    while pos < raw_headers.len {
        let crlf = http::find_crlf(raw_headers, pos);
        let end = if crlf >= 0 { crlf } else { raw_headers.len };
        let line = raw_headers[pos..end];
        pos = if crlf >= 0 { crlf + 2 } else { raw_headers.len };
        let colon = find(line, ":");
        if colon <= 0 { continue; }
        let name = trim(line[..colon]);
        if http::eq_ci(name, "Connection") {
            let val = line[colon + 1..];
            if http::contains_ci(val, "close") { return true; }
            if http::contains_ci(val, "keep-alive") { saw_keep_alive = true; }
        }
    }
    return http10 && !saw_keep_alive;
}

fn exchange_on_socket(req: const http::Request&, target: const http::ParsedUrl&, sock: i64, is_tls: bool, tc: tls::Conn,
                      deadline: i64, token: sync::CancelToken, fd: i64, headers: http::ParsedHeaders&,
                      raw: u8[>..]&, leftover: u8[>..]&, detail: u8[>..]&) -> i32 {
    headers = http::ParsedHeaders { .. };
    raw.clear();
    leftover.clear();
    var wire: u8[>..] = [];
    wire.append(req.method[..]);
    wire.push(' ');
    wire.append(target.path[..]);
    wire.append(" HTTP/1.1\r\nHost: ");
    wire.append(target.host_header[..]);
    wire.append("\r\nConnection: keep-alive\r\n");
    if !http::header_blob_has(req.headers[..], "User-Agent") {
        wire.append("User-Agent: klang-http/1.0\r\n");
    }
    http::append_custom_headers(wire, req.headers[..], false);
    if req.gzip_body && req.body.len > 0 && !http::header_blob_has(req.headers[..], "Content-Encoding") {
        wire.append("Content-Encoding: gzip\r\n");
    }
    if req.body.len > 0 || req.method[..] == "POST" || req.method[..] == "PUT" || req.method[..] == "PATCH" {
        format(wire, "Content-Length: ", req.body.len, "\r\n");
    }
    wire.append("\r\n");
    if req.body.len > 0 { wire.append(req.body[..]); }
    let wr = http::transport_write_all(sock, is_tls, tc, wire[..], deadline, token, fd, 0);
    if wr != 1 {
        if wr == -1 { detail.append("canceled"); return -1; }
        detail.append("HTTP write failed");
        return 0;
    }
    var rbuf: u8[>..] = [];
    while true {
        var hend = http::find_header_end(rbuf[..]);
        while hend < 0 {
            let wms = http::remaining_ms(deadline, 5000);
            if deadline > 0 && wms <= 0 { detail.append("HTTP response header timeout"); return 0; }
            let rn = http::transport_read_chunk(sock, is_tls, tc, rbuf, 8192, wms, token, fd, 0);
            if rn == -1 { detail.append("canceled"); return -1; }
            if rn == -3 {
                if deadline > 0 && http::remaining_ms(deadline, 1) <= 0 { detail.append("HTTP timeout"); return 0; }
                continue;
            }
            if rn <= 0 { detail.append("upstream closed connection before response headers"); return 0; }
            hend = http::find_header_end(rbuf[..]);
            if rbuf.len > 65536 && hend < 0 { detail.append("HTTP response headers too large"); return 0; }
        }
        if !http::parse_response_headers(rbuf[..hend], headers) { detail.append("malformed HTTP response"); return 0; }
        if headers.status >= 100 && headers.status < 200 && headers.status != 101 {
            var rem: u8[>..] = [];
            if hend < rbuf.len { rem.append(rbuf[hend..]); }
            rbuf.clear();
            rbuf.append(rem[..]);
            continue;
        }
        raw.append(rbuf[..hend]);
        if hend < rbuf.len { leftover.append(rbuf[hend..]); }
        return 1;
    }
    return 0;
}

fn reset_stream(s: Stream&) { http::reset_stream(s); }
fn stream_close(s: Stream&) {
    if pool_release(s) { return; }
    pool_forget(s.sock);
    http::stream_close(s);
}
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

    var key: u8[..320] = "";
    let poolable = make_pool_key(target, req, key);
    if poolable {
        var psock: i64 = -1;
        var ptc = tls::Conn { .. };
        var ptls = false;
        if pool_take(key[..], psock, ptc, ptls) {
            let st = exchange_on_socket(req, target, psock, ptls, ptc, deadline, token, fd, headers, raw, stream.raw_buf, detail);
            if st == 1 {
                stream.sock = psock;
                stream.tls_conn = ptc;
                stream.is_tls = ptls;
                stream.status = headers.status;
                stream.content_length = headers.content_length;
                stream.chunked = headers.chunked;
                stream.eof = headers.content_length == 0;
                stream.cancel = sync::cancel_token_clone(token);
                stream.cancel_fd = fd;
                if response_closes(raw[..]) || (!headers.chunked && headers.content_length < 0) {
                    pool_forget(psock);
                }
                return headers.status;
            }
            pool_forget(psock);
            close_raw(psock, ptls, ptc);
            stream.raw_buf.clear();
            raw.clear();
            detail.clear();
            if st == -1 { return 0; }
        }
        // Dial a fresh keep-alive connection.
        let c_ms = http::remaining_ms(deadline, req.connect_timeout_ms);
        if deadline > 0 && c_ms <= 0 { return 0; }
        let sock = http::open_checked_socket(target.host[..], target.port, c_ms, fd, detail) { ip => http::is_ip_allowed(ip, allowed) };
        if sock <= 0 {
            if find(detail[..], "blocked by policy") >= 0 { return -1; }
            if starts_with(detail, "failed to connect to ") || starts_with(detail, "DNS resolution failed for ") { return DIAL_FAILED; }
            if sync::cancel_token_is_canceled(token) { return 0; }
            return if find(detail[..], "denied") >= 0 { -1 } else { 0 };
        }
        var tc = tls::Conn { .. };
        var is_tls = false;
        if target.is_https {
            tc = tls::client_open(sock, target.host[..], "", "", "", req.verify_tls);
            if !tls::conn_valid(tc) { net::close_abort(sock); return 0; }
            let hms = http::remaining_ms(deadline, req.connect_timeout_ms);
            if deadline > 0 && hms <= 0 { tls::conn_close(tc, true); net::close_abort(sock); return 0; }
            let hr = tls::handshake(tc, hms, fd, 0);
            if hr != 1 {
                tls::last_error(tc, detail);
                tls::conn_close(tc, true);
                net::close_abort(sock);
                if hr < 0 || find(detail[..], "certificate") >= 0 { return -1; }
                return 0;
            }
            is_tls = true;
        }
        let st = exchange_on_socket(req, target, sock, is_tls, tc, deadline, token, fd, headers, raw, stream.raw_buf, detail);
        if st != 1 {
            if is_tls { tls::conn_close(tc, true); }
            net::close_abort(sock);
            return if st < 0 { -1 } else { 0 };
        }
        stream.sock = sock;
        stream.tls_conn = tc;
        stream.is_tls = is_tls;
        stream.status = headers.status;
        stream.content_length = headers.content_length;
        stream.chunked = headers.chunked;
        stream.eof = headers.content_length == 0;
        stream.cancel = sync::cancel_token_clone(token);
        stream.cancel_fd = fd;
        if !response_closes(raw[..]) && (headers.chunked || headers.content_length >= 0) {
            pool_register(sock, is_tls, tc, key[..]);
        }
        return headers.status;
    }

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
