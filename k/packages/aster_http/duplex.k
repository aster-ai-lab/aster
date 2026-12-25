// A CONNECT-protocol RPC uses an ordinary POST. Keep its chunked request
// open while reading the framed response, so the peer can request metadata.
// Resolution and verified TLS share the same transport as local WebSockets.
namespace agent_http;
import std;
import http.client;
import sync;
import time;

fn local_socket(host: const u8[:]) -> bool {
    if host == "::1" || host == "0:0:0:0:0:0:0:1" { return true; }
    var address: u8[4] = [0; 4];
    return http::parse_ipv4(host, address) && address[0] == 127;
}

fn upload_chunk(out: u8[>..]&, payload: const u8[:]) {
    let hex = "0123456789abcdef";
    var offset = 60;
    while offset > 0 && (payload.len >> offset) == 0 { offset -= 4; }
    loop {
        out.push(hex[(payload.len >> offset) & 15]);
        if offset == 0 { break; }
        offset -= 4;
    }
    out.append("\r\n");
    out.append(payload);
    out.append("\r\n");
}

fn duplex_send(stream: Flow&, payload: const u8[:], deadline: i64) -> bool {
    if stream.sock <= 0 || stream.aborted || time::monotonic_ns() >= deadline { return false; }
    var wire: u8[>..] = [];
    upload_chunk(wire, payload);
    return flow_send(stream, wire, stream.cancel, deadline);
}

fn direct_post(req: const http::Request&, token: sync::CancelToken, stream: Flow&, duplex: bool,
        response: u8[>..]&, deadline: i64) -> i64 {
    var target = http::ParsedUrl { .. };
    if !http::parse_url(req.url, target) || req.method[..] != "POST" || req.timeout_ms <= 0 || !req.verify_tls ||
        req.use_env_proxy || req.gzip_body || sync::cancel_token_is_canceled(token) || http::header_blob_has(req.headers, "transfer-encoding") { return -1; }
    if req.ca_file.len + req.cert_file.len + req.key_file.len > 0 { return -1; }
    var handed_off = false;
    defer { if !handed_off { stream.eof = true; flow_close(stream); } }
    if !flow_open(stream, target, token, deadline, false, req.allow_private, min(req.timeout_ms, req.connect_timeout_ms)) { return -1; }
    var wire = str("POST ", target.path[..], " HTTP/1.1\r\nHost: ", target.host_header[..], "\r\nConnection: close\r\n");
    http::append_custom_headers(wire, req.headers, false);
    if duplex {
        wire.append("Transfer-Encoding: chunked\r\n\r\n");
        upload_chunk(wire, req.body);
    } else {
        format(wire, "Content-Length: ", req.body.len, "\r\n\r\n");
        wire.append(req.body[..]);
    }
    if !flow_send(stream, wire, token, deadline) { return -1; }
    // Bound interim statuses and each header. Keep any coalesced first frame.
    for _ in 16 {
        var end = http::find_header_end(stream.raw_buf);
        while end < 0 {
            let remaining = http::remaining_ms(deadline, 5000);
            if remaining <= 0 { return 0; }
            let count = flow_receive(stream, token, remaining);
            if count == -3 { continue; }
            if count <= 0 { return -1; }
            end = http::find_header_end(stream.raw_buf);
            if stream.raw_buf.len > 65536 && end < 0 { return -1; }
        }
        var parsed = http::ParsedHeaders { .. };
        if end > 65536 || !http::parse_response_headers(stream.raw_buf[..end], parsed) || parsed.status == 101 ||
            (parsed.chunked && parsed.content_length >= 0) { return -1; }
        if parsed.status >= 200 {
            stream.status = parsed.status;
            stream.content_length = parsed.content_length;
            stream.chunked = parsed.chunked;
            stream.eof = parsed.content_length == 0;
            response.append(stream.raw_buf[..end]);
            stream.raw_pos = end;
            handed_off = true;
            return parsed.status;
        }
        let tail = str(stream.raw_buf[end..]);
        stream.raw_buf.clear();
        stream.raw_buf.append(tail[..]);
    }
    return -1;
}
