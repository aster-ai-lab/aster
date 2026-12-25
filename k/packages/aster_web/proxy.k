// Per-request proxies for the public search catalog. A proxy is never
// inherited by downloads, page fetches, model calls or credentialed traffic.
namespace search_proxy;
import std;
import net;
import sync;
import http.client;
import .markup;

struct Endpoint {
    host: u8[..253] = "",
    port: i32 = 0,
    socks: bool = false,
}

fn allowed(target: const u8[:]) -> bool {
    return target == "www.bing.com" || target == "en.wikipedia.org" || target == "search.brave.com" ||
        target == "www.so.com" || target == "www.sogou.com" || target == "html.duckduckgo.com";
}

fn parse(text: const u8[:], endpoint: Endpoint&) -> bool {
    let raw = trim(text);
    let socks = starts_with(raw, "socks5://");
    let address = if socks { raw[9..] } else if starts_with(raw, "http://") { raw[7..] } else { raw };
    if address.len < 3 || address.len > 262 { return false; }
    var colon = -1;
    for c,i in address {
        if c == ':' { colon = i; }
        else if !ascii::is_alnum(c) && !contains(".-[]", c) { return false; }
    }
    if colon < 1 || colon + 1 >= address.len { return false; }
    let host = address[..colon];
    let number = address[colon + 1..];
    if number.len > 5 { return false; }
    for c in number { if !ascii::is_digit(c) { return false; } }
    let port, valid = parse_int(number);
    if !valid || port < 1 || port > 65535 { return false; }
    if host[0] == '[' {
        if !ends_with(host, "]") || host.len < 4 || host.len > 47 || !contains(host, ':') { return false; }
        for c in host[1..host.len-1] {
            if !contains("abcdefABCDEF0123456789:.", c) { return false; }
        }
        endpoint.host.append(host[1..host.len-1]);
    } else {
        if host.len > 253 || contains(host, ':') || contains(host, '[') || contains(host, ']') { return false; }
        for label in split(host, '.') {
            if label.len < 1 || label.len > 63 || label[0] == '-' || label[label.len-1] == '-' { return false; }
        }
        endpoint.host.append(host);
    }
    endpoint.port = port as! i32;
    endpoint.socks = socks;
    return true;
}

fn send(stream: const http::Stream&, bytes: const u8[:], deadline: i64) -> bool {
    return http::transport_write_all(stream.sock, false, stream.tls_conn, bytes, deadline, stream.cancel, stream.cancel_fd, 0) == 1;
}

fn receive(stream: const http::Stream&, reply: u8[>..]&, count: i64, deadline: i64) -> bool {
    let end = reply.len + count;
    while reply.len < end {
        let left = http::remaining_ms(deadline, 5000);
        if left < 1 { return false; }
        let n = http::transport_read_chunk(stream.sock, false, stream.tls_conn, reply, end - reply.len, left, stream.cancel, stream.cancel_fd, 0);
        if n <= 0 && n != -3 { return false; }
    }
    return reply.len == end;
}

fn negotiate(stream: const http::Stream&, host: const u8[:], deadline: i64) -> bool {
    var handshake: u8[>..] = [];
    if !send(stream, "\x05\x01\x00", deadline) || !receive(stream, handshake, 2, deadline) || handshake[..] != "\x05\x00" { return false; }
    var request = str("\x05\x01\x00\x03");
    request.push(host.len as! u8);
    request.append(host);
    request.append("\x01\xbb");
    var reply: u8[>..] = [];
    if !send(stream, request, deadline) || !receive(stream, reply, 4, deadline) || reply[..3] != "\x05\x00\x00" { return false; }
    let kind = reply[3];
    if kind == 1 { return receive(stream, reply, 6, deadline); }
    if kind == 4 { return receive(stream, reply, 18, deadline); }
    if kind != 3 || !receive(stream, reply, 1, deadline) || reply[4] == 0 { return false; }
    let n: i64 = reply[4];
    return receive(stream, reply, n + 2, deadline);
}

fn tunnel(endpoint: const Endpoint&, host: const u8[:], deadline: i64, stream: http::Stream&) -> bool {
    if !allowed(host) || sync::cancel_token_is_canceled(stream.cancel) || endpoint.port < 1 { return false; }
    let ms = http::remaining_ms(deadline, 5000);
    if ms < 1 { return false; }
    stream.sock = net::connect_tcp(endpoint.host, endpoint.port, ms);
    if stream.sock <= 0 { return false; }
    if endpoint.socks { return negotiate(stream, host, deadline); }
    let request = str("CONNECT ", host, ":443 HTTP/1.1\r\nHost: ", host, ":443\r\n\r\n");
    if !send(stream, request, deadline) { return false; }
    var reply: u8[>..] = [];
    while reply.len < 16384 {
        let left = http::remaining_ms(deadline, 5000);
        if left < 1 { return false; }
        let n = http::transport_read_chunk(stream.sock, false, stream.tls_conn, reply, min(4096,16384-reply.len), left, stream.cancel, stream.cancel_fd, 0);
        if n <= 0 && n != -3 { return false; }
        let end = http::find_header_end(reply);
        if end >= 0 {
            var response = http::ParsedHeaders { .. };
            return end == reply.len && http::parse_response_headers(reply, response) && response.status == 200;
        }
    }
    return false;
}
