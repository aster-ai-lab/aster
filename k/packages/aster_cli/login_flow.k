// One state machine drives both the terminal panel and the headless command.
// Only user-facing instructions are rendered. The verifier, device grant,
// authorization code and returned credentials never cross the UI boundary.
namespace signin;
import std;
import os;
import path;
import net;
import url;
import crypto;
import base64;
import json;
import http.server;
import aster_json;
import .host_transport;
import .host_account;
import .command_args;
import .command_output;

enum Status { Ready, Pending, SignedIn, Expired, Denied, Failed, Cancelled }

struct Flow {
    provider: account::Provider = account::Provider { .. },
    status: Status = .Ready,
    device: bool = false,
    listener: i64 = 0,
    port: i32 = 0,
    deadline: i64 = 0,
    next: i64 = 0,
    interval: i64 = 5000,
    link: u8[..8192] = "",
    user_code: u8[..128] = "",
    state: u8[..64] = "",
    verifier: u8[..64] = "",
    device_code: u8[..4096] = "",
}

fn now_ms() -> i64 { return clock_ns() / 1000000; }

fn finish(flow: Flow&, status: Status) {
    if flow.listener > 0 { net::close(flow.listener); flow.listener = 0; }
    secure_zero(flow.verifier[..]);
    flow.verifier.clear();
    secure_zero(flow.device_code[..]);
    flow.device_code.clear();
    flow.state.clear();
    flow.link.clear();
    flow.user_code.clear();
    flow.status = status;
}

fn message(status: Status) -> const u8[:] {
    match status {
        SignedIn => { return "Signed in to Aster."; },
        Expired => { return "Sign-in expired. Start a new login."; },
        Denied => { return "Authorization was denied."; },
        Cancelled => { return "Sign-in cancelled."; },
        Pending => { return "Waiting for authorization."; },
        Ready => { return "Choose a sign-in method."; },
        Failed => { return "Sign-in failed. Check the provider, account service and private credential store."; },
    }
}

fn random_string() -> u8[>..] {
    var bytes: u8[32] = [0; 32];
    if !random_bytes(bytes[..]) { return []; }
    var encoded: u8[>..] = [];
    base64::encode_url(encoded, bytes[..]);
    secure_zero(bytes[..]);
    return encoded;
}

fn scopes(custom: bool) -> u8[>..] {
    var items: u8[>..] = [];
    if !env(if custom { "GROK_OIDC_SCOPES" } else { "GROK_OAUTH2_SCOPES" }, items) {
        if custom { return str("openid profile email offline_access api:access"); }
        return str("openid profile email offline_access grok-cli:access api:access conversations:read conversations:write workspaces:read workspaces:write");
    }
    var result: u8[>..] = [];
    for item in split(items, ',') {
        let name = trim(item);
        if !host_transport::plain(name, 256) { return []; }
        if result.len > 0 { result.push(' '); }
        result.append(name);
    }
    return result;
}

fn parameters(flow: const Flow&, form: u8[>..]&) -> bool {
    let custom = flow.provider.auth.custom;
    let permissions = scopes(custom);
    if permissions.len == 0 || permissions.len > 2048 { return false; }
    url::query_append(form, "client_id", flow.provider.auth.client);
    url::query_append(form, "scope", permissions);
    var audience: u8[>..] = [];
    if custom && env("GROK_OIDC_AUDIENCE", audience) && audience.len > 0 {
        if !host_transport::plain(audience, 512) { return false; }
        url::query_append(form, "audience", audience);
    }
    if !custom && !flow.device { url::query_append(form, "referrer", "aster-build"); }
    return true;
}

fn redirect(flow: const Flow&) -> u8[>..] {
    return str("http://127.0.0.1:", flow.port, "/callback");
}

fn browser_start(flow: Flow&) -> bool {
    flow.listener = net::listen_tcp("127.0.0.1", 0);
    if flow.listener <= 0 { return false; }
    flow.port = net::local_port(flow.listener);
    let state = random_string();
    var verifier = random_string();
    defer secure_zero(verifier[..]);
    let nonce = random_string();
    if flow.port <= 0 || verifier.len != 43 || nonce.len != 43 || state.len != 43 { return false; }
    flow.state.append(state[..]);
    flow.verifier.append(verifier[..]);
    let digest = crypto::sha256(verifier);
    var challenge: u8[>..] = [];
    base64::encode_url(challenge, digest[..]);
    var link = str(flow.provider.browser[..], "?response_type=code");
    if !parameters(flow, link) { return false; }
    url::query_append(link, "redirect_uri", redirect(flow));
    url::query_append(link, "state", state);
    url::query_append(link, "nonce", nonce);
    url::query_append(link, "code_challenge", challenge);
    url::query_append(link, "code_challenge_method", "S256");
    if link.len > flow.link.cap { return false; }
    flow.link.append(link[..]);
    flow.deadline = now_ms() + 300000;
    return true;
}

fn browser_argv(platform: const u8[:], configured: bool, browser: const u8[:], link: const u8[:]) -> u8[>..] {
    if configured && !path::is_abs(browser) { return []; }
    let name = if configured { browser } else if platform == "darwin" { "/usr/bin/open" }
        else if platform == "windows" { "rundll32.exe\x00url.dll,FileProtocolHandler" } else { "xdg-open" };
    return str(name, "\x00", link, "\x00\x00");
}

fn launch(link: const u8[:]) {
    var platform: u8[>..] = [];
    if !host_os(platform) { return; }
    var name: u8[>..] = [];
    let configured = env("BROWSER", name);
    let argv = browser_argv(platform, configured, name, link);
    if argv.len == 0 { return; }
    let sink = if platform[..] == "windows" { "NUL" } else { "/dev/null" };
    let child = spawn(argv, sink, sink, 2500);
    if child < 0 { return; }
    defer child_close(child as u64);
    wait(child as u64);
}

fn device_start(flow: Flow&) -> bool {
    var form: u8[>..] = [];
    var data: u8[>..] = [];
    let began = now_ms();
    if !parameters(flow, form) || host_transport::identity(flow.provider.device, form, "", data) != 200 { return false; }
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let doc, error = json::parse(data, nodes, strings);
    let code = value::text(doc, "device_code");
    let display = value::text(doc, "user_code");
    let link = value::text(doc, "verification_uri");
    let lifetime = value::number(doc, "expires_in", 0);
    let interval = value::number(doc, "interval", if json::member(doc, "interval") { 0 } else { 5 });
    if error.len != 0 || !host_transport::plain(code, flow.device_code.cap) ||
       !host_transport::plain(display, flow.user_code.cap) || !host_transport::valid_url(link) ||
       lifetime < 1 || lifetime > 86400 || interval < 1 || interval > 86400 { return false; }
    flow.link.append(link);
    flow.user_code.append(display);
    flow.device_code.append(code);
    flow.deadline = began + lifetime * 1000;
    flow.interval = interval * 1000;
    flow.next = now_ms() + flow.interval;
    return true;
}

fn start(flow: Flow&, device: bool) {
    finish(flow, .Ready);
    flow = Flow { device: device, .. };
    if !account::begin_login(flow.provider, device) ||
       !(if device { device_start(flow) } else { browser_start(flow) }) {
        finish(flow, .Failed);
        return;
    }
    flow.status = .Pending;
    if !device { launch(flow.link); }
}

// Unrelated requests (including speculative browser requests) must neither
// finish this login nor forward any parameters to the provider.
fn callback(flow: const Flow&, req: http_server::Request&, code: u8[>..]&) -> Status {
    var host: u8[>..] = [];
    if req.method[..] != "GET" || req.path[..] != "/callback" ||
       !http_server::req_header(req, "Host", host) || host[..] != str("127.0.0.1:", flow.port)[..] { return .Pending; }
    var matched = false;
    var rejected = false;
    var received: u8[>..] = [];
    for pair in split(req.query, '&') {
        let name, value, found = split_once(pair, '=');
        var key: u8[>..] = [];
        var text: u8[>..] = [];
        if !found || !url::percent_decode_query(name, key) || !url::percent_decode_query(value, text) { return .Pending; }
        if key[..] == "state" {
            if matched || !ct_eq(text, flow.state) { return .Pending; }
            matched = true;
        } else if key[..] == "code" {
            if received.len > 0 || !host_transport::plain(text, 4096) { return .Pending; }
            received.append(text[..]);
        } else if key[..] == "error" {
            if rejected || text.len == 0 { return .Pending; }
            rejected = true;
        } else if key[..] == "iss" && text[..] != flow.provider.auth.issuer[..] { return .Pending; }
    }
    if !matched || rejected == (received.len > 0) { return .Pending; }
    if rejected { return .Denied; }
    code.append(received[..]);
    return .Ready;
}

fn receive(flow: const Flow&, code: u8[>..]&) -> Status {
    let peer = net::accept(flow.listener, 0);
    if peer < 0 { return .Failed; }
    if peer == 0 { return .Pending; }
    defer net::close(peer);
    if !net::set_timeout(peer, 250, 250) { return .Pending; }
    var req = http_server::Request { .. };
    var raw: u8[>..] = [];
    let until = now_ms() + 400;
    var result: Status = .Pending;
    while raw.len < 16384 && now_ms() < until {
        if net::poll_read(peer, 40) <= 0 { continue; }
        if net::read_some(peer, raw, 16384 - raw.len) <= 0 { break; }
        let parsed = http_server::parse_request(raw, req, 16384, 0);
        if parsed < 0 { break; }
        if parsed == 1 {
            if req.consumed == raw.len { result = callback(flow, req, code); }
            break;
        }
    }
    let reply = if result == .Pending { "400 Bad Request" } else { "200 OK" };
    net::write(peer, str("HTTP/1.1 ", reply, "\r\nContent-Type: text/plain; charset=utf-8\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nConnection: close\r\n\r\n",
        if result == .Pending { "Invalid sign-in callback." } else { "Return to Aster to check sign-in status. You can close this tab." }));
    return result;
}

fn exchange(flow: Flow&, form: const u8[:]) -> Status {
    var data: u8[>..] = [];
    let status = host_transport::identity(flow.provider.token, form, "", data);
    if is_cancelled() { return .Cancelled; }
    if now_ms() >= flow.deadline { return .Expired; }
    if status == 200 {
        var key: u8[>..] = [];
        defer secure_zero(key[..]);
        if account::complete(flow.provider, data, null, key) { return .SignedIn; }
        return .Failed;
    }
    if !flow.device { return .Failed; }
    if status < 0 {
        flow.interval = min(120000, flow.interval * 2);
    } else {
        if status != 400 { return .Failed; }
        var nodes: json::Node[>..] = [];
        var strings: u8[>..] = [];
        let doc, err = json::parse(data, nodes, strings);
        if err.len > 0 { return .Failed; }
        let reason = value::text(doc, "error");
        if reason == "access_denied" { return .Denied; }
        if reason == "expired_token" { return .Expired; }
        if reason == "slow_down" { flow.interval += 5000; }
        else if reason != "authorization_pending" { return .Failed; }
    }
    flow.next = now_ms() + flow.interval;
    return .Pending;
}

fn advance(flow: Flow&) {
    if flow.status != .Pending { return; }
    if is_cancelled() { finish(flow, .Cancelled); return; }
    if now_ms() >= flow.deadline { finish(flow, .Expired); return; }
    var form: u8[>..] = [];
    defer secure_zero(form[..]);
    if flow.device {
        if now_ms() < flow.next { return; }
        url::query_append(form, "grant_type", "urn:ietf:params:oauth:grant-type:device_code");
        url::query_append(form, "device_code", flow.device_code);
    } else {
        var code: u8[>..] = [];
        defer secure_zero(code[..]);
        let result = receive(flow, code);
        if result == .Pending { return; }
        if result != .Ready { finish(flow, result); return; }
        url::query_append(form, "grant_type", "authorization_code");
        url::query_append(form, "code", code);
        url::query_append(form, "code_verifier", flow.verifier);
        url::query_append(form, "redirect_uri", redirect(flow));
    }
    url::query_append(form, "client_id", flow.provider.auth.client);
    let result = exchange(flow, form);
    if result != .Pending { finish(flow, result); }
}

fn run(index: i32) -> i32 {
    var args = cmdargs::Args { .. };
    let status = cmdargs::parse(args, "login", index);
    if status >= 0 { return status; }
    return authenticate(cmdargs::has(args, "device_auth"));
}

fn authenticate(device: bool) -> i32 {
    install_cancel_handlers();
    var flow = Flow { .. };
    defer finish(flow, .Cancelled);
    start(flow, device);
    if flow.status == .Pending {
        write_stderr(str("Open ", flow.link[..], "\n"));
        if flow.device { write_stderr(str("Enter code ", flow.user_code[..], "\n")); }
        write_stderr("Waiting for authorization. Press Ctrl+C to cancel.\n");
    }
    while flow.status == .Pending {
        advance(flow);
        if flow.status == .Pending { sleep_ms(40); }
    }
    write_stderr(str(message(flow.status), "\n"));
    if flow.status == .SignedIn { return 0; }
    if flow.status == .Cancelled { return 130; }
    return 1;
}
