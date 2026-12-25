// SDK host API. The trusted host selects the target and runtime. Never
// forward a model-provided URL or executable to this process boundary.
namespace moli;
import std;
import os;
import path;
import sync;
import text.unicode;
import aster_core.process;
import aster_web.fetch;
import aster_web.proxy;
import .runtime;

struct Request {
    address: const u8[:],
    timeout_ms: i64 = 30000,
    wait: const u8[:] = "load",
    selector: const u8[:] = "",
    delay_ms: i64 = 0,
    proxy: const u8[:] = "",
    user_agent: const u8[:] = "",
    allow_loopback: bool = false,
}

fn local_origin(address: const u8[:]) -> bool {
    let prefix = "http://127.0.0.1:";
    if !starts_with(address, prefix) { return false; }
    let port, rest, found = split_once(address[prefix.len..], '/');
    if !found || port.len == 0 || port.len > 5 || port[0] == '0' { return false; }
    var n = 0;
    for c in port {
        if c < '0' || c > '9' { return false; }
        n = n * 10 + (c - '0');
    }
    for c in rest { if !ascii::is_alnum(c) && !contains("/_-.", c) { return false; } }
    return n >= 1024 && n <= 65535;
}

fn arguments(request: Request, args: u8[>..]&) -> bool {
    let address = request.address;
    let ms = request.timeout_ms;
    if args.len != 0 || ms <= 0 || ms > 600000 || address.len > 2048 ||
       !((request.allow_loopback && local_origin(address)) ||
         (starts_with(address, "https://") && !contains(address, '@') && web::public_url(address))) { return false; }
    for text in [request.selector, request.user_agent] {
        if text.len > 2048 || starts_with(text, "-") { return false; }
        for c in text { if c < 32 || c == 127 { return false; } }
    }
    var proxy = search_proxy::Endpoint { .. };
    if request.proxy.len > 0 && (!search_proxy::parse(request.proxy, proxy) ||
       (!starts_with(request.proxy, "http://") && !starts_with(request.proxy, "socks5://"))) { return false; }
    let wait = request.wait;
    if (wait == "selector") != (trim(request.selector).len > 0) ||
       (wait != "delay" && request.delay_ms != 0) || request.delay_ms < 0 || request.delay_ms >= ms { return false; }
    if wait != "load" && wait != "networkidle" && wait != "domcontentloaded" && wait != "selector" && wait != "delay" { return false; }
    args.append("fetch\0--dump\0html\0--wait-until\0");
    if wait == "selector" { format(args, "load\0--wait-selector\0", request.selector, "\0"); }
    else if wait == "delay" { format(args, "load\0--delay-ms\0", request.delay_ms, "\0"); }
    else { format(args, wait, "\0"); }
    format(args, "--http-connect-timeout\0", ms, "\0--http-timeout\0", ms, "\0--log-level\0error\0");
    if request.proxy.len > 0 { format(args, "--http-proxy\0", request.proxy, "\0"); }
    if request.user_agent.len > 0 { format(args, "--user-agent\0", request.user_agent, "\0"); }
    format(args, "--timeout\0", ms, "\0", address, "\0\0");
    return true;
}

fn render_html(options: Options, request: Request, token: sync::CancelToken, html: u8[>..]&) -> bool {
    var args: u8[>..] = [];
    var binary: u8[>..] = [];
    if html.len != 0 || !arguments(request, args) || !ensure(options, request.timeout_ms, token, binary) { return false; }
    return execute_html(binary, args, request.timeout_ms, token, html);
}

fn render_resolved(binary: const u8[:], request: Request, token: sync::CancelToken, html: u8[>..]&) -> bool {
    var args: u8[>..] = [];
    return html.len == 0 && arguments(request, args) && execute_html(binary, args, request.timeout_ms, token, html);
}

fn execute_html(binary: const u8[:], args: const u8[:], ms: i64, token: sync::CancelToken, html: u8[>..]&) -> bool {
    var root: u8[>..] = [];
    if !path::is_abs(binary) || contains(binary, 0) || !create_temp_dir("aster-moli-render", root) { return false; }
    defer remove_dir_all(root);
    let envp = str("HOME=", root[..], "\0USERPROFILE=", root[..], "\0TMPDIR=", root[..], "\0TMP=", root[..], "\0TEMP=", root[..], "\0");
    let argv = str(binary[..], "\0", args[..]);
    var data: u8[>..] = [];
    var err: u8[>..] = [];
    let result = process::run(argv, root, "\n", ms, 33554432, token, data, err, -1, "", envp);
    if result != 0 || !unicode::valid_utf8(data) || trim(data).len == 0 { return false; }
    html.append(data);
    return true;
}
