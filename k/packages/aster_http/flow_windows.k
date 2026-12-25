// WinHTTP owns ordinary HTTP requests. A browser upgrade and a Connect
// bidirectional upload need concurrent read/write access to the same TCP
// connection. K 0.9.2 implements net::connect_tcp on Windows, but its
// net::connect_ip, net::poll_multi and tls::client_open are stubs there.
namespace agent_http;
import std;
import http.client;
import net;
import sync;
import time;
import .win_dns;
import .schannel;

root struct Flow {
    sock: i64 = -1,
    secure: Secure = Secure { .. },
    cancel: sync::CancelToken = sync::CancelToken { .. },
    status: i32 = 0,
    content_length: i64 = -1,
    chunked: bool = false,
    separator: bool = false,
    remaining: i64 = 0,
    eof: bool = false,
    aborted: bool = false,
    raw_buf: u8[>..] = [],
    raw_pos: i64 = 0,
    encrypted: u8[>..] = [],
}

fn flow_open(flow: Flow&, target: const http::ParsedUrl&, token: sync::CancelToken, deadline: i64,
             local: bool, private: bool, timeout: i32) -> bool {
    if sync::cancel_token_is_canceled(token) { return false; }
    var ips: u8[>..] = [];
    if !resolve(target.host, ips) { return false; }
    for address in split(ips[..], '\n') {
        if address.len == 0 { continue; }
        if local && !local_socket(address) { return false; }
        if !http::is_ip_allowed(address, private) { return false; }
        let wait = http::remaining_ms(deadline, min(timeout, 5000));
        if wait <= 0 || sync::cancel_token_is_canceled(token) { return false; }
        flow.sock = net::connect_tcp(address, target.port, wait);
        if flow.sock > 0 { break; }
    }
    if flow.sock <= 0 || !net::set_timeout(flow.sock, 1000, 1000) { return false; }
    flow.cancel = sync::cancel_token_clone(token);
    if !target.is_https { return true; }
    return secure_open(flow.secure, target.host) &&
        handshake(flow.secure, flow.sock, flow.encrypted, token, deadline);
}

fn flow_close(flow: Flow&) {
    secure_close(flow.secure);
    if flow.sock > 0 {
        net::close(flow.sock);
        flow.sock = -1;
    }
    sync::cancel_token_release(flow.cancel);
}

fn tcp_send(sock: i64, data: const u8[:], token: sync::CancelToken, until: i64) -> bool {
    var pos = 0;
    while pos < data.len {
        if time::monotonic_ns() >= until || sync::cancel_token_is_canceled(token) { return false; }
        let count = net::write_some(sock, data[pos..]);
        if count <= 0 { return false; }
        pos += count;
    }
    return true;
}

fn tcp_read(sock: i64, out: u8[>..]&, token: sync::CancelToken, until: i64) -> i64 {
    while !sync::cancel_token_is_canceled(token) {
        let ms = http::remaining_ms(until, 100);
        if ms <= 0 { return -3; }
        let ready = net::poll_read(sock, ms);
        if ready == 0 { continue; }
        if ready < 0 { return -2; }
        let count = net::read_some(sock, out, 16384);
        if count == -2 { continue; }
        return count;
    }
    return -1;
}

fn flow_send(flow: Flow&, data: const u8[:], token: sync::CancelToken, until: i64) -> bool {
    if !flow.secure.valid { return tcp_send(flow.sock, data, token, until); }
    var pos = 0;
    while pos < data.len {
        let end = min(pos + flow.secure.maximum, data.len);
        if end <= pos || !secure_send(flow.secure, flow.sock, data[pos..end], token, until) { return false; }
        pos = end;
    }
    return true;
}

fn flow_receive(flow: Flow&, token: sync::CancelToken, wait: i32) -> i64 {
    let until = time::monotonic_ns() + (wait as i64) * 1000000;
    if !flow.secure.valid { return tcp_read(flow.sock, flow.raw_buf, token, until); }
    return secure_read(flow.secure, flow.sock, flow.encrypted, flow.raw_buf, token, until);
}

fn duplex_read(flow: Flow&, dest: u8[:], wait: i32) -> i64 {
    let until = time::monotonic_ns() + (wait as i64) * 1000000;
    while !flow.eof && !sync::cancel_token_is_canceled(flow.cancel) {
        let available = flow.raw_buf.len - flow.raw_pos;
        if flow.chunked && flow.separator && available >= 2 {
            if flow.raw_buf[flow.raw_pos..flow.raw_pos+2] != "\r\n" { return -2; }
            flow.raw_pos += 2;
            flow.separator = false;
            continue;
        }
        if flow.chunked && !flow.separator && flow.remaining == 0 {
            let end = http::find_crlf(flow.raw_buf, flow.raw_pos);
            if end < 0 && available > 8192 { return -2; }
            if end >= 0 {
                if !http::parse_hex_chunk_size(flow.raw_buf[flow.raw_pos..end], flow.remaining) { return -2; }
                flow.raw_pos = end + 2;
                flow.eof = flow.remaining == 0;
                continue;
            }
        }
        if available > 0 && (!flow.chunked || flow.remaining > 0) {
            let left = if flow.chunked { flow.remaining } else if flow.content_length >= 0 { flow.content_length } else { available };
            let count = min(dest.len, min(left, available));
            for i in count { dest[i] = flow.raw_buf[flow.raw_pos+i]; }
            flow.raw_pos += count;
            if flow.chunked {
                flow.remaining -= count;
                flow.separator = flow.remaining == 0;
            } else if flow.content_length >= 0 {
                flow.content_length -= count;
                flow.eof = flow.content_length == 0;
            }
            return count;
        }
        let ms = http::remaining_ms(until, wait);
        if ms <= 0 { return -3; }
        if flow.raw_pos > 0 {
            let tail = str(flow.raw_buf[flow.raw_pos..]);
            flow.raw_buf.clear();
            flow.raw_buf.append(tail[..]);
            flow.raw_pos = 0;
        }
        let n = flow_receive(flow, flow.cancel, ms);
        if n == 0 && (flow.chunked || flow.content_length > 0) { return -2; }
        if n <= 0 { return n; }
    }
    return if flow.eof { 0 } else { -1 };
}
