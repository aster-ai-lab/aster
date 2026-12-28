namespace desktopws;

import std;
import net;
import net.ws;
import path;
import text.unicode;
import url;
import aster_os;
import aster_core.store_files;
import aster_core.store;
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

fn notify_started(socket: i64, result: const u8[:], used_read: bool) -> bool {
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root, issue = json::parse(result, nodes, decoded);
    if issue.len != 0 { return false; }
    let thread = json::member(root, "thread");
    let items = json::member(json::member(root, "items"), "items");
    if !thread || !items || !value::is_array(items) { return false; }
    let thread_id = value::text(thread, "id");
    var has_answer = false;
    json::each(items) { item => if value::text(item, "type") == "agent_message" { has_answer = true; } }
    if !has_answer { return true; }
    var seq = 0;
    json::each(items) { item =>
        seq++;
        let event = str("{\"event\":\"thread.event\",\"data\":{\"threadId\":", value::quoted(thread_id)[..],
            ",\"seq\":", value::number(item, "ordinal", seq), ",\"event\":{\"type\":\"item_added\",\"item\":", value::encode(item)[..], "}}}");
        if !send(socket, event) { return false; }
        if used_read && seq == 1 {
            seq++;
            let tool = str("{\"id\":\"k-read\",\"ordinal\":", seq, ",\"ts\":null,\"turnId\":null,\"type\":\"tool_call\",\"callId\":\"k-read\",\"kind\":\"read\",\"name\":\"read\",\"title\":\"read\",\"status\":\"completed\",\"input\":null,\"output\":null,\"content\":[],\"locations\":[],\"childThreadIds\":[]}");
            let tool_event = str("{\"event\":\"thread.event\",\"data\":{\"threadId\":", value::quoted(thread_id)[..],
                ",\"seq\":", seq, ",\"event\":{\"type\":\"item_added\",\"item\":", tool[..], "}}}");
            if !send(socket, tool_event) { return false; }
        }
    }
    return send(socket, str("{\"event\":\"thread.completed\",\"data\":{\"thread\":", value::encode(thread)[..], "}}"));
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

fn builtin_agent_options(out: u8[>..]&) {
    out.append("{\"options\":[");
    out.append("{\"id\":\"model\",\"name\":\"Model\",\"description\":null,\"category\":\"model\",\"currentValue\":\"kimi-03/k3.2-flash\",\"choices\":[");
    out.append("{\"value\":\"kimi-03/k3.2-flash\",\"name\":\"k3.2-flash\",\"description\":null,\"group\":\"kimi-03\",\"danger\":false}");
    out.append("]},{\"id\":\"mode\",\"name\":\"Permission mode\",\"description\":null,\"category\":\"mode\",\"currentValue\":\"default\",\"choices\":[");
    out.append("{\"value\":\"default\",\"name\":\"Normal\",\"description\":null,\"group\":null,\"danger\":false},{\"value\":\"yolo\",\"name\":\"YOLO\",\"description\":\"Run local commands on the host without approval prompts\",\"group\":null,\"danger\":true}");
    out.append("]}],\"commands\":[],\"needsSession\":false}");
}

fn read_settings_patches(state: const u8[:], idle: i64&, close: bool&, timeout: i64&, port: i64&, resume: bool&, editor: u8[>..]&, notifications: bool&, auto_title: bool&, voice_model: u8[>..]&) {
    var raw: u8[>..] = [];
    if !store::read_bounded(config::join_path(state, "desktop-settings.jsonl"), 1048576, raw) { return; }
    for line in split(raw, '\n') {
        if line.len == 0 { continue; }
        var nodes: json::Node[>..] = [];
        var decoded: u8[>..] = [];
        let request, issue = json::parse(line, nodes, decoded);
        if issue.len != 0 { continue; }
        let patch = json::member(json::member(request, "params"), "patch");
        if !patch { continue; }
        if json::member(patch, "idleReleaseMinutes") { idle = value::number(patch, "idleReleaseMinutes", idle); }
        if json::member(patch, "closeToTray") { close = value::flag(patch, "closeToTray"); }
        if json::member(patch, "confirmationTimeoutSecs") { timeout = value::number(patch, "confirmationTimeoutSecs", timeout); }
        if json::member(patch, "port") { port = value::number(patch, "port", port); }
        if json::member(patch, "remoteResume") { resume = value::flag(patch, "remoteResume"); }
        if json::member(patch, "externalEditor") { editor.clear(); editor.append(value::text(patch, "externalEditor")); }
        if json::member(patch, "notificationsEnabled") { notifications = value::flag(patch, "notificationsEnabled"); }
        if json::member(patch, "autoTitle") { auto_title = value::flag(patch, "autoTitle"); }
        let voice = json::member(patch, "voice");
        if voice && json::member(voice, "modelId") { voice_model.clear(); voice_model.append(value::text(voice, "modelId")); }
    }
}

fn default_settings(state: const u8[:], out: u8[>..]&) {
    var idle: i64 = 30;
    var close = true;
    var timeout: i64 = 1800;
    var port: i64 = 0;
    var resume = false;
    var editor: u8[>..] = [];
    var notifications = true;
    var auto_title = false;
    var voice_model: u8[>..] = [];
    read_settings_patches(state, idle, close, timeout, port, resume, editor, notifications, auto_title, voice_model);
    let editor_json: u8[>..] = if editor.len > 0 { value::quoted(editor)[..] } else { str("null") };
    let model_json: u8[>..] = if voice_model.len > 0 { value::quoted(voice_model)[..] } else { str("null") };
    out.append(str("{\"agents\":{},\"customAcpAgents\":[],\"idleReleaseMinutes\":", idle,
        ",\"closeToTray\":", close, ",\"confirmationTimeoutSecs\":", timeout, ",\"port\":", port,
        ",\"remoteResume\":", resume, ",\"externalEditor\":", editor_json[..],
        ",\"notificationsEnabled\":", notifications,
        ",\"notifications\":{\"mode\":\"native\",\"onComplete\":true,\"onInput\":true,\"onError\":true,\"backgroundOnly\":false,\"badgeEnabled\":true,\"badgeScope\":\"all\",\"badgeClear\":\"onOpen\"},\"voice\":{\"modelId\":", model_json[..],
        ",\"language\":null,\"terms\":[],\"developerTerms\":true,\"removeFillers\":true,\"endpointUrl\":null,\"endpointModel\":null,\"cleanupUrl\":null,\"cleanupModel\":null,\"cleanupInstructions\":null},\"autoTitle\":", auto_title, "}"));
}

fn update_settings(payload: const u8[:], state: const u8[:], out: u8[>..]&) -> bool {
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let request, issue = json::parse(payload, nodes, decoded);
    if issue.len != 0 || !json::member(json::member(request, "params"), "patch") { return false; }
    let file = config::join_path(state, "desktop-settings.jsonl");
    if !append_file(file, str(payload, "\n")) || !sync_file(file) { return false; }
    default_settings(state, out);
    return true;
}

fn remote_status(out: u8[>..]&) {
    out.append("{\"enabled\":false,\"port\":0,\"tailscale\":{\"installed\":false,\"running\":false,\"dnsName\":null,\"httpsReady\":false,\"serveUrl\":null},\"externalUrl\":null,\"lanUrl\":null,\"resumeError\":null,\"pairingExpiresAt\":null,\"devices\":[]}");
}

fn voice_status(out: u8[>..]&) {
    out.append("{\"supported\":false,\"installed\":false,\"installing\":false,\"ready\":false,\"mode\":\"uninstalled\",\"modelName\":\"\",\"downloadBytes\":0,\"installedBytes\":0,\"error\":null,\"activeModelId\":\"\",\"models\":[],\"languageHint\":false,\"cleanup\":false}");
}

fn storage_status(state: const u8[:], out: u8[>..]&) {
    let folder = str("{\"path\":", value::quoted(state)[..], ",\"bytes\":0,\"custom\":false}");
    out.append(str("{\"data\":", folder[..], ",\"quickChats\":", folder[..], ",\"earlierQuickChats\":[],\"voice\":", folder[..], ",\"dataParts\":[]}"));
}

fn fs_list(payload: const u8[:], workspace: const u8[:], out: u8[>..]&) -> bool {
    let requested = field(payload, "path");
    let source = if requested.len > 0 { requested } else { workspace };
    var resolved: u8[>..] = [];
    if !realpath(source, resolved) || stat_kind(resolved, false) != 2 { return false; }
    var rows: dirscan::Entry[>..] = [];
    if !dirscan::read(resolved, rows) || rows.len > 10000 { return false; }
    sort(rows[..]) { a, b => a.kind == 2 || (a.kind == b.kind && compare(a.name[..], b.name[..]) < 0) }
    out.append("{\"path\":"); out.append(value::quoted(resolved)[..]);
    let parent = path::dir(resolved);
    if parent.len == 0 || parent[..] == resolved[..] { out.append(",\"parent\":null"); }
    else { out.append(",\"parent\":"); out.append(value::quoted(parent)[..]); }
    out.append(",\"entries\":[");
    var first = true;
    for row in rows {
        if !first { out.push(','); }
        first = false;
        let full = config::join_path(resolved, row.name);
        format(out, "{\"name\":", value::quoted(row.name)[..], ",\"path\":",
            value::quoted(full)[..], ",\"isDir\":", if row.kind == 2 { "true" } else { "false" }, "}");
    }
    out.append("]}");
    return true;
}

fn workspace_file(payload: const u8[:], workspace: const u8[:], out: u8[>..]&) -> bool {
    let requested = field(payload, "path");
    if requested.len == 0 || requested.len > 4096 || contains(requested, 0) { return false; }
    let cwd = field(payload, "cwd");
    let base = if cwd.len > 0 { cwd } else { workspace };
    let candidate = if path::is_abs(requested) { str(requested) } else { config::join_path(base, requested) };
    var resolved: u8[>..] = [];
    if !realpath(candidate, resolved) { return false; }
    if stat_kind(resolved, false) == 2 {
        out.append(str("{\"path\":", value::quoted(requested)[..], ",\"resolvedPath\":", value::quoted(resolved)[..],
            ",\"sizeBytes\":0,\"content\":{\"kind\":\"directory\"}}"));
        return true;
    }
    if stat_kind(resolved, false) != 1 || stat_size(resolved, false) > 262144 { return false; }
    var text: u8[>..] = [];
    if !store::read_bounded(resolved, 262144, text) || !unicode::valid_utf8(text) { return false; }
    out.append(str("{\"path\":", value::quoted(requested)[..], ",\"resolvedPath\":", value::quoted(resolved)[..],
        ",\"sizeBytes\":", stat_size(resolved, false), ",\"content\":{\"kind\":\"text\",\"text\":",
        value::quoted(text)[..], ",\"language\":null,\"truncated\":false}}"));
    return true;
}

fn workspace_save(payload: const u8[:], workspace: const u8[:]) -> bool {
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let request, issue = json::parse(payload, nodes, decoded);
    if issue.len != 0 { return false; }
    let params = json::member(request, "params");
    guard params else { return false; }
    let requested = value::text(params, "path");
    let original = value::text(params, "original");
    let text = value::text(params, "text");
    let cwd = value::text(params, "cwd");
    if requested.len == 0 || requested.len > 4096 || text.len > 262144 || !unicode::valid_utf8(text) { return false; }
    let base = if cwd.len > 0 { cwd } else { workspace };
    let candidate = if path::is_abs(requested) { str(requested) } else { config::join_path(base, requested) };
    var resolved: u8[>..] = [];
    if !realpath(candidate, resolved) || stat_kind(resolved, false) != 1 { return false; }
    var workspace_root: u8[>..] = [];
    if !realpath(workspace, workspace_root) { return false; }
    let slash_root = str(workspace_root[..], "/");
    let backslash_root = str(workspace_root[..], "\\");
    if resolved[..] != workspace_root[..] && !starts_with(resolved, slash_root[..]) && !starts_with(resolved, backslash_root[..]) { return false; }
    var current: u8[>..] = [];
    if !store::read_bounded(resolved, 262144, current) || current[..] != original[..] { return false; }
    return store::write_private(resolved, text) && sync_file(resolved);
}

fn fs_find_walk(root: const u8[:], directory: const u8[:], needle: const u8[:], depth: i64, limit: i64,
                paths: u8[>..]&, directories: u8[>..]&, count: i64&, first_path: bool&, first_directory: bool&) {
    if depth > 12 || count >= limit { return; }
    {
        var rows: dirscan::Entry[>..] = [];
        if !dirscan::read(directory, rows) { return; }
        for row in rows {
            if count >= limit { break; }
            if row.name == ".git" || row.name == "node_modules" || row.name == "target" { continue; }
            let full = config::join_path(directory, row.name);
            var relative: u8[>..] = [];
            if !path::relative(root, full, relative) { continue; }
            var lowered = str(relative[..]);
            to_lower(lowered[..]);
            if find(lowered[..], needle) >= 0 {
                if row.kind == 2 {
                    if !first_directory { directories.push(','); }
                    first_directory = false;
                    directories.append(value::quoted(relative)[..]);
                } else {
                    if !first_path { paths.push(','); }
                    first_path = false;
                    paths.append(value::quoted(relative)[..]);
                }
                count++;
            }
        }
    }
}

fn fs_find(payload: const u8[:], workspace: const u8[:], out: u8[>..]&) -> bool {
    let requested = field(payload, "cwd");
    let query = field(payload, "query");
    let base = if requested.len > 0 { requested } else { workspace };
    if query.len == 0 || query.len > 256 { return false; }
    var root: u8[>..] = [];
    if !realpath(base, root) || stat_kind(root, false) != 2 { return false; }
    var needle = str(query); to_lower(needle[..]);
    var paths: u8[>..] = [];
    var directories: u8[>..] = [];
    var count: i64 = 0;
    var first_path = true;
    var first_directory = true;
    fs_find_walk(root, root, needle, 0, 100, paths, directories, count, first_path, first_directory);
    var top: dirscan::Entry[>..] = [];
    if dirscan::read(root, top) {
        for row in top {
            if count >= 100 { break; }
            if row.kind != 2 || row.name == ".git" || row.name == "node_modules" || row.name == "target" { continue; }
            fs_find_walk(root, config::join_path(root, row.name), needle, 1, 100, paths, directories, count, first_path, first_directory);
        }
    }
    format(out, "{\"paths\":[", paths[..], "],\"directories\":[", directories[..], "]}");
    return true;
}

fn thread_summary(thread_id: const u8[:], workspace: const u8[:], state: const u8[:], out: u8[>..]&) {
    var dir: u8[>..] = [];
    var archived = false;
    var pinned = false;
    if store::locate(state, workspace, thread_id, dir) { desktopdata::thread_flags(dir, archived, pinned); }
    format(out, "{\"id\":", value::quoted(thread_id)[..], ",\"agentId\":\"aster\",\"nativeId\":",
        value::quoted(thread_id)[..], ",\"title\":\"\",\"preview\":null,\"cwd\":", value::quoted(workspace)[..],
        ",\"createdAt\":null,\"updatedAt\":0,\"source\":\"aster\",\"origin\":null,\"status\":\"idle\",\"live\":false,\"resumable\":true,",
        "\"parent\":null,\"childCount\":0,\"model\":null,\"archived\":", archived, ",\"pinned\":", pinned, ",\"internal\":false,\"unseenFailureId\":null}");
}

fn native_thread_id(thread_id: const u8[:]) -> const u8[:] {
    return if starts_with(thread_id, "aster:") { thread_id[6..] } else { thread_id };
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
    if method == "threads.open" {
        var summary: u8[>..] = [];
        let thread_id = field(payload, "threadId");
        thread_summary(native_thread_id(thread_id), workspace, state, summary);
        var items: u8[>..] = [];
        if !desktopdata::thread_items(native_thread_id(thread_id), workspace, state, items) { return send(socket, str("{\"id\":", id, ",\"error\":{\"code\":\"not_found\",\"message\":\"Thread unavailable\"}}")); }
        var item_nodes: json::Node[>..] = [];
        var item_text: u8[>..] = [];
        let item_root, item_issue = json::parse(items, item_nodes, item_text);
        if item_issue.len != 0 { return send(socket, str("{\"id\":", id, ",\"error\":{\"code\":\"internal\",\"message\":\"Invalid K session items\"}}")); }
        return send(socket, str("{\"id\":", id, ",\"result\":{\"thread\":", summary[..],
            ",\"items\":", value::encode(json::member(item_root, "items"))[..], ",\"hasMore\":false,\"seq\":0,\"options\":[],\"commands\":[],\"usage\":{\"lastTurn\":null,\"total\":null,\"rateLimits\":[]},\"queue\":[],\"queuePaused\":false}}"));
    }
    if method == "threads.close" { return send(socket, str("{\"id\":", id, ",\"result\":{}}")); }
    if method == "threads.start" {
        var result: u8[>..] = [];
        var used_read = false;
        if !desktopdata::thread_start(payload, workspace, state, result, used_read) {
            return send(socket, str("{\"id\":", id, ",\"error\":{\"code\":\"bad_request\",\"message\":\"Unable to create K session\"}}"));
        }
        if !send(socket, str("{\"id\":", id, ",\"result\":", result[..], "}")) { return false; }
        return notify_started(socket, result, used_read);
    }
    if method == "threads.send" {
        if !desktopdata::thread_send(native_thread_id(field(payload, "threadId")), payload, workspace, state) {
            return send(socket, str("{\"id\":", id, ",\"error\":{\"code\":\"bad_request\",\"message\":\"Unable to persist K message\"}}"));
        }
        return send(socket, str("{\"id\":", id, ",\"result\":{}}"));
    }
    if method == "threads.items" {
        var items: u8[>..] = [];
        if !desktopdata::thread_items(native_thread_id(field(payload, "threadId")), workspace, state, items) { return send(socket, str("{\"id\":", id, ",\"error\":{\"code\":\"not_found\",\"message\":\"Thread unavailable\"}}")); }
        return send(socket, str("{\"id\":", id, ",\"result\":", items[..], "}"));
    }
    if method == "threads.turns" {
        var turns: u8[>..] = [];
        let thread_id = native_thread_id(field(payload, "threadId"));
        if !desktopdata::thread_turns(thread_id, workspace, state, turns) { return send(socket, str("{\"id\":", id, ",\"error\":{\"code\":\"not_found\",\"message\":\"Thread unavailable\"}}")); }
        return send(socket, str("{\"id\":", id, ",\"result\":", turns[..], "}"));
    }
    if method == "threads.find" {
        var result: u8[>..] = [];
        if !desktopdata::thread_find(native_thread_id(field(payload, "threadId")), workspace, state, payload, result) {
            return send(socket, str("{\"id\":", id, ",\"error\":{\"code\":\"bad_request\",\"message\":\"Thread search unavailable\"}}"));
        }
        return send(socket, str("{\"id\":", id, ",\"result\":", result[..], "}"));
    }
    if method == "threads.raw" {
        var result: u8[>..] = [];
        if !desktopdata::thread_raw(native_thread_id(field(payload, "threadId")), workspace, state, result) {
            return send(socket, str("{\"id\":", id, ",\"error\":{\"code\":\"not_found\",\"message\":\"Thread log unavailable\"}}"));
        }
        return send(socket, str("{\"id\":", id, ",\"result\":", result[..], "}"));
    }
    if method == "threads.deletePreview" {
        return send(socket, str("{\"id\":", id, ",\"result\":[]}"));
    }
    if method == "threads.update" {
        var result: u8[>..] = [];
        if !desktopdata::thread_update(native_thread_id(field(payload, "threadId")), workspace, state, payload, result) {
            return send(socket, str("{\"id\":", id, ",\"error\":{\"code\":\"bad_request\",\"message\":\"Unable to update K session\"}}"));
        }
        return send(socket, str("{\"id\":", id, ",\"result\":", result[..], "}"));
    }
    if method == "threads.delete" {
        if !desktopdata::thread_delete(native_thread_id(field(payload, "threadId")), workspace, state) {
            return send(socket, str("{\"id\":", id, ",\"error\":{\"code\":\"internal\",\"message\":\"Unable to delete K session\"}}"));
        }
        return send(socket, str("{\"id\":", id, ",\"result\":{}}"));
    }
    if method == "threads.active" { return send(socket, str("{\"id\":", id, ",\"result\":{\"threads\":[],\"nextCursor\":null}}")); }
    if method == "agents.list" || method == "agents.refresh" {
        var agents: u8[>..] = [];
        builtin_agents(product, agents);
        return send(socket, str("{\"id\":", id, ",\"result\":", agents[..], "}"));
    }
    if method == "agents.options" {
        var options: u8[>..] = [];
        builtin_agent_options(options);
        return send(socket, str("{\"id\":", id, ",\"result\":", options[..], "}"));
    }
    if method == "projects.list" {
        return send(socket, str("{\"id\":", id, ",\"result\":{\"projects\":[{\"path\":", value::quoted(workspace)[..],
            ",\"name\":", value::quoted(path::base(workspace))[..], ",\"exists\":true,\"pinned\":false,\"hidden\":false,\"added\":false,\"threadCount\":0,\"lastActivityAt\":null,\"rootThreadCount\":0,\"lastRootActivityAt\":null}]}}"));
    }
    if method == "settings.get" {
        var result: u8[>..] = [];
        default_settings(state, result);
        return send(socket, str("{\"id\":", id, ",\"result\":", result[..], "}"));
    }
    if method == "settings.update" {
        var result: u8[>..] = [];
        if !update_settings(payload, state, result) {
            return send(socket, str("{\"id\":", id, ",\"error\":{\"code\":\"bad_request\",\"message\":\"Invalid K settings patch\"}}"));
        }
        return send(socket, str("{\"id\":", id, ",\"result\":", result[..], "}"));
    }
    if method == "prefs.get" { return send(socket, str("{\"id\":", id, ",\"result\":{\"prefs\":{}}}")); }
    if method == "remote.status" || method == "remote.set" {
        var result: u8[>..] = [];
        remote_status(result);
        return send(socket, str("{\"id\":", id, ",\"result\":", result[..], "}"));
    }
    if method == "voice.status" {
        var result: u8[>..] = [];
        voice_status(result);
        return send(socket, str("{\"id\":", id, ",\"result\":", result[..], "}"));
    }
    if method == "storage.status" {
        var result: u8[>..] = [];
        storage_status(state, result);
        return send(socket, str("{\"id\":", id, ",\"result\":", result[..], "}"));
    }
    if method == "fs.list" {
        var result: u8[>..] = [];
        if !fs_list(payload, workspace, result) {
            return send(socket, str("{\"id\":", id, ",\"error\":{\"code\":\"bad_request\",\"message\":\"Directory unavailable\"}}"));
        }
        return send(socket, str("{\"id\":", id, ",\"result\":", result[..], "}"));
    }
    if method == "workspace.readFile" {
        var result: u8[>..] = [];
        if !workspace_file(payload, workspace, result) {
            return send(socket, str("{\"id\":", id, ",\"error\":{\"code\":\"bad_request\",\"message\":\"File unavailable\"}}"));
        }
        return send(socket, str("{\"id\":", id, ",\"result\":", result[..], "}"));
    }
    if method == "workspace.saveFile" {
        if !workspace_save(payload, workspace) {
            return send(socket, str("{\"id\":", id, ",\"error\":{\"code\":\"conflict\",\"message\":\"Workspace file changed or is unavailable\"}}"));
        }
        return send(socket, str("{\"id\":", id, ",\"result\":{}}"));
    }
    if method == "fs.find" {
        var result: u8[>..] = [];
        if !fs_find(payload, workspace, result) {
            return send(socket, str("{\"id\":", id, ",\"error\":{\"code\":\"bad_request\",\"message\":\"File search unavailable\"}}"));
        }
        return send(socket, str("{\"id\":", id, ",\"result\":", result[..], "}"));
    }
    if method == "push.status" || method == "push.subscribe" || method == "push.unsubscribe" {
        return send(socket, str("{\"id\":", id, ",\"result\":{\"available\":false,\"publicKey\":null,\"subscribed\":false}}"));
    }
    if method == "workspace.watch" || method == "app.presence" || method == "prefs.set" {
        return send(socket, str("{\"id\":", id, ",\"result\":{}}"));
    }
    if method == "app.setBadge" { return send(socket, str("{\"id\":", id, ",\"result\":{}}")); }
    if method == "spirits" { return send(socket, str("{\"id\":", id, ",\"result\":[]}")); }
    if method == "app.checkUpdate" {
        return send(socket, str("{\"id\":", id, ",\"result\":{\"currentVersion\":\"k\",\"latestVersion\":null,\"available\":false,\"canAutoInstall\":false,\"releaseUrl\":null,\"notes\":null,\"publishedAt\":null}}"));
    }
    if method == "workspace.worktrees" {
        return send(socket, str("{\"id\":", id, ",\"result\":{\"isRepo\":false,\"mainRoot\":null,\"worktrees\":[]}}"));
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
