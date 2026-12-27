// Host operations must never inherit a model endpoint or model credentials.
// Refuse unknown policy layers instead of silently changing the destination.
namespace host_service;
import std;
import os;
import .host_transport;
import .host_account;
import http.client;
import aster_http;
import .auth_cache;

fn prepare(req: http::Request&, base: u8[>..]&, deployment: bool&) -> bool {
    if !host_transport::endpoint(base) || !host_transport::route(req, base) { return false; }
    var key: u8[>..] = [];
    if env("GROK_DEPLOYMENT_KEY", key) && trim(key[..]).len != 0 {
        if !host_transport::plain(key, 16384) { return false; }
        format(req.headers, "Authorization: Bearer ", key[..], "\r\n");
        deployment = true;
    } else {
        let file = account::location();
        var supplied: u8[>..] = [];
        if file.len == 0 || env("GROK_AUTH", supplied) { return false; }
        if stat_kind(file, false) != 0 {
            key.clear();
            if !account::current(base, file, key) { return false; }
            host_transport::authorize(req, key);
        }
    }
    return true;
}

fn exchange(method: const u8[:], endpoint: const u8[:], body: const u8[:], data: u8[>..]&) -> i32 {
    var req = http::Request { timeout_ms: 5000, connect_timeout_ms: 5000, max_response_bytes: 1048576, .. };
    var base: u8[>..] = [];
    var deployment = false;
    if !prepare(req, base, deployment) || req.headers.len == 0 || base.len + endpoint.len > req.url.cap { return 0; }
    return deliver(req, base, method, endpoint, body, data);
}

// Multi-step operations pin the account observed during the policy check.
fn authenticated(base: const u8[:], headers: const u8[:], method: const u8[:], endpoint: const u8[:],
                 body: const u8[:], data: u8[>..]&) -> i32 {
    var req = http::Request { timeout_ms: 5000, connect_timeout_ms: 5000, max_response_bytes: 1048576, .. };
    if headers.len == 0 || base.len + endpoint.len > req.url.cap || !host_transport::route(req, base) { return 0; }
    req.headers.append(headers);
    defer secure_zero(req.headers[..]);
    return deliver(req, base, method, endpoint, body, data);
}

fn deliver(req: http::Request&, base: const u8[:], method: const u8[:], endpoint: const u8[:],
           body: const u8[:], data: u8[>..]&) -> i32 {
    req.method.clear();
    req.method.append(method);
    req.url.append(base[..]);
    req.url.append(endpoint);
    if body.len > 0 {
        req.headers.append("Content-Type: application/json\r\n");
        req.body.append(body);
    }
    var response = http::Response { .. };
    var error: u8[>..] = [];
    if !agent_http::request(req, response, error) { return -1; }
    if response.status >= 200 && response.status < 300 { data.append(response.body[..]); }
    return response.status;
}
