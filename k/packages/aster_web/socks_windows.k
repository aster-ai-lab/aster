// WinHTTP speaks CONNECT. For one explicitly approved SOCKS5 search,
// translate only that request's fixed catalog host on port 443. TLS stays
// end-to-end in WinHTTP. No general proxy, credentials or persistent port.
namespace search_proxy;
import std;
import net;
import sync;
import time;
import os;
import http.client;
import aster_http;
import .proxy;

struct Budget {
    deadline: i64,
    stop: sync::CancelToken,
}

fn available(budget: Budget) -> bool {
    return !sync::cancel_token_is_canceled(budget.stop) && time::monotonic_ns() < budget.deadline;
}

fn emit(socket: i64, bytes: const u8[:], budget: Budget) -> bool {
    var offset = 0;
    while offset < bytes.len && available(budget) {
        let n = net::write_some(socket, bytes[offset..]);
        if n < 0 { return false; }
        if n == 0 { sleep_ms(2); }
        offset += n;
    }
    return offset == bytes.len;
}

fn collect(socket: i64, data: u8[>..]&, count: i64, budget: Budget) -> bool {
    let end = data.len + count;
    while data.len < end && available(budget) {
        let ready = net::poll_read(socket, 20);
        if ready < 0 { return false; }
        if ready == 0 { continue; }
        let n = net::read_some(socket, data, end - data.len);
        if n <= 0 && n != -2 { return false; }
    }
    return data.len == end;
}

fn handshake(socket: i64, host: const u8[:], budget: Budget) -> bool {
    if !allowed(host) { return false; }
    var answer: u8[>..] = [];
    if !emit(socket, "\x05\x01\x00", budget) || !collect(socket, answer, 2, budget) || answer[..] != "\x05\x00" { return false; }
    var request = str("\x05\x01\x00\x03");
    request.push(host.len as u8);
    request.append(host);
    request.append("\x01\xbb");
    var reply: u8[>..] = [];
    if !emit(socket, request, budget) || !collect(socket, reply, 4, budget) || reply[..3] != "\x05\x00\x00" { return false; }
    if reply[3] == 1 { return collect(socket, reply, 6, budget); }
    if reply[3] == 4 { return collect(socket, reply, 18, budget); }
    if reply[3] != 3 || !collect(socket, reply, 1, budget) || reply[4] == 0 { return false; }
    let size: i64 = reply[4];
    return collect(socket, reply, size + 2, budget);
}

fn connect_request(peer: i64, host: const u8[:], budget: Budget) -> bool {
    let first = str("CONNECT ", host, ":443 HTTP/1.1\r\n");
    var header: u8[>..] = [];
    while header.len < 16384 && available(budget) {
        let event = net::poll_read(peer, 20);
        if event == 0 { continue; }
        if event < 0 || net::read_some(peer, header, min(16384 - header.len, 4096)) < 1 { return false; }
        let end = http::find_header_end(header);
        if end >= 0 { return end == header.len && starts_with(header, first); }
    }
    return false;
}

fn pass_records(source: i64, dest: i64, remaining: i64&, budget: Budget) -> bool {
    let ready = net::poll_read(source, 5);
    if ready <= 0 { return ready == 0; }
    var record: u8[>..] = [];
    let n = net::read_some(source, record, 32768);
    if n <= 0 || n > remaining { return false; }
    remaining -= n;
    return emit(dest, record, budget);
}

thread_fn search_once(listener: i64, host: u8[], proxy: Endpoint, budget: Budget) {
    defer net::close(listener);
    if !allowed(host) || !proxy.socks { return; }
    var peer: i64 = 0;
    while available(budget) && peer == 0 { peer = net::accept(listener, 20); }
    if peer <= 0 { return; }
    defer net::close(peer);
    if !net::set_timeout(peer, 250, 250) || !connect_request(peer, host, budget) { return; }
    let ms = http::remaining_ms(budget.deadline, 2000);
    if ms <= 0 || !available(budget) { return; }
    let upstream = net::connect_tcp(proxy.host, proxy.port, ms);
    if upstream <= 0 { return; }
    defer net::close(upstream);
    if !net::set_timeout(upstream, 250, 250) || !handshake(upstream, host, budget) ||
        !emit(peer, "HTTP/1.1 200 Connection established\r\n\r\n", budget) { return; }
    var sent = 262144;
    var received = 6291456;
    while available(budget) {
        if !pass_records(peer, upstream, sent, budget) || !pass_records(upstream, peer, received, budget) { break; }
    }
}

fn attach(stream: agent_http::Stream&, host: const u8[:], proxy: Endpoint, timeout: i32) -> i32 {
    if !allowed(host) || timeout < 1 || timeout > 60000 || !proxy.socks || stream.worker >= 0 { return -1; }
    let listener = net::listen_tcp("127.0.0.1", 0);
    if listener <= 0 { return -1; }
    let port = net::local_port(listener);
    stream.stop = sync::cancel_token_new();
    if port < 1 || !sync::cancel_token_valid(stream.stop) {
        net::close(listener);
        sync::cancel_token_release(stream.stop);
        return -1;
    }
    let budget = Budget { deadline: time::monotonic_ns() + (timeout as i64) * 1000000, stop: stream.stop };
    stream.worker = thread_spawn(search_once, listener, host, proxy, budget);
    if stream.worker < 0 {
        net::close(listener);
        sync::cancel_token_release(stream.stop);
        return -1;
    }
    return port;
}
