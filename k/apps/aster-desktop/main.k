// K Desktop Host bootstrap.
//
// This process is deliberately independent from the Tauri shell.  It owns the
// loopback listener and will become the only product core for Desktop and
// ToWork.  The first slice keeps the transport contract small and explicit so
// the shell can be switched only after each RPC surface has a matching K
// implementation.
import std;
import os;
import net;
import aster_core.config_paths;
import aster_core.store_files;
import .data;
import .websocket;

const BUILD_ID = "unpaired-k-desktop-development";
const MAX_HEADER = 32768;
const DEFAULT_PORT = 47600;

fn usage() {
    write_stderr("Usage: aster-desktop-host [serve] [--build-id] [--port PORT]\n");
}

fn response(socket: i64, status: const u8[:], content_type: const u8[:], body: const u8[:]) -> bool {
    let wire = str("HTTP/1.1 ", status, "\r\nContent-Type: ", content_type,
        "\r\nContent-Length: ", body.len, "\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n", body);
    return net::write(socket, wire) == wire.len;
}

fn request_path(header: const u8[:]) -> const u8[:] {
    let line, _, found = split_once(header, '\n');
    if !found { return ""; }
    let _, rest, first = split_once(trim(line), ' ');
    if !first { return ""; }
    let path, _, second = split_once(rest, ' ');
    if !second { return ""; }
    let clean, _, _ = split_once(path, '?');
    return clean;
}

fn request_method(header: const u8[:]) -> const u8[:] {
    let line, _, found = split_once(header, '\n');
    if !found { return ""; }
    let method, _, first = split_once(trim(line), ' ');
    return if first { method } else { "" };
}

fn header_value(header: const u8[:], wanted: const u8[:]) -> const u8[:] {
    for line in split(header, '\n') {
        let field, value, found = split_once(line, ':');
        if !found { continue; }
        var name = str(trim(field));
        to_lower(name[..]);
        if name[..] == wanted { return trim(value); }
    }
    return "";
}

fn content_length(header: const u8[:]) -> i64 {
    let raw = header_value(header, "content-length");
    if raw.len == 0 { return 0; }
    let value, ok = parse_int(raw);
    return if ok && value >= 0 && value <= 1048576 { value } else { -1 };
}

fn static_page(socket: i64, path: const u8[:], root: const u8[:]) -> bool {
    if root.len == 0 || path.len > 2048 || find(path, "..") >= 0 || contains(path, '\\') { return false; }
    let relative = if path == "/" { "index.html" } else { path[1..] };
    var file = config::join_path(root, relative);
    if stat_kind(file, false) != 1 { file = config::join_path(root, "index.html"); }
    var body: u8[>..] = [];
    if !store::read_bounded(file, 16777216, body) { return false; }
    let content_type = if ends_with(file, ".html") { "text/html; charset=utf-8" }
        else if ends_with(file, ".js") { "text/javascript; charset=utf-8" }
        else if ends_with(file, ".css") { "text/css; charset=utf-8" }
        else if ends_with(file, ".json") || ends_with(file, ".webmanifest") { "application/json" }
        else if ends_with(file, ".svg") { "image/svg+xml" }
        else if ends_with(file, ".png") { "image/png" }
        else { "application/octet-stream" };
    return response(socket, "200 OK", content_type, body[..]);
}

fn json_string(body: const u8[:], key: const u8[:]) -> const u8[:] {
    let marker = str("\"", key, "\"");
    let at = find(body, marker);
    if at < 0 { return ""; }
    let tail = body[at + marker.len..];
    let _, after, found = split_once(tail, ':');
    if !found { return ""; }
    let value = trim(after);
    if value.len < 2 || value[0] != '"' { return ""; }
    let text, _, closed = split_once(value[1..], '"');
    return if closed { text } else { "" };
}

fn serve(socket: i64, secret: const u8[:], workspace: const u8[:], state: const u8[:], web_root: const u8[:], product: const u8[:]) {
    defer net::close(socket);
    var header: u8[>..] = [];
    while header.len < MAX_HEADER {
        if net::read(socket, header, min(8192, MAX_HEADER - header.len)) <= 0 { return; }
        let end = find(header, "\r\n\r\n");
        if end < 0 { continue; }
        let request = header[..end + 4];
        let path = request_path(request);
        if path == "/api/ws" {
            desktopws::run(socket, request, secret, workspace, state, product);
            return;
        }
        let method = request_method(request);
        let length = content_length(request);
        if length < 0 { response(socket, "400 Bad Request", "text/plain; charset=utf-8", "Invalid content length\n"); return; }
        var body: u8[>..] = [];
        if header.len > end + 4 { body.append(header[end + 4..]); }
        while body.len < length {
            if net::read(socket, body, min(65536, length - body.len)) <= 0 { return; }
        }
        if body.len > length { body.resize(length, 0); }
        if path == "/api/auth/local" && method == "POST" {
            let token = json_string(body, "token");
            if secret.len > 0 && token == secret {
                response(socket, "200 OK", "application/json; charset=utf-8", str("{\"authenticated\":true,\"session\":\"", secret, "\",\"remoteClient\":false}"));
            } else {
                response(socket, "401 Unauthorized", "application/json; charset=utf-8", "{\"authenticated\":false}");
            }
            return;
        }
        if path == "/api/auth/session" && method == "GET" {
            let auth = header_value(request, "authorization");
            if secret.len > 0 && starts_with(auth, "Bearer ") && auth[7..] == secret {
                response(socket, "200 OK", "application/json; charset=utf-8", "{\"authenticated\":true,\"remoteClient\":false}");
            } else {
                response(socket, "401 Unauthorized", "application/json; charset=utf-8", "{\"authenticated\":false}");
            }
            return;
        }
        if path == "/api/health" {
            response(socket, "200 OK", "application/json; charset=utf-8", str("{\"ok\":true,\"buildId\":\"", BUILD_ID, "\"}"));
        } else {
            if !static_page(socket, path, web_root) { response(socket, "404 Not Found", "text/plain; charset=utf-8", "Not found\n"); }
        }
        return;
    }
    response(socket, "431 Request Header Fields Too Large", "text/plain; charset=utf-8", "Request header too large\n");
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
            print(BUILD_ID);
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
        let desktop_dist = config::join_path(workspace, "apps/desktop/apps/web/dist");
        if stat_kind(config::join_path(desktop_dist, "index.html"), false) == 1 { web_root.append(desktop_dist[..]); }
    }
    var state_env: u8[>..] = [];
    env("ASTER_DESKTOP_STATE", state_env);
    if state_env.len == 0 { env("TOWORK_DESKTOP_STATE", state_env); }
    let state = if state_env.len > 0 { str(state_env[..]) }
        else { config::join_path(workspace, if product == "ToWork" { ".towork" } else { ".aster" }) };
    let listener = net::listen_tcp("127.0.0.1", port as! i32);
    if listener < 0 {
        write_stderr("Cannot bind Desktop Host listener\n");
        exit(1);
    }
    if serve_mode { print(str("http://127.0.0.1:", net::local_port(listener), "#token=", secret[..])); }
    while true {
        let socket = net::accept(listener, -1);
        if socket < 0 { break; }
        if socket > 0 { serve(socket, secret, workspace, state, web_root, product); }
    }
    net::close(listener);
}
