// Pure-K Desktop & ToWork Host bootstrap.
// Multi-threaded loopback HTTP/1.1 + WebSocket server backed by K Core & K ACP.
import std;
import os;
import net;
import aster_core.config_paths;
import aster_core.store;
import aster_core.store_files;
import .policy;
import .events;
import .koffice;
import .http;
import .data;
import .acp_runtime;
import .remote;
import .websocket;

const DEFAULT_PORT = 47600;

struct ConnConfig {
    socket: i64,
    secret: u8[],
    workspace: u8[],
    state: u8[],
    web_root: u8[],
    lan: bool = false,
}

struct AcceptConfig {
    listener: i64,
    secret: u8[],
    workspace: u8[],
    state: u8[],
    web_root: u8[],
    lan: bool = false,
}

fn usage() {
    write_stderr("Usage: aster-desktop-host [serve] [--build-id] [--port PORT]\n");
}

thread_fn conn_worker(cfg: ConnConfig) {
    var pending: u8[>..] = [];
    var served = 0;
    while served < 64 {
        var end = find(pending, "\r\n\r\n");
        while end < 0 {
            if pending.len >= desktophttp::MAX_HEADER {
                desktophttp::respond(cfg.socket, "431 Request Header Fields Too Large", "text/plain; charset=utf-8", "Request header too large\n");
                net::close(cfg.socket);
                return;
            }
            let ready = net::poll_read(cfg.socket, 15000);
            if ready <= 0 { net::close(cfg.socket); return; }
            let n = net::read(cfg.socket, pending, min(8192, desktophttp::MAX_HEADER - pending.len));
            if n <= 0 { net::close(cfg.socket); return; }
            end = find(pending, "\r\n\r\n");
        }
        let request = str(pending[..end + 4]);
        var rest: u8[>..] = [];
        if pending.len > end + 4 { rest.append(pending[end + 4..]); }
        pending.clear();
        var method: u8[>..] = [];
        var uri: u8[>..] = [];
        if !desktophttp::request_line(request, method, uri) {
            desktophttp::respond(cfg.socket, "400 Bad Request", "text/plain; charset=utf-8", "Bad request\n");
            net::close(cfg.socket);
            return;
        }
        let req_path, _, _ = split_once(uri, '?');
        if req_path == "/api/ws" {
            desktopws::read_loop(cfg.socket, request, rest[..], cfg.secret, cfg.state, cfg.lan);
            return;
        }
        let length = desktophttp::content_length(request);
        if length < 0 {
            desktophttp::respond(cfg.socket, "400 Bad Request", "text/plain; charset=utf-8", "Invalid content length\n");
            net::close(cfg.socket);
            return;
        }
        var body: u8[>..] = [];
        if rest.len > 0 { body.append(rest[..]); }
        while body.len < length {
            let r2 = net::poll_read(cfg.socket, 30000);
            if r2 <= 0 { net::close(cfg.socket); return; }
            if net::read(cfg.socket, body, min(65536, length - body.len)) <= 0 { net::close(cfg.socket); return; }
        }
        if body.len > length {
            pending.append(body[length..]);
            body.resize(length, 0);
        }
        let keep = desktophttp::handle_http(cfg.socket, request, body[..], cfg.secret, cfg.workspace, cfg.state, cfg.web_root, cfg.lan);
        served++;
        if !keep {
            net::close(cfg.socket);
            return;
        }
    }
    net::close(cfg.socket);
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
                lan: cfg.lan,
            };
            thread_spawn(conn_worker, copy(conn));
        }
    }
}

thread_fn lan_watch(cfg: AcceptConfig, port: i64) {
    var listener: i64 = -1;
    loop {
        if desktopremote::enabled(cfg.state) {
            if listener < 0 {
                listener = desktopremote::start_lan(cfg.state, port);
                if listener >= 0 {
                    var live = AcceptConfig {
                        listener: listener,
                        secret: cfg.secret[..],
                        workspace: cfg.workspace[..],
                        state: cfg.state[..],
                        web_root: cfg.web_root[..],
                        lan: true,
                    };
                    thread_spawn(accept_loop, copy(live));
                }
            }
        } else if listener >= 0 {
            net::close(listener);
            listener = -1;
        }
        sleep_ms(500);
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
    let raw_state = if state_env.len > 0 { str(state_env[..]) }
        else { config::join_path(workspace, if product[..] == "ToWork" { ".towork" } else { ".aster" }) };
    var state_resolved: u8[>..] = [];
    let state = if realpath(raw_state[..], state_resolved) && state_resolved.len > 0 {
        str(state_resolved[..])
    } else {
        str(raw_state[..])
    };
    let listener = net::listen_tcp("127.0.0.1", port as! i32);
    if store::private_dir(state) {
        store::write_private(config::join_path(state, "desktop-listen-port"), str(net::local_port(listener)));
    }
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
        lan: false,
    };
    thread_spawn(accept_loop, copy(accept_cfg));
    let lan_cfg = AcceptConfig {
        listener: 0,
        secret: secret[..],
        workspace: workspace[..],
        state: state[..],
        web_root: web_root[..],
        lan: true,
    };
    thread_spawn(lan_watch, copy(lan_cfg), net::local_port(listener));
    if serve_mode {
        print(str("http://127.0.0.1:", net::local_port(listener), "#token=", secret[..]));
    } else {
        print(str("ASTER_DESKTOP_READY ", net::local_port(listener)));
    }
    desktopws::event_loop(workspace[..], state[..], product[..], secret[..]);
    net::close(listener);
}
