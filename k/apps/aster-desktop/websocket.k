namespace desktopws;

import std;
import net;
import net.ws;
import path;
import text.unicode;
import url;
import aster_core.value;
import .data;

const MAX_FRAME = 33554432;
const MAX_HEADER = 32768;

fn reject(socket: i64, status: const u8[:], body: const u8[:]) -> bool {
    let wire = str("HTTP/1.1 ", status, "\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: ",
        body.len, "\r\nConnection: close\r\n\r\n", body);
    net::write(socket, wire);
    return false;
}

fn has_token(value: const u8[:], expected: const u8[:]) -> bool {
    for part in split(value, ',') {
        var item = str(trim(part));
        to_lower(item[..]);
        if item[..] == expected { return true; }
    }
    return false;
}

fn header_authorized(header: const u8[:], secret: const u8[:], present: bool&) -> bool {
    if secret.len == 0 { return true; }
    for line in split(header, '\n') {
        let field, value, found = split_once(line, ':');
        if !found { continue; }
        var name = str(trim(field));
        to_lower(name[..]);
        if name[..] == "authorization" {
            present = true;
            let token = trim(value);
            return starts_with(token, "Bearer ") && token[7..] == secret;
        }
    }
    return false;
}

fn upgrade(socket: i64, header: const u8[:], secret: const u8[:], authenticated: bool&) -> bool {
    let request, _, found = split_once(header, '\n');
    if !found { return reject(socket, "400 Bad Request", ""); }
    let method, rest, first = split_once(trim(request), ' ');
    let uri, version, second = split_once(rest, ' ');
    if !first || !second || method != "GET" || trim(version) != "HTTP/1.1" { return reject(socket, "400 Bad Request", ""); }
    let path, _, _ = split_once(uri, '?');
    if path != "/api/ws" { return reject(socket, "404 Not Found", ""); }
    var key: u8[>..] = [];
    var connection = false;
    var websocket = false;
    var version_ok = false;
    for line in split(header, '\n') {
        let field, raw, colon = split_once(line, ':');
        if !colon { continue; }
        var name = str(trim(field));
        to_lower(name[..]);
        let value = trim(raw);
        if name[..] == "connection" { connection = has_token(value, "upgrade"); }
        if name[..] == "upgrade" { websocket = has_token(value, "websocket"); }
        if name[..] == "sec-websocket-version" { version_ok = value == "13"; }
        if name[..] == "sec-websocket-key" && key.len == 0 { key.append(value); }
    }
    if !connection || !websocket || !version_ok || key.len == 0 {
        return reject(socket, "400 Bad Request", "");
    }
    var auth_header = false;
    authenticated = header_authorized(header, secret, auth_header);
    if secret.len > 0 && auth_header && !authenticated { return reject(socket, "401 Unauthorized", ""); }
    var accept: u8[>..] = [];
    ws::accept_key(key, accept);
    let answer = str("HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Accept: ",
        accept[..], "\r\n\r\n");
    return net::write(socket, answer) == answer.len;
}

fn send(socket: i64, payload: const u8[:]) -> bool {
    var frame: u8[>..] = [];
    ws::encode_frame(ws::OP_TEXT, payload, true, false, [0; 4], frame);
    return net::write(socket, frame) == frame.len;
}

fn field(payload: const u8[:], name: const u8[:]) -> const u8[:] {
    let marker = str("\"", name, "\"");
    let at = find(payload, marker);
    if at < 0 { return ""; }
    let tail = payload[at + marker.len..];
    let _, after, colon = split_once(tail, ':');
    if !colon { return ""; }
    let value = trim(after);
    if value.len == 0 { return ""; }
    if value[0] == '"' {
        let quoted, _, found = split_once(value[1..], '"');
        if !found { return ""; }
        return quoted;
    }
    let first, _, found = split_once(value, ',');
    let scalar = trim(if found { first } else { value });
    var end = scalar.len;
    while end > 0 && (scalar[end - 1] == '}' || scalar[end - 1] == ']') {
        end--;
    }
    return scalar[..end];
}

fn builtin_agents(product: const u8[:], out: u8[>..]&) {
    out.append("{\"agents\":[{\"id\":\"aster\",\"name\":");
    out.append(value::quoted(product)[..]);
    out.append(",\"kind\":\"acp\",\"installed\":true,\"path\":\"aster-acp\",\"version\":null,\"auth\":{\"state\":\"ok\",\"methods\":[],\"account\":null},\"capabilities\":{\"imageInput\":true,\"midTurnInput\":false,\"resume\":true,\"listSessions\":true,\"fork\":{\"whole\":true,\"atTurn\":true},\"historyEdit\":{\"rollbackConversation\":false,\"rewindFiles\":false,\"previewRewindFiles\":false},\"sideQuestion\":false,\"mentionTargets\":false,\"sessionManagement\":{\"rename\":false,\"delete\":false,\"archive\":false,\"autoTitle\":false}},\"error\":null,\"rateLimits\":[],\"rateLimitsUpdatedAt\":null}]}" );
}

fn reply(socket: i64, payload: const u8[:], workspace: const u8[:], state: const u8[:], product: const u8[:], secret: const u8[:], authenticated: bool&, hello: bool&) -> bool {
    let id = field(payload, "id");
    let method = field(payload, "method");
    if id.len == 0 || method.len == 0 { return send(socket, "{\"id\":null,\"error\":{\"code\":\"invalid_request\",\"message\":\"Missing id or method\"}}"); }
    if !hello && method != "app.hello" {
        return send(socket, str("{\"id\":", id, ",\"error\":{\"code\":\"bad_request\",\"message\":\"Call app.hello first\"}}"));
    }
    if hello && method == "app.hello" {
        return send(socket, str("{\"id\":", id, ",\"error\":{\"code\":\"bad_request\",\"message\":\"app.hello already completed\"}}"));
    }
    if method == "app.ping" {
        return send(socket, str("{\"id\":", id, ",\"result\":{}}"));
    }
    if method == "app.hello" {
        if field(payload, "protocolVersion") != "1" {
            return send(socket, str("{\"id\":", id, ",\"error\":{\"code\":\"bad_request\",\"message\":\"Expected protocol version 1\"}}"));
        }
        if secret.len > 0 && !authenticated && field(payload, "session") != secret {
            return send(socket, str("{\"id\":", id, ",\"error\":{\"code\":\"unauthorized\",\"message\":\"Valid session required\"}}"));
        }
        authenticated = true;
        hello = true;
        var platform: u8[>..] = [];
        host_os(platform);
        return send(socket, str("{\"id\":", id, ",\"result\":{\"version\":\"9.5.2\",\"protocolVersion\":1,\"platform\":",
            value::quoted(platform)[..], ",\"product\":", value::quoted(product)[..], ",\"hostname\":\"\",\"homeDir\":", value::quoted(workspace)[..],
            ",\"dataDir\":", value::quoted(state)[..], ",\"quickChatDirs\":[],\"builtinAgentIds\":[\"aster\"],\"manageHost\":false,\"remoteClient\":false,\"core\":\"k\"}}"));
    }
    if method == "threads.list" {
        var result: u8[>..] = [];
        if desktopdata::list_threads(workspace, state, result) {
            return send(socket, str("{\"id\":", id, ",\"result\":", result[..], "}"));
        }
        return send(socket, str("{\"id\":", id, ",\"error\":{\"code\":\"internal\",\"message\":\"K session catalog unavailable\"}}"));
    }
    if method == "threads.active" { return send(socket, str("{\"id\":", id, ",\"result\":{\"threads\":[]}}")); }
    if method == "agents.list" || method == "agents.refresh" {
        var agents: u8[>..] = [];
        builtin_agents(product, agents);
        return send(socket, str("{\"id\":", id, ",\"result\":", agents[..], "}"));
    }
    if method == "projects.list" {
        return send(socket, str("{\"id\":", id, ",\"result\":{\"projects\":[{\"path\":", value::quoted(workspace)[..],
            ",\"name\":", value::quoted(path::base(workspace))[..], ",\"exists\":true,\"pinned\":false,\"hidden\":false,\"added\":false,\"threadCount\":0,\"rootThreadCount\":0}]}}"));
    }
    if method == "settings.get" || method == "prefs.get" || method == "workspace.watch" || method == "app.presence" {
        return send(socket, str("{\"id\":", id, ",\"result\":", if method == "prefs.get" { "{\"prefs\":{}}" } else { "{}" }, "}"));
    }
    return send(socket, str("{\"id\":", id, ",\"error\":{\"code\":\"method_not_found\",\"message\":\"K Desktop Host method is not implemented\"}}"));
}

fn run(socket: i64, header: const u8[:], secret: const u8[:], workspace: const u8[:], state: const u8[:], product: const u8[:]) {
    defer net::close(socket);
    var authenticated = false;
    if !upgrade(socket, header, secret, authenticated) { return; }
    var raw: u8[>..] = [];
    var frame = ws::Frame { .. };
    var hello = false;
    while true {
        let decoded = ws::decode_frame(raw, MAX_FRAME, frame);
        if decoded == 0 {
            if raw.len > MAX_FRAME + 32 { return; }
            if net::poll_read(socket, 15000) <= 0 || net::read(socket, raw, 65536) <= 0 { return; }
            continue;
        }
        if decoded < 0 || !frame.masked { return; }
        let payload = frame.payload;
        if frame.opcode == ws::OP_CLOSE { return; }
        if frame.opcode == ws::OP_PING { continue; }
        if frame.opcode != ws::OP_TEXT || !unicode::valid_utf8(payload) { return; }
        if !reply(socket, payload, workspace, state, product, secret, authenticated, hello) { return; }
        if frame.consumed == raw.len { raw.clear(); }
        else { var rest = str(raw[frame.consumed..]); raw.clear(); raw.append(rest[..]); }
    }
}
