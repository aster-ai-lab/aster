namespace agent_http;
import std;
import sync;
import tls;
import http.client;

// An HTTP exchange with an open write side, or an upgraded WebSocket.
type Flow = http::Stream;

fn flow_open(flow: Flow&, target: const http::ParsedUrl&, token: sync::CancelToken, deadline: i64,
             local: bool, private: bool, timeout: i32) -> bool {
    let wait = http::remaining_ms(deadline, timeout);
    if wait <= 0 || sync::cancel_token_is_canceled(token) { return false; }
    var detail: u8[>..] = [];
    let fd = sync::cancel_token_poll_fd(token);
    flow.sock = http::open_checked_socket(target.host, target.port, wait, fd, detail) {
        ip => if local { local_socket(ip) } else { http::is_ip_allowed(ip, private) }
    };
    if flow.sock <= 0 { return false; }
    flow.cancel = sync::cancel_token_clone(token);
    flow.cancel_fd = fd;
    if target.is_https {
        flow.tls_conn = tls::client_open(flow.sock, target.host, "", "", "", true);
        if !tls::conn_valid(flow.tls_conn) { return false; }
        flow.is_tls = true;
        let ms = http::remaining_ms(deadline, timeout);
        if ms <= 0 || tls::handshake(flow.tls_conn, ms, fd, 0) != 1 { return false; }
    }
    return true;
}

fn flow_send(flow: Flow&, data: const u8[:], token: sync::CancelToken, deadline: i64) -> bool {
    return http::transport_write_all(flow.sock, flow.is_tls, flow.tls_conn, data,
        deadline, token, sync::cancel_token_poll_fd(token), 0) == 1;
}

fn flow_receive(flow: Flow&, token: sync::CancelToken, wait: i32) -> i64 {
    return http::transport_read_chunk(flow.sock, flow.is_tls, flow.tls_conn, flow.raw_buf, 16384,
        wait, token, sync::cancel_token_poll_fd(token), 0);
}

fn flow_close(flow: Flow&) { http::stream_close(flow); }

fn duplex_read(flow: Flow&, dest: u8[:], wait: i32) -> i64 {
    return http::stream_read(flow, dest, wait);
}
