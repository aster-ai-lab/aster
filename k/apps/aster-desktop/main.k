// Pure-K Desktop & ToWork Host bootstrap.
// Multi-threaded loopback HTTP/1.1 + WebSocket server backed by K Core & K ACP.
import std;
import os;
import net;
import aster_core.config_paths;
import .policy;
import .events;
import .http;
import .data;
import .acp_runtime;
import .websocket;

const DEFAULT_PORT = 47600;

struct ConnConfig {
    socket: i64,
    secret: u8[],
    workspace: u8[],
    state: u8[],
    web_root: u8[],
}

struct AcceptConfig {
    listener: i64,
    secret: u8[],
    workspace: u8[],
    state: u8[],
    web_root: u8[],
}

fn usage() {
    write_stderr("Usage: aster-desktop-host [serve] [--build-id] [--port PORT]\n");
}

thread_fn conn_worker(cfg: ConnConfig) {
    var header: u8[>..] = [];
    var upgraded = false;
    while header.len < desktophttp::MAX_HEADER {
        let ready = net::poll_read(cfg.socket, 15000);
        if ready <= 0 { net::close(cfg.socket); return; }
        let n = net::read(cfg.socket, header, min(8192, desktophttp::MAX_HEADER - header.len));
        if n <= 0 { net::close(cfg.socket); return; }
        let end = find(header, "\r\n\r\n");
        if end < 0 { continue; }
        let request = header[..end + 4];
        var method: u8[>..] = [];
        var uri: u8[>..] = [];
        if !desktophttp::request_line(request, method, uri) {
            desktophttp::respond(cfg.socket, "400 Bad Request", "text/plain; charset=utf-8", "Bad request\n");
            net::close(cfg.socket);
            return;
        }
        let req_path, _, _ = split_once(uri, '?');
        if req_path == "/api/ws" {
            let initial = if header.len > end + 4 { header[end + 4..] } else { "" };
            desktopws::read_loop(cfg.socket, request, initial, cfg.secret);
            upgraded = true;
            return;
        }
        let length = desktophttp::content_length(request);
        if length < 0 {
            desktophttp::respond(cfg.socket, "400 Bad Request", "text/plain; charset=utf-8", "Invalid content length\n");
            net::close(cfg.socket);
            return;
        }
        var body: u8[>..] = [];
        if header.len > end + 4 { body.append(header[end + 4..]); }
        while body.len < length {
            let r2 = net::poll_read(cfg.socket, 30000);
            if r2 <= 0 { net::close(cfg.socket); return; }
            if net::read(cfg.socket, body, min(65536, length - body.len)) <= 0 { net::close(cfg.socket); return; }
        }
        if body.len > length { body.resize(length, 0); }
        desktophttp::handle_http(cfg.socket, request, body[..], cfg.secret, cfg.workspace, cfg.state, cfg.web_root);
        net::close(cfg.socket);
        return;
    }
    if !upgraded {
        desktophttp::respond(cfg.socket, "431 Request Header Fields Too Large", "text/plain; charset=utf-8", "Request header too large\n");
        net::close(cfg.socket);
    }
}

thread_fn accept_loop(cfg: AcceptConfig) {
    while true {
        let socket = net::accept(cfg.listener, -1);
        if socket < 0 { break; }
        if socket > 0 {
            let conn = ConnConfig {
                socket: socket,
                secret: cfg.secret[..],
                workspace: cfg.workspace[..],
                state: cfg.state[..],
                web_root: cfg.web_root[..],
            };
            thread_spawn(conn_worker, copy(conn));
        }
    }
}

fn main() {
    var port = DEFAULT_PORT;
    var serve_mode = false;
    var i = 1;
    while i < arg_count() {
        var value: u8[>..] = [];
        arg(i, value);
        i++;
        if value[..] == "--build-id" {
            print(desktophttp::build_id());
            return;
        }
        if value[..] == "serve" {
            serve_mode = true;
            continue;
        }
        if value[..] == "--port" && i < arg_count() {
            var raw: u8[>..] = [];
            arg(i, raw);
            i++;
            let parsed, ok = parse_int(raw);
            if !ok || parsed < 0 || parsed > 65535 || (parsed == 0 && !serve_mode) { usage(); exit(2); }
            port = parsed;
            continue;
        }
        usage();
        exit(2);
    }
    var secret: u8[>..] = [];
    env("ASTER_DESKTOP_TOKEN", secret);
    if secret.len == 0 { env("TOWORK_DESKTOP_TOKEN", secret); }
    if serve_mode && secret.len == 0 { secret.append("k-local"); }
    var web_root: u8[>..] = [];
    env("ASTER_WEB_ROOT", web_root);
    if web_root.len == 0 { env("TOWORK_WEB_ROOT", web_root); }
    var product: u8[>..] = [];
    env("ASTER_DESKTOP_PRODUCT", product);
    if product.len == 0 { env("TOWORK_DESKTOP_PRODUCT", product); }
    if product.len == 0 { product.append("Aster"); }
    var workspace: u8[>..] = [];
    var resolved: u8[>..] = [];
    if !cwd(workspace) || !realpath(workspace, resolved) { write_stderr("Cannot determine workspace\n"); exit(1); }
    workspace.clear(); workspace.append(resolved[..]);
    if web_root.len == 0 {
        let sub = if product[..] == "ToWork" { "apps/work/apps/web/dist" } else { "apps/desktop/apps/web/dist" };
        let candidate = config::join_path(workspace, sub);
        if stat_kind(config::join_path(candidate, "index.html"), false) == 1 { web_root.append(candidate[..]); }
    }
    var state_env: u8[>..] = [];
    env("ASTER_DESKTOP_STATE", state_env);
    if state_env.len == 0 { env("TOWORK_DESKTOP_STATE", state_env); }
    if state_env.len == 0 && product[..] == "ToWork" { env("TOWORK_HOME", state_env); }
    if state_env.len == 0 && product[..] != "ToWork" { env("ASTER_HOME", state_env); }
    let state = if state_env.len > 0 { str(state_env[..]) }
        else { config::join_path(workspace, if product[..] == "ToWork" { ".towork" } else { ".aster" }) };
    let listener = net::listen_tcp("127.0.0.1", port as! i32);
    if listener < 0 {
        write_stderr("Cannot bind Desktop Host listener\n");
        exit(1);
    }
    qlimit<desktopev::HostEvent>(512);
    let accept_cfg = AcceptConfig {
        listener: listener,
        secret: secret[..],
        workspace: workspace[..],
        state: state[..],
        web_root: web_root[..],
    };
    thread_spawn(accept_loop, copy(accept_cfg));
    if serve_mode { print(str("http://127.0.0.1:", net::local_port(listener), "#token=", secret[..])); }
    desktopws::event_loop(workspace[..], state[..], product[..], secret[..]);
    net::close(listener);
}
