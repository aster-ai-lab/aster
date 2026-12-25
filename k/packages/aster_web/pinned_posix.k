namespace web;
import std;
import http.client;
import time;
import net;
import sync;
import tls;
import .fetch;
import .proxy;
import .resolve;

fn start_with_headers(req: const http::Request&, cancel: sync::CancelToken, stream: http::Stream&, headers: u8[>..]&, proxy: const u8[:] = "") -> bool {
    var target = http::ParsedUrl { .. };
    if !public_url(req.url) || !http::parse_url(req.url, target) { return false; }
    let deadline = time::monotonic_ns() + (req.timeout_ms as i64) * 1000000;
    stream.cancel = sync::cancel_token_clone(cancel);
    stream.cancel_fd = sync::cancel_token_poll_fd(cancel);
    if proxy.len > 0 {
        var relay = search_proxy::Endpoint { .. };
        if target.port != 443 || !target.is_https || !search_proxy::parse(proxy, relay) ||
            !search_proxy::tunnel(relay, target.host, deadline, stream) { return false; }
    } else {
        var ips: u8[>..] = [];
        if !resolve_checked(target.host, cancel, deadline, ips) { return false; }
        for ip in split(ips[..], '\n') {
            if ip.len == 0 { continue; }
            let ms = http::remaining_ms(deadline, req.connect_timeout_ms);
            if ms < 1 || !public_ip(ip) || sync::cancel_token_is_canceled(cancel) { return false; }
            stream.sock = net::connect_ip(ip, target.port, ms, stream.cancel_fd);
            if stream.sock > 0 { break; }
        }
    }
    if stream.sock <= 0 { return false; }
    if target.is_https {
        stream.tls_conn = tls::client_open(stream.sock, target.host[..], "", "", "", true);
        if !tls::conn_valid(stream.tls_conn) { return false; }
        stream.is_tls = true;
        let ms = http::remaining_ms(deadline, req.connect_timeout_ms);
        if ms < 1 || tls::handshake(stream.tls_conn, ms, stream.cancel_fd, 0) != 1 { return false; }
    }
    let wire = str("GET ", target.path[..], " HTTP/1.1\r\nHost: ", target.host_header[..], "\r\nConnection: close\r\n", req.headers[..], "\r\n");
    if http::transport_write_all(stream.sock, stream.is_tls, stream.tls_conn, wire[..], deadline, cancel, stream.cancel_fd, 0) != 1 { return false; }
    var raw: u8[>..] = [];
    var offset = 0;
    while raw.len < 65536 {
        let end = http::find_header_end(raw[offset..]);
        if end >= 0 {
            var parsed = http::ParsedHeaders { .. };
            if !http::parse_response_headers(raw[offset..offset + end], parsed) { return false; }
            offset += end;
            if parsed.status >= 100 && parsed.status < 200 && parsed.status != 101 { continue; }
            headers.append(raw[offset - end..offset]);
            stream.status = parsed.status;
            stream.chunked = parsed.chunked;
            stream.content_length = parsed.content_length;
            stream.raw_buf.append(raw[offset..]);
            return true;
        }
        let ms = http::remaining_ms(deadline, 5000);
        if ms <= 0 { return false; }
        let n = http::transport_read_chunk(stream.sock, stream.is_tls, stream.tls_conn, raw, 8192, ms, cancel, stream.cancel_fd, 0);
        if n <= 0 && n != -3 { return false; }
    }
    return false;
}
