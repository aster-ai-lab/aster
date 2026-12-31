// Concurrent HTTP/1.1 handler for K Desktop Host.
// Serves health, local auth, Office preview/save/drafts, and static web assets.
namespace desktophttp;

import std;
import os;
import net;
import path;
import url;
import json;
import crypto;
import text.unicode;
import aster_core.config_paths;
import aster_core.store_files;
import aster_core.value;
import aster_office.container;
import .policy;
import .remote;

fn build_id() -> const u8[:] {
    return "unpaired-k-desktop-development";
}
const MAX_HEADER = 32768;
const MAX_BODY = 33554432;
const MAX_OFFICE_BYTES = 33554432;
const MAX_MARKDOWN_BYTES = 2097152;

fn write_all(socket: i64, data: const u8[:]) -> bool {
    var sent = 0;
    while sent < data.len {
        let n = net::write(socket, data[sent..]);
        if n <= 0 { return false; }
        sent += n;
    }
    return true;
}

fn wants_keep_alive(header: const u8[:]) -> bool {
    let conn = header_value(header, "connection");
    if conn.len == 0 { return true; }
    var lower = str(conn);
    to_lower(lower[..]);
    return find(lower[..], "close") < 0;
}

fn respond_ex(socket: i64, status: const u8[:], content_type: const u8[:], body: const u8[:],
              cache_control: const u8[:], extra_headers: const u8[:], keep_alive: bool, is_head: bool) -> bool {
    let conn = if keep_alive { "Connection: keep-alive\r\nKeep-Alive: timeout=15, max=64\r\n\r\n" } else { "Connection: close\r\n\r\n" };
    let wire = str("HTTP/1.1 ", status, "\r\nContent-Type: ", content_type,
        "\r\nContent-Length: ", body.len, "\r\nCache-Control: ", cache_control, "\r\n",
        extra_headers, conn);
    if !write_all(socket, wire) { return false; }
    if !is_head && body.len > 0 { return write_all(socket, body); }
    return true;
}

fn respond(socket: i64, status: const u8[:], content_type: const u8[:], body: const u8[:],
           extra_headers: const u8[:] = "", keep_alive: bool = false) -> bool {
    return respond_ex(socket, status, content_type, body, "no-store", extra_headers, keep_alive, false);
}

fn respond_empty(socket: i64, status: const u8[:], keep_alive: bool = false) -> bool {
    let conn = if keep_alive { "Connection: keep-alive\r\nKeep-Alive: timeout=15, max=64\r\n\r\n" } else { "Connection: close\r\n\r\n" };
    let wire = str("HTTP/1.1 ", status, "\r\nContent-Length: 0\r\nCache-Control: no-store\r\n", conn);
    return write_all(socket, wire);
}

fn request_line(header: const u8[:], method: u8[>..]&, uri: u8[>..]&) -> bool {
    let line, _, found = split_once(header, '\n');
    if !found { return false; }
    let m, rest, first = split_once(trim(line), ' ');
    if !first { return false; }
    let u, _, second = split_once(rest, ' ');
    if !second { return false; }
    method.clear(); method.append(m);
    uri.clear(); uri.append(u);
    return true;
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

fn host_is_loopback(header: const u8[:]) -> bool {
    let raw = header_value(header, "host");
    if raw.len == 0 || contains(raw, '@') { return false; }
    var host = str(raw);
    to_lower(host[..]);
    if host[..] == "localhost" || starts_with(host, "localhost:") { return true; }
    if host[..] == "127.0.0.1" || starts_with(host, "127.0.0.1:") { return true; }
    if host[..] == "[::1]" || starts_with(host, "[::1]:") { return true; }
    return false;
}

fn origin_ok(header: const u8[:]) -> bool {
    return origin_ok_host(header, "");
}

fn origin_ok_host(header: const u8[:], lan_host: const u8[:]) -> bool {
    let raw = header_value(header, "host");
    var host = str(raw);
    to_lower(host[..]);
    var allowed = host_is_loopback(header);
    if !allowed && lan_host.len > 0 {
        var expected = str(lan_host);
        to_lower(expected[..]);
        allowed = host[..] == expected[..];
    }
    if !allowed { return false; }
    let origin = header_value(header, "origin");
    if origin.len == 0 { return true; }
    var lo_origin = str(origin);
    to_lower(lo_origin[..]);
    let http_expected = str("http://", host[..]);
    let https_expected = str("https://", host[..]);
    return lo_origin[..] == http_expected[..] || lo_origin[..] == https_expected[..];
}

fn bearer_ok(header: const u8[:], secret: const u8[:]) -> bool {
    if secret.len == 0 { return true; }
    let auth = header_value(header, "authorization");
    return starts_with(auth, "Bearer ") && auth[7..] == secret;
}

fn content_length(header: const u8[:]) -> i64 {
    let raw = header_value(header, "content-length");
    if raw.len == 0 { return 0; }
    let value, ok = parse_int(raw);
    return if ok && value >= 0 && value <= MAX_BODY { value } else { -1 };
}

fn query_param(query: const u8[:], wanted: const u8[:], out: u8[>..]&) -> bool {
    for pair in split(query, '&') {
        if pair.len == 0 { continue; }
        let k, v, _ = split_once(pair, '=');
        var dk: u8[>..] = [];
        if !url::percent_decode_query(k, dk) || dk[..] != wanted { continue; }
        out.clear();
        return url::percent_decode_query(v, out) && unicode::valid_utf8(out);
    }
    return false;
}

fn resolve_target(cwd_raw: const u8[:], rel_raw: const u8[:], fallback_workspace: const u8[:], resolved: u8[>..]&, root_out: u8[>..]&) -> bool {
    if rel_raw.len == 0 || rel_raw.len > 4096 || contains(rel_raw, 0) { return false; }
    let base = if cwd_raw.len > 0 { cwd_raw } else { fallback_workspace };
    if !realpath(base, root_out) || stat_kind(root_out, false) != 2 { return false; }
    let candidate = if path::is_abs(rel_raw) { str(rel_raw) } else { config::join_path(root_out, rel_raw) };
    if !realpath(candidate, resolved) { return false; }
    let slash_root = str(root_out[..], "/");
    let backslash_root = str(root_out[..], "\\");
    return desktop_policy::path_within_workspace(
        resolved[..] == root_out[..],
        starts_with(resolved, slash_root[..]),
        starts_with(resolved, backslash_root[..])
    );
}

fn mime_for(file: const u8[:]) -> const u8[:] {
    var lower = str(file);
    to_lower(lower[..]);
    if ends_with(lower, ".html") || ends_with(lower, ".htm") { return "text/html; charset=utf-8"; }
    if ends_with(lower, ".js") || ends_with(lower, ".mjs") { return "text/javascript; charset=utf-8"; }
    if ends_with(lower, ".css") { return "text/css; charset=utf-8"; }
    if ends_with(lower, ".json") || ends_with(lower, ".webmanifest") || ends_with(lower, ".map") { return "application/json"; }
    if ends_with(lower, ".svg") { return "image/svg+xml"; }
    if ends_with(lower, ".png") { return "image/png"; }
    if ends_with(lower, ".jpg") || ends_with(lower, ".jpeg") { return "image/jpeg"; }
    if ends_with(lower, ".webp") { return "image/webp"; }
    if ends_with(lower, ".gif") { return "image/gif"; }
    if ends_with(lower, ".ico") { return "image/x-icon"; }
    if ends_with(lower, ".woff2") { return "font/woff2"; }
    if ends_with(lower, ".woff") { return "font/woff"; }
    if ends_with(lower, ".ttf") { return "font/ttf"; }
    if ends_with(lower, ".wasm") { return "application/wasm"; }
    if ends_with(lower, ".pdf") { return "application/pdf"; }
    if ends_with(lower, ".docx") { return "application/vnd.openxmlformats-officedocument.wordprocessingml.document"; }
    if ends_with(lower, ".xlsx") { return "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"; }
    if ends_with(lower, ".pptx") { return "application/vnd.openxmlformats-officedocument.presentationml.presentation"; }
    if ends_with(lower, ".md") || ends_with(lower, ".txt") || ends_with(lower, ".csv") { return "text/plain; charset=utf-8"; }
    return "application/octet-stream";
}

fn office_main_part(file: const u8[:]) -> const u8[:] {
    var lower = str(file);
    to_lower(lower[..]);
    if ends_with(lower, ".docx") { return "word/document.xml"; }
    if ends_with(lower, ".xlsx") { return "xl/workbook.xml"; }
    if ends_with(lower, ".pptx") { return "ppt/presentation.xml"; }
    return "";
}

fn is_markdown_file(file: const u8[:]) -> bool {
    var lower = str(file);
    to_lower(lower[..]);
    return ends_with(lower, ".md") || ends_with(lower, ".markdown");
}

fn check_ooxml(bytes: const u8[:], main_part: const u8[:], book: opc::Book&) -> bool {
    if bytes.len == 0 || bytes.len > MAX_OFFICE_BYTES { return false; }
    if !opc::open_archive(bytes, book, MAX_OFFICE_BYTES, 134217728) { return false; }
    return opc::index(book, main_part) >= 0 && opc::index(book, "[Content_Types].xml") >= 0;
}

fn ooxml_parts_preserved(before: const opc::Book&, after: const opc::Book&) -> bool {
    for i in before.parts.len {
        let part = opc::name(before, i);
        if part.len == 0 { continue; }
        if opc::index(after, part) < 0 { return false; }
    }
    return true;
}

fn is_hex64(s: const u8[:]) -> bool {
    if s.len != 64 { return false; }
    for ch in s {
        let digit = ch >= '0' && ch <= '9';
        let lo = ch >= 'a' && ch <= 'f';
        let hi = ch >= 'A' && ch <= 'F';
        if !digit && !lo && !hi { return false; }
    }
    return true;
}

fn handle_workspace_file_get(socket: i64, header: const u8[:], query: const u8[:], secret: const u8[:], workspace: const u8[:]) -> bool {
    if !bearer_ok(header, secret) { return respond_empty(socket, "401 Unauthorized"); }
    var cwd_q: u8[>..] = [];
    var path_q: u8[>..] = [];
    query_param(query, "cwd", cwd_q);
    if !query_param(query, "path", path_q) { return respond(socket, "400 Bad Request", "text/plain; charset=utf-8", "Missing path"); }
    var resolved: u8[>..] = [];
    var root: u8[>..] = [];
    if !resolve_target(cwd_q, path_q, workspace, resolved, root) {
        return respond(socket, "404 Not Found", "text/plain; charset=utf-8", "File not found");
    }
    if stat_kind(resolved, false) != 1 { return respond(socket, "404 Not Found", "text/plain; charset=utf-8", "Not a file"); }
    var bytes: u8[>..] = [];
    if !store::read_bounded(resolved, MAX_OFFICE_BYTES, bytes) {
        return respond(socket, "413 Payload Too Large", "text/plain; charset=utf-8", "File too large");
    }
    let base = path::base(resolved);
    var safe_name: u8[>..] = [];
    for ch in base {
        if ch >= 33 && ch <= 126 && ch != '"' && ch != '\\' && ch != ';' { safe_name.push(ch); }
    }
    let fname = if safe_name.len > 0 { safe_name[..] } else { "document" };
    let extra = str("X-Content-Type-Options: nosniff\r\nContent-Disposition: inline; filename=\"", fname, "\"\r\n");
    return respond(socket, "200 OK", mime_for(resolved), bytes[..], extra[..]);
}

fn handle_workspace_file_put(socket: i64, header: const u8[:], query: const u8[:], body: const u8[:], secret: const u8[:], workspace: const u8[:]) -> bool {
    let authed = bearer_ok(header, secret);
    if !authed { return respond_empty(socket, "401 Unauthorized"); }
    let if_match = header_value(header, "if-match");
    let has_if_match = if_match.len > 0;
    if !has_if_match { return respond_empty(socket, "428 Precondition Required"); }
    var cwd_q: u8[>..] = [];
    var path_q: u8[>..] = [];
    query_param(query, "cwd", cwd_q);
    if !query_param(query, "path", path_q) { return respond_empty(socket, "422 Unprocessable Entity"); }
    var resolved: u8[>..] = [];
    var root: u8[>..] = [];
    if !resolve_target(cwd_q, path_q, workspace, resolved, root) || stat_kind(resolved, false) != 1 {
        return respond_empty(socket, "422 Unprocessable Entity");
    }
    let main_part = office_main_part(resolved);
    if main_part.len == 0 { return respond_empty(socket, "422 Unprocessable Entity"); }
    var after_book = opc::Book { .. };
    let valid_after = check_ooxml(body, main_part, after_book);
    if !valid_after { return respond_empty(socket, "422 Unprocessable Entity"); }
    var original: u8[>..] = [];
    if !store::read_bounded(resolved, MAX_OFFICE_BYTES, original) { return respond_empty(socket, "422 Unprocessable Entity"); }
    var digest: u8[>..] = [];
    crypto::sha256_hex(original, digest);
    let expected = str("\"", digest[..], "\"");
    let same_revision = if_match == expected[..];
    var before_book = opc::Book { .. };
    let valid_before = check_ooxml(original, main_part, before_book);
    let preserved = valid_before && ooxml_parts_preserved(before_book, after_book);
    if !same_revision { return respond_empty(socket, "412 Precondition Failed"); }
    if !desktop_policy::office_replace_allowed(authed, has_if_match, same_revision, true, valid_after, preserved) {
        return respond_empty(socket, "422 Unprocessable Entity");
    }
    if !write_file_atomic(resolved, body) || !sync_file(resolved) {
        return respond_empty(socket, "500 Internal Server Error");
    }
    return respond_empty(socket, "204 No Content");
}

fn handle_office_draft(socket: i64, method: const u8[:], header: const u8[:], query: const u8[:], body: const u8[:], secret: const u8[:], workspace: const u8[:], state: const u8[:]) -> bool {
    if !bearer_ok(header, secret) { return respond_empty(socket, "401 Unauthorized"); }
    var cwd_q: u8[>..] = [];
    var path_q: u8[>..] = [];
    query_param(query, "cwd", cwd_q);
    if !query_param(query, "path", path_q) { return respond_empty(socket, "422 Unprocessable Entity"); }
    var resolved: u8[>..] = [];
    var root: u8[>..] = [];
    if !resolve_target(cwd_q, path_q, workspace, resolved, root) { return respond_empty(socket, "422 Unprocessable Entity"); }
    let main_part = office_main_part(resolved);
    let md = is_markdown_file(resolved);
    if main_part.len == 0 && !md { return respond_empty(socket, "422 Unprocessable Entity"); }
    let draft_dir = config::join_path(state, "office-drafts");
    var key: u8[>..] = [];
    crypto::sha256_hex(resolved, key);
    let draft_path = config::join_path(draft_dir, key);
    if method == "DELETE" {
        delete_file(draft_path);
        return respond_empty(socket, "204 No Content");
    }
    if method == "GET" {
        if stat_kind(draft_path, false) != 1 { return respond_empty(socket, "204 No Content"); }
        var data: u8[>..] = [];
        if !store::read_bounded(draft_path, MAX_OFFICE_BYTES + 65, data) || data.len < 64 {
            return respond_empty(socket, "422 Unprocessable Entity");
        }
        return respond(socket, "200 OK", "application/octet-stream", data[..]);
    }
    if method == "PUT" {
        let ver = header_value(header, "x-office-version");
        if !is_hex64(ver) { return respond_empty(socket, "422 Unprocessable Entity"); }
        if md {
            if body.len > MAX_MARKDOWN_BYTES || contains(body, 0) || !unicode::valid_utf8(body) {
                return respond_empty(socket, "422 Unprocessable Entity");
            }
        } else {
            var book = opc::Book { .. };
            if !check_ooxml(body, main_part, book) { return respond_empty(socket, "422 Unprocessable Entity"); }
        }
        store::private_dir(state);
        if !store::private_dir(draft_dir) { return respond_empty(socket, "500 Internal Server Error"); }
        var out: u8[>..] = [];
        out.append(ver);
        out.append(body);
        if !store::write_private(draft_path, out) { return respond_empty(socket, "500 Internal Server Error"); }
        return respond_empty(socket, "204 No Content");
    }
    return respond_empty(socket, "405 Method Not Allowed");
}

fn static_page(socket: i64, req_path: const u8[:], root: const u8[:], keep_alive: bool, is_head: bool, ok_write: bool&) -> bool {
    if req_path == "/api" || starts_with(req_path, "/api/") { return false; }
    if root.len == 0 || req_path.len == 0 || req_path.len > 2048 || !starts_with(req_path, "/") || starts_with(req_path, "//") || find(req_path, "..") >= 0 || contains(req_path, '\\') { return false; }
    let relative = if req_path == "/" { "index.html" } else { req_path[1..] };
    if path::is_abs(relative) { return false; }
    var canon_root: u8[>..] = [];
    if !realpath(root, canon_root) { return false; }
    var file = config::join_path(canon_root[..], relative);
    var is_asset = starts_with(req_path, "/assets/");
    var canon_file: u8[>..] = [];
    var contained = false;
    if stat_kind(file, false) == 1 && realpath(file, canon_file) {
        let same_root = canon_file[..] == canon_root[..];
        let under_slash = starts_with(canon_file[..], str(canon_root[..], "/")[..]);
        let under_backslash = starts_with(canon_file[..], str(canon_root[..], "\\")[..]);
        contained = desktop_policy::path_within_workspace(same_root, under_slash, under_backslash);
    }
    if !contained {
        file = config::join_path(canon_root[..], "index.html");
        is_asset = false;
    } else {
        file.clear();
        file.append(canon_file[..]);
    }
    var body: u8[>..] = [];
    if !store::read_bounded(file, 16777216, body) { return false; }
    let cache = if is_asset { "public, max-age=31536000, immutable" } else { "no-store" };
    ok_write = respond_ex(socket, "200 OK", mime_for(file), body[..], cache, "", keep_alive, is_head);
    return true;
}

// Handles a complete non-WebSocket HTTP request after headers have been read.
// Returns true when the caller may keep the TCP connection open for HTTP/1.1 Keep-Alive.
fn handle_http(socket: i64, request: const u8[:], body: const u8[:], secret: const u8[:], workspace: const u8[:], state: const u8[:], web_root: const u8[:], lan: bool = false) -> bool {
    let keep_alive = wants_keep_alive(request);
    var lan_host: u8[>..] = [];
    if lan { desktopremote::lan_host(state, lan_host); }
    if !origin_ok_host(request, lan_host[..]) { respond_empty(socket, "403 Forbidden", false); return false; }
    var method: u8[>..] = [];
    var uri: u8[>..] = [];
    if !request_line(request, method, uri) { respond(socket, "400 Bad Request", "text/plain; charset=utf-8", "Bad request\n", "", false); return false; }
    let req_path, query, _ = split_once(uri, '?');
    if req_path == "/api/health" {
        return respond(socket, "200 OK", "application/json; charset=utf-8",
            str("{\"ok\":true,\"version\":\"9.5.2\",\"buildId\":\"", build_id(), "\"}"), "", keep_alive) && keep_alive;
    }
    if req_path == "/api/auth/pair" && method[..] == "POST" {
        if !lan { return respond_empty(socket, "403 Forbidden", keep_alive) && keep_alive; }
        var session: u8[>..] = [];
        var message: u8[>..] = [];
        if desktopremote::pair(state, body, session, message) {
            return respond(socket, "200 OK", "application/json; charset=utf-8",
                str("{\"session\":", value::quoted(session[..])[..], ",\"remoteClient\":true}"), "", keep_alive) && keep_alive;
        }
        return respond(socket, "401 Unauthorized", "application/json; charset=utf-8",
            str("{\"error\":{\"message\":", value::quoted(message[..])[..], "}}"), "", keep_alive) && keep_alive;
    }
    if req_path == "/api/auth/local" && method[..] == "POST" {
        if lan { return respond_empty(socket, "403 Forbidden", keep_alive) && keep_alive; }
        var nodes: json::Node[>..] = [];
        var decoded: u8[>..] = [];
        let parsed, issue = json::parse(body, nodes, decoded);
        let token = if issue.len == 0 { value::text(parsed, "token") } else { "" };
        if secret.len > 0 && token == secret {
            return respond(socket, "200 OK", "application/json; charset=utf-8",
                str("{\"authenticated\":true,\"session\":", value::quoted(secret)[..], ",\"remoteClient\":false}"), "", keep_alive) && keep_alive;
        } else {
            return respond(socket, "401 Unauthorized", "application/json; charset=utf-8", "{\"authenticated\":false}", "", keep_alive) && keep_alive;
        }
    }
    if req_path == "/api/auth/session" && method[..] == "GET" {
        let bearer = header_value(request, "authorization");
        let token = if starts_with(bearer, "Bearer ") { bearer[7..] } else { "" };
        if lan && desktopremote::session_ok(state, token) {
            return respond(socket, "200 OK", "application/json; charset=utf-8", "{\"authenticated\":true,\"remoteClient\":true}", "", keep_alive) && keep_alive;
        }
        if !lan && secret.len > 0 && bearer_ok(request, secret) {
            return respond(socket, "200 OK", "application/json; charset=utf-8", "{\"authenticated\":true,\"remoteClient\":false}", "", keep_alive) && keep_alive;
        } else {
            return respond(socket, "401 Unauthorized", "application/json; charset=utf-8", "{\"authenticated\":false}", "", keep_alive) && keep_alive;
        }
    }
    if req_path == "/api/workspace/file" {
        if lan { return respond_empty(socket, "403 Forbidden", false) && false; }
        if method[..] == "GET" { return handle_workspace_file_get(socket, request, query, secret, workspace) && false; }
        if method[..] == "PUT" { return handle_workspace_file_put(socket, request, query, body, secret, workspace) && false; }
        respond_empty(socket, "405 Method Not Allowed", keep_alive);
        return keep_alive;
    }
    if req_path == "/api/workspace/office-draft" {
        if lan { return respond_empty(socket, "403 Forbidden", false) && false; }
        handle_office_draft(socket, method, request, query, body, secret, workspace, state);
        return false;
    }
    if req_path == "/api/koffice/frame" && method[..] == "GET" {
        if lan || !bearer_ok(request, secret) { return respond_empty(socket, "401 Unauthorized", false) && false; }
        var sid_q: u8[>..] = [];
        if !query_param(query, "session", sid_q) { return respond_empty(socket, "400 Bad Request", false) && false; }
        let sid, ok_sid = parse_int(sid_q);
        if !ok_sid || sid <= 0 { return respond_empty(socket, "400 Bad Request", false) && false; }
        let frame_file = config::join_path(config::join_path(state, "koffice-frames"), str("frame-", sid, ".png"));
        var png: u8[>..] = [];
        if !store::read_bounded(frame_file, 20971520, png) || png.len <= 8 {
            return respond_empty(socket, "404 Not Found", false) && false;
        }
        return respond_ex(socket, "200 OK", "image/png", png[..], "no-store", "", keep_alive, false) && keep_alive;
    }
    if req_path == "/api/koffice/export" && method[..] == "GET" {
        if lan || !bearer_ok(request, secret) { return respond_empty(socket, "401 Unauthorized", false) && false; }
        var sid_q: u8[>..] = [];
        if !query_param(query, "session", sid_q) { return respond_empty(socket, "400 Bad Request", false) && false; }
        let sid, ok_sid = parse_int(sid_q);
        if !ok_sid || sid <= 0 { return respond_empty(socket, "400 Bad Request", false) && false; }
        let exp_file = config::join_path(config::join_path(state, "koffice-frames"), str("export-", sid, ".bin"));
        var bytes: u8[>..] = [];
        if !store::read_bounded(exp_file, 20971520, bytes) || bytes.len == 0 {
            return respond_empty(socket, "404 Not Found", false) && false;
        }
        return respond_ex(socket, "200 OK", "application/octet-stream", bytes[..], "no-store", "", false, false) && false;
    }
    if method[..] == "GET" || method[..] == "HEAD" {
        var ok_write = false;
        if !static_page(socket, req_path, web_root, keep_alive, method[..] == "HEAD", ok_write) {
            return respond(socket, "404 Not Found", "text/plain; charset=utf-8", "Not found\n", "", keep_alive) && keep_alive;
        }
        return ok_write && keep_alive;
    }
    return respond_empty(socket, "405 Method Not Allowed", keep_alive) && keep_alive;
}
