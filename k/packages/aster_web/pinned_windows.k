namespace web;
import std;
import http.client;
import time;
import sync;
import aster_http;
import .fetch;
import .proxy;
import .socks_windows;
import .resolve;

fn start_with_headers(req: const http::Request&, cancel: sync::CancelToken, stream: agent_http::Stream&, headers: u8[>..]&, proxy: const u8[:] = "") -> bool {
    var target = http::ParsedUrl { .. };
    if !public_url(req.url) || !http::parse_url(req.url, target) { return false; }
    if proxy.len > 0 {
        var relay = search_proxy::Endpoint { .. };
        if target.port != 443 || !target.is_https || !search_proxy::parse(proxy, relay) ||
            !search_proxy::allowed(target.host) { return false; }
        if relay.socks {
            let port = search_proxy::attach(stream, target.host, relay, req.timeout_ms);
            if port < 1 { return false; }
            let name = str("127.0.0.1:", port);
            if agent_http::open_at(req, target, "", name, cancel, stream, headers) > 0 { return true; }
            agent_http::stream_close(stream);
            return false;
        }
        let address = if contains(relay.host[..], ':') { str("[", relay.host[..], "]:", relay.port) } else { str(relay.host[..], ":", relay.port) };
        return agent_http::open_at(req, target, "", address, cancel, stream, headers) > 0;
    }
    let deadline = time::monotonic_ns() + (req.timeout_ms as i64) * 1000000;
    var ips: u8[>..] = [];
    if !resolve_checked(target.host, cancel, deadline, ips) { return false; }
    for ip in split(ips[..], '\n') {
        if ip.len == 0 { continue; }
        if !public_ip(ip) || time::monotonic_ns() >= deadline { return false; }
        return agent_http::open_at(req, target, ip, "", cancel, stream, headers) > 0;
    }
    return false;
}
