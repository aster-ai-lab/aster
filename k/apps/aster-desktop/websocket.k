// Multi-client WebSocket transport & single-owner central event loop for K Desktop Host.
namespace desktopws;

import std;
import os;
import net;
import net.ws;
import json;
import path;
import time;
import uuid;
import channel;
import text.unicode;
import aster_core.config;
import aster_core.config_paths;
import aster_core.stdio_rpc;
import aster_core.store;
import aster_core.store_files;
import aster_core.value;
import .policy;
import .events;
import .koffice;
import .http;
import .data;
import .acp_runtime;
import .harnesses;
import .connections;
import .providers;
import .history;
import .claude_runtime;
import .codex_runtime;
import .window;
import .voice;
import .remote;
import .catalog;

const MAX_FRAME = 33554432;
const MAX_CLIENTS = 64;
const MAX_THREADS = 32;
const MAX_SUBS = 32;

struct Sub {
    active: bool = false,
    thread_id: u8[..160] = "",
    last_seq: i64 = 0,
}

struct Client {
    connection: i64 = 0,
    active: bool = false,
    socket: i64 = 0,
    authenticated: bool = false,
    hello: bool = false,
    lan: bool = false,
    subs: Sub[MAX_SUBS] = [Sub { .. }; MAX_SUBS],
}

struct LiveThread {
    active: bool = false,
    agent_id: u8[..64] = "aster",
    id: u8[..160] = "",
    native_id: u8[..128] = "",
    cwd: u8[..4096] = "",
    title: u8[..512] = "",
    preview: u8[..1024] = "",
    model: u8[..256] = "",
    mode: u8[..64] = "yolo",
    pending_permission: i64 = -1,
    turn_state: i64 = 0, // 0=idle, 1=running, 2=awaiting_input, 3=stopping
    seq: i64 = 0,
    ordinal: i64 = 0,
    turn_counter: i64 = 0,
    current_turn_id: u8[..64] = "",
    active_msg_slot: i64 = -1,
    active_msg_id: u8[..64] = "",
    active_msg_ord: i64 = 0,
    active_thought_slot: i64 = -1,
    active_thought_id: u8[..64] = "",
    active_thought_ord: i64 = 0,
    cmd_ch: channel::ByteChannel = channel::ByteChannel { id: 0 },
    worker_thread: i64 = 0,
    acp_alive: bool = false,
    release_after_turn: bool = false,
    last_error: bool = false,
    archived: bool = false,
    pinned: bool = false,
    created_here: bool = false,
}

struct ItemSlot {
    thread_slot: i64 = -1,
    start: i64 = 0,
    length: i64 = 0,
    ordinal: i64 = 0,
    call_id: u8[..128] = "",
}

struct TextChunk {
    thread_slot: i64 = -1,
    kind: i64 = 0, // 0=msg, 1=thought
    start: i64 = 0,
    length: i64 = 0,
}

struct RawSlot {
    thread_slot: i64 = -1,
    start: i64 = 0,
    length: i64 = 0,
}

// Single-owner root container for all mutable desktop host state.
root struct Hub {
    clients: Client[MAX_CLIENTS] = [Client { .. }; MAX_CLIENTS],
    active_clients: i64 = 0,
    threads: LiveThread[MAX_THREADS] = [LiveThread { .. }; MAX_THREADS],
    items: ItemSlot[>..] = [],
    item_pool: u8[>..] = [],
    chunks: TextChunk[>..] = [],
    chunk_pool: u8[>..] = [],
    raws: RawSlot[>..] = [],
    raw_pool: u8[>..] = [],
    commands_start: i64[MAX_THREADS] = [0; MAX_THREADS],
    commands_len: i64[MAX_THREADS] = [0; MAX_THREADS],
    commands_pool: u8[>..] = [],
    standby_active: bool = false,
    standby_warm: bool = false,
    standby_thread: i64 = 0,
    standby_assign_ch: channel::ByteChannel = channel::ByteChannel { id: 0 },
    standby_warm_ch: channel::ByteChannel = channel::ByteChannel { id: 0 },
    standby_cmd_ch: channel::ByteChannel = channel::ByteChannel { id: 0 },
    standby_ready_ch: channel::ByteChannel = channel::ByteChannel { id: 0 },
    standby_cwd: u8[..4096] = "",
    needs_compact: bool = false,
}

fn spawn_standby(hub: Hub&, workspace: const u8[:], state: const u8[:], product: const u8[:]) {
    if hub.standby_active { return; }
    var acp_bin: u8[>..] = [];
    if !desktopacp::find_acp_binary(acp_bin) { return; }
    let assign_ch = channel::open_bytes(1, 1048576);
    let warm_ch = channel::open_bytes(1, 64);
    let cmd_ch = channel::open_bytes(32, 1048576);
    let ready_ch = channel::open_bytes(1, 512);
    let cfg = desktopacp::StandbyConfig {
        cwd: workspace,
        state: state,
        product: product,
        assign_ch: assign_ch,
        warm_ch: warm_ch,
        cmd_ch: cmd_ch,
        ready_ch: ready_ch,
    };
    hub.standby_thread = thread_spawn(desktopacp::standby_worker, copy(cfg));
    hub.standby_assign_ch = assign_ch;
    hub.standby_warm_ch = warm_ch;
    hub.standby_cmd_ch = cmd_ch;
    hub.standby_ready_ch = ready_ch;
    hub.standby_cwd.clear();
    hub.standby_cwd.append(workspace[..min(workspace.len, 4096)]);
    hub.standby_warm = false;
    hub.standby_active = true;
}

fn invalidate_standby(hub: Hub&, workspace: const u8[:], state: const u8[:], product: const u8[:]) {
    if hub.standby_active {
        channel::close(hub.standby_assign_ch);
        if hub.standby_thread != 0 { thread_wait(hub.standby_thread); }
        channel::release(hub.standby_assign_ch);
        channel::release(hub.standby_warm_ch);
        channel::close(hub.standby_cmd_ch);
        channel::release(hub.standby_cmd_ch);
        channel::release(hub.standby_ready_ch);
        hub.standby_active = false;
        hub.standby_warm = false;
        hub.standby_thread = 0;
    }
    spawn_standby(hub, workspace, state, product);
}

// A changed account policy applies at the next turn, without interrupting
// an in-flight prompt or its permission response.
fn release_workers(hub: Hub&, agents: json::Node?, all: bool, only: const u8[:] = "") {
    for i in MAX_THREADS {
        let agent = hub.threads[i].agent_id[..];
        if !hub.threads[i].acp_alive || (!all && agent != only && !json::member(agents, agent)) { continue; }
        if hub.threads[i].turn_state == 0 { channel::close(hub.threads[i].cmd_ch); }
        else { hub.threads[i].release_after_turn = true; }
    }
}

fn poll_standby(hub: Hub&) {
    if !hub.standby_active || hub.standby_warm { return; }
    var msg: u8[>..] = [];
    let got = channel::try_recv(hub.standby_warm_ch, msg);
    if got == 1 {
        if msg[..] == "WARM" {
            hub.standby_warm = true;
        } else {
            channel::close(hub.standby_assign_ch);
            if hub.standby_thread != 0 { thread_wait(hub.standby_thread); }
            channel::release(hub.standby_assign_ch);
            channel::release(hub.standby_warm_ch);
            channel::close(hub.standby_cmd_ch);
            channel::release(hub.standby_cmd_ch);
            channel::release(hub.standby_ready_ch);
            hub.standby_active = false;
            hub.standby_thread = 0;
        }
    }
}

fn claim_standby(hub: Hub&, slot: i64, cwd: const u8[:], session_id: const u8[:], new_session: bool,
                 model: const u8[:], mode: const u8[:], prompt: const u8[:], resume_interrupted: bool, need_ready: bool,
                 workspace: const u8[:], state: const u8[:], product: const u8[:],
                 out_cmd_ch: channel::ByteChannel&, out_ready_ch: channel::ByteChannel&, out_worker: i64&) -> bool {
    poll_standby(hub);
    if !hub.standby_active || !hub.standby_warm { return false; }
    if !need_ready {
        channel::close(hub.standby_ready_ch);
        channel::release(hub.standby_ready_ch);
        hub.standby_ready_ch = channel::ByteChannel { id: 0 };
    }
    let payload = str("{\"slot\":", slot, ",\"cwd\":", value::quoted(cwd)[..],
        ",\"session_id\":", value::quoted(session_id)[..],
        ",\"new_session\":", new_session,
        ",\"model\":", value::quoted(model)[..],
        ",\"mode\":", value::quoted(mode)[..],
        ",\"prompt\":", value::quoted(prompt)[..],
        ",\"resume_interrupted\":", resume_interrupted,
        ",\"need_ready\":", need_ready, "}");
    if channel::try_send(hub.standby_assign_ch, payload[..]) != 1 { return false; }
    out_cmd_ch = hub.standby_cmd_ch;
    out_ready_ch = hub.standby_ready_ch;
    out_worker = hub.standby_thread;
    // standby_worker releases assign_ch after receiving the payload; warm_ch is already drained.
    channel::release(hub.standby_warm_ch);
    hub.standby_active = false;
    hub.standby_warm = false;
    hub.standby_thread = 0;
    // Immediately replenish a fresh standby ACP process in the background for the next session.
    spawn_standby(hub, workspace, state, product);
    return true;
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

fn upgrade(socket: i64, header: const u8[:], secret: const u8[:], authenticated: bool&, state: const u8[:] = "", lan: bool = false) -> bool {
    var lan_host: u8[>..] = [];
    if lan { desktopremote::lan_host(state, lan_host); }
    if !desktophttp::origin_ok_host(header, lan_host[..]) { return desktophttp::respond_empty(socket, "403 Forbidden") && false; }
    let request, _, found = split_once(header, '\n');
    if !found { return desktophttp::respond(socket, "400 Bad Request", "text/plain; charset=utf-8", "") && false; }
    let method, rest, first = split_once(trim(request), ' ');
    let uri, version, second = split_once(rest, ' ');
    if !first || !second || method != "GET" || trim(version) != "HTTP/1.1" {
        return desktophttp::respond(socket, "400 Bad Request", "text/plain; charset=utf-8", "") && false;
    }
    let req_path, _, _ = split_once(uri, '?');
    if req_path != "/api/ws" {
        return desktophttp::respond(socket, "404 Not Found", "text/plain; charset=utf-8", "") && false;
    }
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
        return desktophttp::respond(socket, "400 Bad Request", "text/plain; charset=utf-8", "") && false;
    }
    var auth_header = false;
    authenticated = header_authorized(header, secret, auth_header);
    if lan {
        authenticated = false;
        let auth = desktophttp::header_value(header, "authorization");
        if starts_with(auth, "Bearer ") && desktopremote::session_ok(state, auth[7..]) { authenticated = true; }
        if auth.len > 0 && !authenticated {
            return desktophttp::respond(socket, "401 Unauthorized", "text/plain; charset=utf-8", "") && false;
        }
    } else if secret.len > 0 && auth_header && !authenticated {
        return desktophttp::respond(socket, "401 Unauthorized", "text/plain; charset=utf-8", "") && false;
    }
    var accept: u8[>..] = [];
    ws::accept_key(key, accept);
    let answer = str("HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Accept: ",
        accept[..], "\r\n\r\n");
    return desktophttp::write_all(socket, answer);
}

fn send_frame(socket: i64, opcode: u8, payload: const u8[:]) -> bool {
    var frame: u8[>..] = [];
    ws::encode_frame(opcode, payload, true, false, [0; 4], frame);
    return desktophttp::write_all(socket, frame);
}

fn send_text(socket: i64, payload: const u8[:]) -> bool {
    return send_frame(socket, ws::OP_TEXT, payload);
}

fn installed_codex_candidate(state: const u8[:], candidate: const u8[:]) -> bool {
    var paths: u8[>..] = [];
    desktopharness::codex_candidates(paths, state, true);
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root, issue = json::parse(paths, nodes, decoded);
    if issue.len != 0 || !value::is_array(root) { return false; }
    guard root else { return false; }
    var entry = root.first;
    while entry {
        let binary, valid = json::as_string(entry);
        if valid && candidate == binary[..] { return true; }
        entry .= entry.next;
    }
    return false;
}

fn codex_candidate_results(paths: const u8[:], cwd: const u8[:], session_id: const u8[:], state: const u8[:], out: u8[>..]&) {
    out.clear();
    out.append("[");
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root, issue = json::parse(paths, nodes, decoded);
    var first = true;
    if issue.len == 0 && value::is_array(root) {
        guard root else { out.push(']'); return; }
        var entry = root.first;
        while entry {
            let binary, valid = json::as_string(entry);
            if valid && binary.len > 0 {
                var probe_result: u8[>..] = [];
                var source: u8[>..] = [];
                desktopharness::codex_source(binary[..], source, state);
                if session_id.len == 0 {
                    var detected: u8[>..] = [];
                    desktopcodex::cli_version(binary, state, detected);
                    desktopcodex::append_probe_result(probe_result, binary, source[..], "",
                        if detected.len > 0 { "unverified" } else { "unavailable" }, detected[..],
                        if detected.len > 0 { "" } else { "version_unavailable" }, desktopcodex::CODEX_PROBE_MS);
                } else {
                    desktopcodex::probe(binary[..], cwd, session_id, state, probe_result);
                }
                var probe_nodes: json::Node[>..] = [];
                var probe_decoded: u8[>..] = [];
                let probe, probe_issue = json::parse(probe_result, probe_nodes, probe_decoded);
                let capability = if probe_issue.len == 0 { value::text(probe, "capability") } else { "unavailable" };
                let reason = if probe_issue.len == 0 { value::text(probe, "failureReason") } else { "probe_failed" };
                var version = str(value::text(probe, "version"));
                if version.len == 0 && session_id.len > 0 && capability != "unavailable" && capability != "timeout" {
                    desktopcodex::cli_version(binary, state, version);
                }
                let encoded_version: u8[>..] = if version.len > 0 && version.len <= 128 && config::clean(version) { value::quoted(version) } else { str("null") };
                if !first { out.push(','); }
                first = false;
                format(out, "{\"candidatePath\":", value::quoted(binary[..])[..],
                    ",\"candidateSource\":", value::quoted(source[..])[..],
                    ",\"version\":", encoded_version[..],
                    ",\"capability\":", value::quoted(if capability.len > 0 { capability[..] } else { "unavailable" })[..],
                    ",\"failureReason\":");
                if reason.len > 0 { out.append(value::quoted(reason[..])[..]); } else { out.append("null"); }
                format(out, ",\"probeDeadlineMs\":", desktopcodex::CODEX_PROBE_MS, "}");
            }
            entry .= entry.next;
        }
    }
    out.push(']');
}

fn reply_rpc_error(sock: i64, id: const u8[:], code: const u8[:], message: const u8[:]) {
    send_text(sock, str("{\"id\":", id[..], ",\"error\":{\"code\":", value::quoted(code)[..],
        ",\"message\":", value::quoted(message)[..], "}}"));
}

fn reply_unsupported(sock: i64, id: const u8[:], method: const u8[:]) {
    reply_rpc_error(sock, id, "unsupported_method", str(method, " is not available on the K Desktop Host"));
}

fn unsupported_rpc(method: const u8[:]) -> bool {
    return method == "agents.mentions" || method == "projects.archiveThreads" ||
        method == "threads.updateQueue" || method == "threads.cancelQueued" ||
        method == "threads.rollback" || method == "threads.rewindFiles" ||
        method == "threads.sideQuestion" || method == "workspace.watch" || method == "workspace.terminal";
}

// Per-connection WebSocket reader thread. Never writes to socket directly after upgrade.
fn read_loop(socket: i64, header: const u8[:], initial: const u8[:], secret: const u8[:], state: const u8[:] = "", lan: bool = false) {
    var authenticated = false;
    if !upgrade(socket, header, secret, authenticated, state, lan) {
        net::close(socket);
        return;
    }
    let ack = channel::open_bytes(1, 64);
    defer channel::release(ack);
    desktopev::post(desktopev::HostEvent {
        kind: desktopev::WS_OPENED,
        socket: socket,
        flag: authenticated,
        extra: if lan { "1" } else { "" },
        mailbox: ack,
        ..
    });
    var ack_buf: u8[>..] = [];
    while true {
        let got = channel::try_recv(ack, ack_buf);
        if got < 0 { net::close(socket); return; }
        if got == 1 { break; }
        sleep_ms(1);
    }
    let slot, ok_slot = parse_int(ack_buf);
    if !ok_slot || slot < 0 {
        net::close(socket);
        return;
    }
    var raw: u8[>..] = [];
    if initial.len > 0 { raw.append(initial); }
    var frame = ws::Frame { .. };
    var frag_buf: u8[>..] = [];
    var frag_active = false;
    var cursor = 0;
    loop {
        let decoded = ws::decode_frame(raw[cursor..], MAX_FRAME, frame);
        if decoded == 0 {
            if cursor > 0 {
                var rest = str(raw[cursor..]);
                raw.clear();
                raw.append(rest[..]);
                cursor = 0;
            }
            if raw.len > MAX_FRAME + 32 { break; }
            let ready = net::poll_read(socket, 20000);
            if ready < 0 { break; }
            if ready == 0 {
                desktopev::post(desktopev::HostEvent {
                    kind: desktopev::WS_CONTROL,
                    slot: slot,
                    code: ws::OP_PING,
                    ..
                });
                continue;
            }
            if net::read(socket, raw, 65536) <= 0 { break; }
            continue;
        }
        if decoded < 0 || !frame.masked || frame.consumed <= 0 { break; }
        cursor += frame.consumed;
        if frame.opcode == ws::OP_CLOSE { break; }
        if frame.opcode == ws::OP_PING {
            desktopev::post(desktopev::HostEvent {
                kind: desktopev::WS_CONTROL,
                slot: slot,
                code: ws::OP_PONG,
                data: copy(frame.payload),
                ..
            });
            continue;
        }
        if frame.opcode == ws::OP_PONG { continue; }
        if frame.opcode == ws::OP_TEXT {
            if frame.fin {
                frag_active = false;
                frag_buf.clear();
                if !unicode::valid_utf8(frame.payload) { break; }
                desktopev::post(desktopev::HostEvent {
                    kind: desktopev::WS_RPC,
                    slot: slot,
                    data: copy(frame.payload),
                    ..
                });
            } else {
                frag_active = true;
                frag_buf.clear();
                frag_buf.append(frame.payload);
            }
        } else if frame.opcode == 0 && frag_active {
            if frag_buf.len + frame.payload.len > MAX_FRAME { break; }
            frag_buf.append(frame.payload);
            if frame.fin {
                frag_active = false;
                if !unicode::valid_utf8(frag_buf) { break; }
                desktopev::post(desktopev::HostEvent {
                    kind: desktopev::WS_RPC,
                    slot: slot,
                    data: frag_buf[..],
                    ..
                });
                frag_buf.clear();
            }
        } else {
            break;
        }
    }
    desktopev::post(desktopev::HostEvent {
        kind: desktopev::WS_CLOSED,
        slot: slot,
        ..
    });
}

fn native_thread_id(thread_id: const u8[:]) -> const u8[:] {
    let separator = find(thread_id, ":");
    return if separator > 0 && separator + 1 < thread_id.len { thread_id[separator + 1..] } else { thread_id };
}

fn status_name(st: i64) -> const u8[:] {
    if st == 1 || st == 3 { return "running"; }
    if st == 2 { return "awaiting_input"; }
    return "idle";
}

fn format_live_summary(th: const LiveThread&, out: u8[>..]&) {
    let model_json: u8[>..] = if th.model.len > 0 { value::quoted(th.model)[..] } else { str("null") };
    let preview_json: u8[>..] = if th.preview.len > 0 { value::quoted(th.preview)[..] } else { str("null") };
    format(out, "{\"id\":", value::quoted(th.id)[..],
        ",\"agentId\":", value::quoted(th.agent_id)[..], ",\"nativeId\":", value::quoted(th.native_id)[..],
        ",\"title\":", value::quoted(th.title)[..],
        ",\"preview\":", preview_json[..],
        ",\"cwd\":", value::quoted(th.cwd)[..],
        ",\"createdAt\":null,\"updatedAt\":0,\"source\":", value::quoted(th.agent_id)[..], ",\"origin\":null,\"status\":",
        value::quoted(if th.turn_state == 0 && th.last_error { "error" } else { status_name(th.turn_state) })[..],
        ",\"live\":", th.acp_alive,
        ",\"resumable\":", if th.agent_id == "aster" { "true" } else { "false" }, ",\"parent\":null,\"childCount\":0,\"model\":", model_json[..],
        ",\"archived\":", th.archived, ",\"pinned\":", th.pinned,
        ",\"internal\":false,\"unseenFailureId\":null}");
}

fn push_item(hub: Hub&, slot: i64, ordinal: i64, call_id: const u8[:], item_json: const u8[:]) -> i64 {
    let start = hub.item_pool.len;
    hub.item_pool.append(item_json);
    var entry = ItemSlot { thread_slot: slot, start: start, length: item_json.len, ordinal: ordinal, .. };
    if call_id.len > 0 { entry.call_id.append(call_id[..min(call_id.len, 128)]); }
    let idx = hub.items.len;
    hub.items.push(entry);
    return idx;
}

fn update_item(hub: Hub&, idx: i64, item_json: const u8[:]) {
    if idx < 0 || idx >= hub.items.len { return; }
    let start = hub.item_pool.len;
    hub.item_pool.append(item_json);
    hub.items[idx].start = start;
    hub.items[idx].length = item_json.len;
}

fn item_slice(hub: const Hub&, idx: i64) -> const u8[:] {
    let it = hub.items[idx];
    return hub.item_pool[it.start..it.start + it.length];
}

fn clear_thread_items(hub: Hub&, slot: i64) {
    for i in hub.items.len {
        if hub.items[i].thread_slot == slot { hub.items[i].thread_slot = -1; }
    }
    for i in hub.chunks.len {
        if hub.chunks[i].thread_slot == slot { hub.chunks[i].thread_slot = -1; }
    }
    for i in hub.raws.len {
        if hub.raws[i].thread_slot == slot { hub.raws[i].thread_slot = -1; }
    }
    hub.needs_compact = true;
}

fn compact_pools_if_idle(hub: Hub&) {
    if !hub.needs_compact { return; }
    hub.needs_compact = false;
    var live_items = false;
    for i in hub.items.len { if hub.items[i].thread_slot >= 0 { live_items = true; break; } }
    if !live_items { hub.items.clear(); hub.item_pool.clear(); }
    var live_chunks = false;
    for i in hub.chunks.len { if hub.chunks[i].thread_slot >= 0 { live_chunks = true; break; } }
    if !live_chunks { hub.chunks.clear(); hub.chunk_pool.clear(); }
    var live_raws = false;
    for i in hub.raws.len { if hub.raws[i].thread_slot >= 0 { live_raws = true; break; } }
    if !live_raws { hub.raws.clear(); hub.raw_pool.clear(); }
}

fn format_items_array(hub: const Hub&, slot: i64, out: u8[>..]&) {
    out.push('[');
    var first = true;
    let th = hub.threads[slot];
    let tj = turn_id_json(th);
    for it, idx in hub.items {
        if it.thread_slot != slot { continue; }
        if !first { out.push(','); }
        first = false;
        if idx == th.active_msg_slot {
            var text: u8[>..] = [];
            collect_chunks(hub, slot, 0, text);
            format(out, "{\"id\":", value::quoted(th.active_msg_id)[..],
                ",\"ordinal\":", th.active_msg_ord,
                ",\"ts\":null,\"turnId\":", tj[..], ",\"type\":\"agent_message\",\"text\":",
                value::quoted(text)[..], ",\"streaming\":true}");
        } else if idx == th.active_thought_slot {
            var text: u8[>..] = [];
            collect_chunks(hub, slot, 1, text);
            format(out, "{\"id\":", value::quoted(th.active_thought_id)[..],
                ",\"ordinal\":", th.active_thought_ord,
                ",\"ts\":null,\"turnId\":", tj[..], ",\"type\":\"reasoning\",\"text\":",
                value::quoted(text)[..], ",\"streaming\":true}");
        } else {
            out.append(hub.item_pool[it.start..it.start + it.length]);
        }
    }
    out.push(']');
}

fn collect_chunks(hub: const Hub&, slot: i64, kind: i64, out: u8[>..]&) {
    out.clear();
    for ch in hub.chunks {
        if ch.thread_slot == slot && ch.kind == kind {
            out.append(hub.chunk_pool[ch.start..ch.start + ch.length]);
        }
    }
}

fn clear_chunks(hub: Hub&, slot: i64, kind: i64) {
    for i in hub.chunks.len {
        if hub.chunks[i].thread_slot == slot && hub.chunks[i].kind == kind {
            hub.chunks[i].thread_slot = -1;
        }
    }
    hub.needs_compact = true;
}

fn append_chunk(hub: Hub&, slot: i64, kind: i64, text: const u8[:]) {
    let start = hub.chunk_pool.len;
    hub.chunk_pool.append(text);
    hub.chunks.push(TextChunk { thread_slot: slot, kind: kind, start: start, length: text.len });
}

fn find_tool_item(hub: const Hub&, slot: i64, call_id: const u8[:]) -> i64 {
    for it, i in hub.items {
        if it.thread_slot == slot && it.call_id[..] == call_id { return i; }
    }
    return -1;
}

fn normalize_tool_kind(raw: const u8[:]) -> const u8[:] {
    if raw == "read" || raw == "edit" || raw == "delete" || raw == "move" || raw == "search" ||
       raw == "execute" || raw == "think" || raw == "fetch" || raw == "agent" || raw == "mcp" {
        return raw;
    }
    return "other";
}

fn normalize_tool_status(raw: const u8[:]) -> const u8[:] {
    if raw == "pending" || raw == "in_progress" || raw == "completed" || raw == "failed" || raw == "cancelled" {
        return raw;
    }
    return "in_progress";
}

fn map_tool_content(node: json::Node?, out: u8[>..]&) {
    out.append("[");
    guard node else { out.push(']'); return; }
    if !value::is_array(node) { out.push(']'); return; }
    var first = true;
    json::each(node) { entry =>
        let etype = value::text(entry, "type");
        if etype == "content" {
            let inner = json::member(entry, "content");
            let text = value::text(inner, "text");
            if text.len > 0 {
                if !first { out.push(','); }
                first = false;
                format(out, "{\"type\":\"text\",\"text\":", value::quoted(text)[..], "}");
            }
        } else if etype == "diff" {
            if !first { out.push(','); }
            first = false;
            let p = value::text(entry, "path");
            let old_node = json::member(entry, "oldText");
            let new_node = json::member(entry, "newText");
            let old_json: u8[>..] = if old_node { value::encode(old_node) } else { str("null") };
            let new_json: u8[>..] = if new_node { value::encode(new_node) } else { str("null") };
            format(out, "{\"type\":\"diff\",\"path\":", value::quoted(p)[..],
                ",\"oldText\":", old_json[..], ",\"newText\":", new_json[..], ",\"unified\":null}");
        } else if etype == "text" {
            if !first { out.push(','); }
            first = false;
            format(out, "{\"type\":\"text\",\"text\":", value::quoted(value::text(entry, "text"))[..], "}");
        }
    }
    out.push(']');
}

fn map_locations(node: json::Node?, out: u8[>..]&) {
    out.append("[");
    guard node else { out.push(']'); return; }
    if !value::is_array(node) { out.push(']'); return; }
    var first = true;
    json::each(node) { entry =>
        let p = value::text(entry, "path");
        if p.len > 0 {
            if !first { out.push(','); }
            first = false;
            let line_node = json::member(entry, "line");
            let line_json: u8[>..] = if line_node { value::encode(line_node) } else { str("null") };
            format(out, "{\"path\":", value::quoted(p)[..], ",\"line\":", line_json[..], "}");
        }
    }
    out.push(']');
}

fn subscribe_client(c: Client&, thread_id: const u8[:], start_seq: i64) {
    for i in MAX_SUBS {
        if c.subs[i].active && c.subs[i].thread_id[..] == thread_id {
            c.subs[i].last_seq = start_seq;
            return;
        }
    }
    for i in MAX_SUBS {
        if !c.subs[i].active {
            c.subs[i].active = true;
            c.subs[i].thread_id.clear();
            c.subs[i].thread_id.append(thread_id);
            c.subs[i].last_seq = start_seq;
            return;
        }
    }
}

fn unsubscribe_client(c: Client&, thread_id: const u8[:]) {
    for i in MAX_SUBS {
        if c.subs[i].active && c.subs[i].thread_id[..] == thread_id {
            c.subs[i].active = false;
            c.subs[i].thread_id.clear();
            c.subs[i].last_seq = 0;
        }
    }
}

fn broadcast_thread_event(hub: Hub&, slot: i64, event_json: const u8[:]) {
    if hub.threads[slot].seq >= 999999999 { return; }
    let next_seq = desktop_policy::seq_next(hub.threads[slot].seq);
    hub.threads[slot].seq = next_seq;
    let frame = str("{\"event\":\"thread.event\",\"data\":{\"threadId\":", value::quoted(hub.threads[slot].id)[..],
        ",\"seq\":", next_seq, ",\"event\":", event_json, "}}");
    for i in MAX_CLIENTS {
        if !hub.clients[i].active { continue; }
        for s in MAX_SUBS {
            if !hub.clients[i].subs[s].active || hub.clients[i].subs[s].thread_id[..] != hub.threads[slot].id[..] { continue; }
            if desktop_policy::event_deliverable(hub.clients[i].hello, true, hub.clients[i].subs[s].last_seq, next_seq) {
                hub.clients[i].subs[s].last_seq = next_seq;
                send_text(hub.clients[i].socket, frame[..]);
            }
        }
    }
}

fn broadcast_all(hub: Hub&, frame: const u8[:]) {
    for i in MAX_CLIENTS {
        if hub.clients[i].active && hub.clients[i].hello {
            send_text(hub.clients[i].socket, frame);
        }
    }
}

fn find_live(hub: const Hub&, thread_id: const u8[:]) -> i64 {
    let native = native_thread_id(thread_id);
    for i in MAX_THREADS {
        if hub.threads[i].active && (hub.threads[i].id[..] == thread_id || hub.threads[i].native_id[..] == native) {
            return i;
        }
    }
    return -1;
}

fn alloc_live(hub: const Hub&) -> i64 {
    for i in MAX_THREADS {
        if !hub.threads[i].active && !hub.threads[i].acp_alive { return i; }
    }
    for i in MAX_THREADS {
        if hub.threads[i].turn_state == 0 && !hub.threads[i].acp_alive { return i; }
    }
    return -1;
}

fn turn_id_json(th: const LiveThread&) -> u8[>..] {
    return if th.current_turn_id.len > 0 { value::quoted(th.current_turn_id) } else { str("null") };
}

fn finalize_streaming_items(hub: Hub&, slot: i64) {
    let tj = turn_id_json(hub.threads[slot]);
    if hub.threads[slot].active_thought_slot >= 0 {
        var text: u8[>..] = [];
        collect_chunks(hub, slot, 1, text);
        let updated = str("{\"id\":", value::quoted(hub.threads[slot].active_thought_id)[..],
            ",\"ordinal\":", hub.threads[slot].active_thought_ord,
            ",\"ts\":null,\"turnId\":", tj[..], ",\"type\":\"reasoning\",\"text\":",
            value::quoted(text)[..], ",\"streaming\":false}");
        update_item(hub, hub.threads[slot].active_thought_slot, updated[..]);
        broadcast_thread_event(hub, slot, str("{\"type\":\"item_updated\",\"item\":", updated[..], "}")[..]);
        hub.threads[slot].active_thought_slot = -1;
        hub.threads[slot].active_thought_id.clear();
        clear_chunks(hub, slot, 1);
    }
    if hub.threads[slot].active_msg_slot >= 0 {
        var text: u8[>..] = [];
        collect_chunks(hub, slot, 0, text);
        let updated = str("{\"id\":", value::quoted(hub.threads[slot].active_msg_id)[..],
            ",\"ordinal\":", hub.threads[slot].active_msg_ord,
            ",\"ts\":null,\"turnId\":", tj[..], ",\"type\":\"agent_message\",\"text\":",
            value::quoted(text)[..], ",\"streaming\":false}");
        update_item(hub, hub.threads[slot].active_msg_slot, updated[..]);
        broadcast_thread_event(hub, slot, str("{\"type\":\"item_updated\",\"item\":", updated[..], "}")[..]);
        hub.threads[slot].active_msg_slot = -1;
        hub.threads[slot].active_msg_id.clear();
        clear_chunks(hub, slot, 0);
    }
}

fn extract_content(params: json::Node?, agent: const u8[:], out: u8[>..]&, blocks: u8[>..]&) -> bool {
    let content = json::member(params, "content");
    guard content else { return false; }
    if !value::is_array(content) { return false; }
    var image = false;
    blocks.append("[");
    json::each(content) { part =>
        let kind = value::text(part, "type");
        if kind == "text" {
            out.append(value::text(part, "text"));
        } else if kind == "image" {
            if agent == "codex" || agent == "claude" || value::text(part, "data").len == 0 { return false; }
            image = true;
        }
        if kind == "text" || kind == "image" {
            if blocks.len > 1 { blocks.append(","); }
            blocks.append(value::encode(part)[..]);
        }
    }
    blocks.append("]");
    return (out.len > 0 || image) && out.len <= 1048576 && blocks.len <= 8384512;
}

fn start_thread(hub: Hub&, cidx: i64, id: const u8[:], input: json::Node?, workspace: const u8[:],
                state: const u8[:], product: const u8[:], native_id: u8[>..]&, next_tasks: u8[>..]&) -> bool {
    let automatic = cidx < 0;
    let sock = if automatic { -1 } else { hub.clients[cidx].socket };
    let task_run = next_tasks.len > 0;
    let requested_agent = value::text(input, "agentId");
    let agent_id = if requested_agent.len > 0 { requested_agent } else { "aster" };
    var text: u8[>..] = [];
    var blocks: u8[>..] = [];
    if !extract_content(input, agent_id, text, blocks) {
        if !automatic { send_text(sock, str("{\"id\":", id[..], ",\"error\":{\"code\":\"bad_request\",\"message\":\"Missing, unsupported or oversized message content\"}}")); }
        return false;
    }
    if !desktopharness::known(agent_id) {
        if !automatic { send_text(sock, str("{\"id\":", id[..], ",\"error\":{\"code\":\"agent_unavailable\",\"message\":\"Unknown harness\"}}")); }
        return false;
    }
    var discovered_binary: u8[>..] = [];
    if !desktopharness::settings(state, agent_id).enabled {
        if !automatic { reply_rpc_error(sock, id[..], "agent_unavailable", "Harness is disabled"); }
        return false;
    }
    let installed = agent_id == "aster" || desktopharness::resolve_binary(agent_id, discovered_binary, state);
    if !installed {
        if !automatic { send_text(sock, str("{\"id\":", id[..], ",\"error\":{\"code\":\"agent_unavailable\",\"message\":", value::quoted(str("Harness is not installed: ", agent_id)[..]), "}}")); }
        return false;
    }
    let req_cwd = value::text(input, "cwd");
    let base = if req_cwd.len > 0 { req_cwd } else { workspace };
    let opts = json::member(input, "options");
    let model = value::text(opts, "model");
    let mode = value::text(opts, "mode");
    var servers: u8[>..] = [];
    if json::member(opts, "connector") {
        let selected = value::text(opts, "connector");
        if automatic || task_run || hub.clients[cidx].lan || agent_id != "aster" || selected.len == 0 ||
           !desktopcatalog::market(state, null, selected, servers) {
            if !automatic { reply_rpc_error(sock, id, "forbidden", "Select an installed connector in a local Aster chat"); }
            return false;
        }
    }
    let slot = alloc_live(hub);
    if slot < 0 {
        if !automatic { send_text(sock, str("{\"id\":", id[..], ",\"error\":{\"code\":\"busy\",\"message\":\"Too many active threads\"}}")); }
        return false;
    }
    var acp_bin: u8[>..] = [];
    let has_acp = desktopharness::is_acp(agent_id) && ((agent_id == "aster" && desktopacp::find_acp_binary(acp_bin)) || (agent_id != "aster" && discovered_binary.len > 0));
    if task_run {
        if !has_acp && agent_id != "claude" && agent_id != "codex" && agent_id != "gemini" {
            if !automatic { reply_rpc_error(sock, id[..], "agent_unavailable", "Task harness unavailable"); }
            return false;
        }
        if !desktopcatalog::persist_tasks(state, next_tasks[..]) {
            if !automatic { reply_rpc_error(sock, id[..], "internal", "Unable to record task run"); }
            return false;
        }
    }
    clear_thread_items(hub, slot);
    hub.commands_start[slot] = 0;
    hub.commands_len[slot] = 0;
    var cmd_ch = channel::ByteChannel { id: 0 };
    var ready_ch = channel::ByteChannel { id: 0 };
    var worker: i64 = 0;
    var acp_started = false;
    var quick_state: u8[>..] = [];
    desktopacp::quick_chat_root(state, quick_state);
    let runtime_state = if agent_id == "aster" { quick_state[..] } else { state };
    if has_acp && agent_id == "aster" {
        let mode_val = if mode.len > 0 { str(mode) } else { str("yolo") };
        let claimed = servers.len == 0 && claim_standby(hub, slot, base, native_id[..], true, model, mode_val[..], blocks[..], false, false,
            workspace, state, product, cmd_ch, ready_ch, worker);
        if !claimed {
            cmd_ch = channel::open_bytes(32, 1048576);
            let launch = desktopacp::Launch {
                slot: slot,
                agent_id: agent_id,
                cwd: base,
                state: state,
                session_id: native_id[..],
                new_session: true,
                model: model,
                mode: mode_val[..],
                prompt: blocks[..],
                servers: servers[..],
                product: product,
                cmd_ch: cmd_ch,
                ready_ch: channel::ByteChannel { id: 0 },
            };
            worker = thread_spawn(desktopacp::session_worker, copy(launch));
        }
        acp_started = true;
    } else if agent_id == "gemini" || (desktopharness::is_acp(agent_id) && agent_id != "aster") {
        cmd_ch = channel::open_bytes(32, 1048576);
        let launch = desktopacp::Launch {
            slot: slot,
            agent_id: agent_id,
            cwd: base,
            state: state,
            session_id: native_id[..],
            new_session: true,
            model: model,
            mode: if mode.len > 0 { str(mode) } else { "yolo" },
            prompt: blocks[..],
            product: product,
            cmd_ch: cmd_ch,
            ready_ch: channel::ByteChannel { id: 0 },
        };
        worker = thread_spawn(desktopacp::session_worker, copy(launch));
        acp_started = true;
    } else if agent_id == "claude" {
        cmd_ch = channel::open_bytes(32, 1048576);
        let launch = desktopclaude::Launch { slot: slot, cwd: base, state: state, session_id: native_id[..], model: model, mode: if mode.len > 0 { str(mode) } else { "default" }, prompt: text[..], cmd_ch: cmd_ch, ready_ch: channel::ByteChannel { id: 0 } };
        worker = thread_spawn(desktopclaude::session_worker, copy(launch));
        acp_started = true;
    } else if agent_id == "codex" {
        cmd_ch = channel::open_bytes(32, 1048576);
        let launch = desktopcodex::Launch { slot: slot, cwd: base, state: state, session_id: native_id[..], model: model, mode: if mode.len > 0 { str(mode) } else { "default" }, prompt: text[..], cmd_ch: cmd_ch, ready_ch: channel::ByteChannel { id: 0 } };
        worker = thread_spawn(desktopcodex::session_worker, copy(launch));
        acp_started = true;
    }
    if !acp_started {
        if cmd_ch.id != 0 {
            channel::close(cmd_ch);
            channel::release(cmd_ch);
        }
        let facts = str("{\"seq\":1,\"type\":\"user.message\",\"key\":\"m-1\",\"cause\":null,\"payload\":{\"kind\":\"text\",\"text\":",
            value::quoted(text)[..], "}}\n");
        let history = str("{\"role\":\"user\",\"content\":", value::quoted(text)[..], "}");
        var dir: u8[>..] = [];
        if !store::create(runtime_state, base, native_id, "k", dir, "interactive", facts, history) {
            send_text(sock, str("{\"id\":", id[..], ",\"error\":{\"code\":\"internal\",\"message\":\"Unable to create K session\"}}"));
            return false;
        }
    }
    let thread_id = str(agent_id, ":", native_id[..]);
    hub.threads[slot] = LiveThread {
        active: true,
        agent_id: agent_id,
        turn_state: if acp_started { 1 } else { 0 },
        seq: 0,
        ordinal: 1,
        turn_counter: 1,
        active_msg_slot: -1,
        active_thought_slot: -1,
        cmd_ch: if acp_started { cmd_ch } else { channel::ByteChannel { id: 0 } },
        worker_thread: worker,
        acp_alive: acp_started,
        created_here: true,
        release_after_turn: automatic,
        ..
    };
    hub.threads[slot].id.append(thread_id[..]);
    hub.threads[slot].native_id.append(native_id[..]);
    hub.threads[slot].cwd.append(base);
    hub.threads[slot].current_turn_id.append("m-1");
    hub.threads[slot].preview.append(text[..min(text.len, 240)]);
    var initial_title: u8[>..] = [];
    if task_run { initial_title.append(value::text(input, "title")); }
    else { desktopdata::default_title_from_text(text[..], initial_title); }
    if initial_title.len > 0 { hub.threads[slot].title.append(initial_title[..]); }
    if model.len > 0 { hub.threads[slot].model.append(model); }
    if mode.len > 0 { hub.threads[slot].mode.clear(); hub.threads[slot].mode.append(mode); }
    let user_item = str("{\"id\":\"m-1\",\"ordinal\":1,\"ts\":null,\"turnId\":\"m-1\",\"type\":\"user_message\",\"content\":", blocks[..], "}");
    push_item(hub, slot, 1, "", user_item[..]);
    var items_arr: u8[>..] = [];
    format_items_array(hub, slot, items_arr);
    if !acp_started {
        desktopdata::save_items_snapshot(runtime_state, base, native_id[..], items_arr[..]);
        desktopdata::save_default_title(runtime_state, base, native_id[..], hub.threads[slot].title[..]);
    }
    if !automatic { subscribe_client(hub.clients[cidx], thread_id[..], 0); }
    var summary: u8[>..] = [];
    format_live_summary(hub.threads[slot], summary);
    if !automatic {
        if task_run {
            send_text(sock, str("{\"id\":", id[..], ",\"result\":{\"savedId\":null,\"tasks\":", next_tasks[..], "}}"));
        } else {
            send_text(sock, str("{\"id\":", id[..], ",\"result\":{\"thread\":", summary[..],
                ",\"items\":{\"items\":", items_arr[..], ",\"hasMore\":false}}}"));
        }
    }
    broadcast_all(hub, str("{\"event\":\"threads.upserted\",\"data\":{\"threads\":[", summary[..], "]}}")[..]);
    return true;
}

fn dispatch_due(hub: Hub&, workspace: const u8[:], state: const u8[:], product: const u8[:], at: i64) {
    var id: u8[>..] = [];
    desktopcatalog::due_task(state, at, id);
    if id.len == 0 { return; }
    var native: u8[>..] = [];
    uuid::format(uuid::v4(), native);
    var start: u8[>..] = [];
    var next: u8[>..] = [];
    if desktopcatalog::prepare_run(state, id[..], native[..], start, next, true) {
        var nodes: json::Node[>..] = [];
        var decoded: u8[>..] = [];
        let params, err = json::parse(start, nodes, decoded);
        if params && err.len == 0 && start_thread(hub, -1, "", params, workspace, state, product, native, next) { return; }
    }
    // A missing executable or removed project must not block later tasks.
    next.clear();
    if desktopcatalog::prepare_run(state, id[..], "", start, next, true, true) {
        desktopcatalog::persist_tasks(state, next[..]);
    }
}

fn handle_rpc(hub: Hub&, ko: desktopkoffice::Bridge&, ko_peer: rpc::Peer&, cidx: i64, payload: const u8[:],
              workspace: const u8[:], state: const u8[:], product: const u8[:], secret: const u8[:]) {
    let sock = hub.clients[cidx].socket;
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let req, err = json::parse(payload, nodes, decoded);
    if err.len != 0 {
        send_text(sock, "{\"id\":null,\"error\":{\"code\":\"bad_request\",\"message\":\"Invalid JSON RPC frame\"}}");
        return;
    }
    let id_node = json::member(req, "id");
    let method = value::text(req, "method");
    if !id_node || method.len == 0 {
        send_text(sock, "{\"id\":null,\"error\":{\"code\":\"invalid_request\",\"message\":\"Missing id or method\"}}");
        return;
    }
    let id = value::encode(id_node);
    let params = json::member(req, "params");
    let is_hello = method == "app.hello";
    let session_param = if is_hello { value::text(params, "session") } else { "" };
    let token_matches = if hub.clients[cidx].lan {
        desktopremote::session_ok(state, session_param)
    } else {
        secret.len == 0 || session_param == secret
    };
    if !desktop_policy::rpc_allowed(secret.len > 0 || hub.clients[cidx].lan, hub.clients[cidx].authenticated, hub.clients[cidx].hello, is_hello, token_matches) {
        if !hub.clients[cidx].hello && !is_hello {
            send_text(sock, str("{\"id\":", id[..], ",\"error\":{\"code\":\"bad_request\",\"message\":\"Call app.hello first\"}}"));
        } else if hub.clients[cidx].hello && is_hello {
            send_text(sock, str("{\"id\":", id[..], ",\"error\":{\"code\":\"bad_request\",\"message\":\"app.hello already completed\"}}"));
        } else {
            send_text(sock, str("{\"id\":", id[..], ",\"error\":{\"code\":\"unauthorized\",\"message\":\"Valid session required\"}}"));
        }
        return;
    }
    if is_hello {
        if value::number(params, "protocolVersion", -1) != 1 {
            send_text(sock, str("{\"id\":", id[..], ",\"error\":{\"code\":\"bad_request\",\"message\":\"Expected protocol version 1\"}}"));
            return;
        }
        hub.clients[cidx].authenticated = true;
        hub.clients[cidx].hello = true;
        var platform: u8[>..] = [];
        host_os(platform);
        send_text(sock, str("{\"id\":", id[..], ",\"result\":{\"version\":\"9.5.2\",\"protocolVersion\":1,\"platform\":",
            value::quoted(platform)[..], ",\"product\":", value::quoted(product)[..],
            ",\"hostname\":\"\",\"homeDir\":", value::quoted(workspace)[..],
            ",\"dataDir\":", value::quoted(state)[..],
            ",\"quickChatDirs\":[],\"builtinAgentIds\":[\"aster\",\"claude\",\"codex\",\"gemini\",\"devin\",\"opencode\",\"cursor\",\"copilot\",\"goose\",\"cline\",\"kimi\",\"qwen-code\",\"droid\",\"amp\",\"auggie\",\"vibe\",\"kilo\",\"grok\",\"deepseek\",\"codebuddy\",\"pi\"],\"manageHost\":",
            !hub.clients[cidx].lan, ",\"remoteClient\":",
            hub.clients[cidx].lan, ",\"core\":\"k\"}}"));
        return;
    }
    if method == "app.ping" { send_text(sock, str("{\"id\":", id[..], ",\"result\":{}}")); return; }
    if unsupported_rpc(method) {
        reply_unsupported(sock, id[..], method);
        return;
    }
    if method == "agents.refresh" && !hub.clients[cidx].lan {
        let task = AsyncRpcTask { connection: hub.clients[cidx].connection, cidx: cidx, id: id[..], method: method, arg1: "", arg2: "", workspace: workspace, product: product, state: state };
        thread_spawn(async_rpc_worker, copy(task));
        return;
    }
    if method == "agents.list" || method == "agents.refresh" {
        var out: u8[>..] = [];
        let probe = desktopharness::CodeBuddyProbe { .. };
        desktopharness::agents_json(product, out, state, probe);
        send_text(sock, str("{\"id\":", id[..], ",\"result\":", out[..], "}"));
        return;
    }
    if method == "agents.probe" || method == "agents.switch_and_retry" {
        let codex = desktopharness::settings(state, "codex");
        if !codex.enabled || (!codex.access.history && (method == "agents.switch_and_retry" || value::text(params, "sessionId").len > 0)) {
            reply_rpc_error(sock, id[..], "forbidden", "Codex invocation or session history is disabled in client access settings");
            return;
        }
    }
    if starts_with(method, "threads.") {
        let scoped_id = value::text(params, "threadId");
        let colon = find(scoped_id, ":");
        let source = if colon > 0 { scoped_id[..colon] } else { "" };
        if source == "claude" || source == "codex" {
            let active = find_live(hub, scoped_id);
            if (active < 0 || !hub.threads[active].created_here) && !desktopharness::settings(state, source).access.history {
                reply_rpc_error(sock, id[..], "forbidden", "This client's native history is disabled in client access settings");
                return;
            }
        }
    }
    if method == "agents.probe" {
        let agent_id = value::text(params, "agentId");
        if agent_id.len > 0 && agent_id != "codex" {
            reply_rpc_error(sock, id[..], "bad_request", "Only the Codex harness supports capability probes");
            return;
        }
        if hub.clients[cidx].lan {
            reply_rpc_error(sock, id[..], "forbidden", "Codex probes require a local connection");
            return;
        }
        let session_id = value::text(params, "sessionId");
        let requested_cwd = value::text(params, "cwd");
        let base = if requested_cwd.len > 0 { requested_cwd } else { workspace };
        let enumerate = value::flag(params, "enumerateCandidates");
        let sid = json::member(params, "sessionId");
        let versions_only = enumerate && agent_id == "codex" && sid && value::encode(sid)[..] == "null";
        if session_id.len == 0 && !versions_only {
            reply_rpc_error(sock, id[..], "bad_request", "Missing sessionId");
            return;
        }
        if enumerate {
            let task = AsyncRpcTask { connection: hub.clients[cidx].connection, cidx: cidx, id: id[..], method: method, arg1: base, arg2: session_id, workspace: workspace, product: product, state: state, include_alternatives: value::flag(params, "includeAlternatives") };
            thread_spawn(async_rpc_worker, copy(task));
            return;
        }
        var candidates: u8[>..] = [];
        desktopharness::codex_candidates(candidates, state);
        var binary: u8[>..] = [];
        if !desktopharness::resolve_binary("codex", binary, state) {
            var missing: u8[>..] = [];
            desktopcodex::append_probe_result(missing, "", "", session_id, "unavailable", "", "not_found", desktopcodex::CODEX_PROBE_MS);
            missing.resize(missing.len - 1, 0);
            missing.append(",\"candidatePaths\":");
            missing.append(candidates[..]);
            missing.push('}');
            send_text(sock, str("{\"id\":", id[..], ",\"result\":", missing[..], "}"));
            return;
        }
        let requested_path = value::text(params, "candidatePath");
        if requested_path.len > 0 && requested_path != binary[..] {
            reply_rpc_error(sock, id[..], "candidate_not_selected", "Explicit Codex executable configuration is authoritative");
            return;
        }
        var probe_result: u8[>..] = [];
        desktopcodex::probe(binary[..], base[..], session_id[..], state[..], probe_result);
        if probe_result.len > 0 && probe_result[probe_result.len - 1] == '}' {
            probe_result.resize(probe_result.len - 1, 0);
            probe_result.append(",\"candidatePaths\":");
            probe_result.append(candidates[..]);
            probe_result.push('}');
        }
        send_text(sock, str("{\"id\":", id[..], ",\"result\":", probe_result[..], "}"));
        return;
    }
    if method == "agents.switch_and_retry" {
        let agent_id = value::text(params, "agentId");
        let tid = value::text(params, "threadId");
        let separator = find(tid, ":");
        let requested_agent = if separator > 0 { tid[..separator] } else { agent_id };
        let native = if separator > 0 && separator + 1 < tid.len { tid[separator + 1..] } else { "" };
        let draft = value::text(params, "draft");
        if (agent_id.len > 0 && agent_id != "codex") || requested_agent != "codex" || native.len == 0 {
            reply_rpc_error(sock, id[..], "bad_request", "switch_and_retry requires a Codex thread");
            return;
        }
        if draft.len == 0 || draft.len > 1048576 {
            reply_rpc_error(sock, id[..], "bad_request", "Draft must contain between 1 and 1048576 bytes");
            return;
        }
        var selected: u8[>..] = [];
        if !desktopharness::resolve_binary("codex", selected, state) {
            var unavailable: u8[>..] = [];
            desktopcodex::append_switch_result(unavailable, tid, native, draft, "", "", "rejected", "not_found", false);
            send_text(sock, str("{\"id\":", id[..], ",\"result\":", unavailable[..], "}"));
            return;
        }
        let requested_path = value::text(params, "candidatePath");
        let candidate = if requested_path.len > 0 { requested_path } else { selected[..] };
        var source: u8[>..] = [];
        desktopharness::codex_source(candidate, source, state);
        if candidate != selected[..] {
            var mismatch: u8[>..] = [];
            desktopcodex::append_switch_result(mismatch, tid, native, draft, candidate, source[..], "rejected", "candidate_not_selected", false);
            send_text(sock, str("{\"id\":", id[..], ",\"result\":", mismatch[..], "}"));
            return;
        }
        let lidx = find_live(hub, tid);
        if lidx >= 0 && hub.threads[lidx].acp_alive {
            var busy: u8[>..] = [];
            desktopcodex::append_switch_result(busy, tid, native, draft, candidate, source[..], "rejected", "thread_busy", false);
            send_text(sock, str("{\"id\":", id[..], ",\"result\":", busy[..], "}"));
            return;
        }
        if lidx < 0 && !desktophistory::exists("codex", native) {
            var missing: u8[>..] = [];
            desktopcodex::append_switch_result(missing, tid, native, draft, candidate, source[..], "rejected", "not_resumable", false);
            send_text(sock, str("{\"id\":", id[..], ",\"result\":", missing[..], "}"));
            return;
        }
        let requested_cwd = value::text(params, "cwd");
        let base = if lidx >= 0 && hub.threads[lidx].cwd.len > 0 { hub.threads[lidx].cwd[..] }
                   else if requested_cwd.len > 0 { requested_cwd } else { workspace };
        var probe_result: u8[>..] = [];
        if !desktopcodex::probe(candidate, base, native, state, probe_result) {
            var probe_nodes: json::Node[>..] = [];
            var probe_decoded: u8[>..] = [];
            let probe_doc, probe_error = json::parse(probe_result, probe_nodes, probe_decoded);
            let reason = if probe_error.len == 0 { value::text(probe_doc, "failureReason") } else { "probe_failed" };
            var stable_reason: u8[>..] = [];
            if reason.len > 0 { stable_reason.append(reason); }
            var rejected: u8[>..] = [];
            desktopcodex::append_switch_result(rejected, tid, native, draft, candidate, source[..], "rejected",
                if stable_reason.len > 0 { stable_reason[..] } else { "incompatible" }, false);
            send_text(sock, str("{\"id\":", id[..], ",\"result\":", rejected[..], "}"));
            return;
        }
        let slot = if lidx >= 0 { lidx } else { alloc_live(hub) };
        if slot < 0 {
            var busy: u8[>..] = [];
            desktopcodex::append_switch_result(busy, tid, native, draft, candidate, source[..], "rejected", "busy", false);
            send_text(sock, str("{\"id\":", id[..], ",\"result\":", busy[..], "}"));
            return;
        }
        let cmd_ch = channel::open_bytes(32, 1048576);
        let ready_ch = channel::open_bytes(1, 512);
        let launch = desktopcodex::Launch {
            slot: slot,
            cwd: base,
            state: state,
            session_id: native,
            binary: candidate,
            model: if lidx >= 0 { hub.threads[lidx].model[..] } else { "" },
            mode: if lidx >= 0 { hub.threads[lidx].mode[..] } else { "default" },
            prompt: "",
            cmd_ch: cmd_ch,
            ready_ch: ready_ch,
        };
        let worker = thread_spawn(desktopcodex::session_worker, copy(launch));
        var ready_raw: u8[>..] = [];
        var ready_ok = false;
        var resumed_id: u8[>..] = [];
        for _ in 0..8000 {
            let got = channel::try_recv(ready_ch, ready_raw);
            if got == 1 {
                if starts_with(ready_raw, "OK:") && ready_raw.len > 3 {
                    resumed_id.append(ready_raw[3..]);
                    ready_ok = true;
                }
                break;
            }
            if got < 0 { break; }
            sleep_ms(1);
        }
        channel::release(ready_ch);
        if !ready_ok {
            channel::try_send(cmd_ch, "{\"op\":\"detach\"}");
            channel::close(cmd_ch);
            thread_wait(worker);
            channel::release(cmd_ch);
            var failed: u8[>..] = [];
            desktopcodex::append_switch_result(failed, tid, native, draft, candidate, source[..], "rejected", "spawn_failed", false);
            send_text(sock, str("{\"id\":", id[..], ",\"result\":", failed[..], "}"));
            return;
        }
        if resumed_id[..] != native {
            channel::try_send(cmd_ch, "{\"op\":\"detach\"}");
            channel::close(cmd_ch);
            thread_wait(worker);
            channel::release(cmd_ch);
            var changed: u8[>..] = [];
            desktopcodex::append_switch_result(changed, tid, native, draft, candidate, source[..], "rejected", "session_changed", false);
            send_text(sock, str("{\"id\":", id[..], ",\"result\":", changed[..], "}"));
            return;
        }
        if lidx < 0 {
            clear_thread_items(hub, slot);
            hub.threads[slot] = LiveThread {
                active: true, agent_id: "codex", turn_state: 1, seq: 0, ordinal: 0, turn_counter: 1,
                active_msg_slot: -1, active_thought_slot: -1, cmd_ch: cmd_ch, worker_thread: worker, acp_alive: true, ..
            };
            hub.threads[slot].id.append(tid);
            hub.threads[slot].native_id.append(native);
            hub.threads[slot].cwd.append(base);
        } else {
            hub.threads[slot].active = true;
            hub.threads[slot].turn_state = 1;
            hub.threads[slot].last_error = false;
            hub.threads[slot].cmd_ch = cmd_ch;
            hub.threads[slot].worker_thread = worker;
            hub.threads[slot].acp_alive = true;
        }
        hub.threads[slot].ordinal++;
        let ord = hub.threads[slot].ordinal;
        let mid = str("m-", ord);
        hub.threads[slot].current_turn_id.clear();
        hub.threads[slot].current_turn_id.append(mid[..]);
        let user_item = str("{\"id\":", value::quoted(mid)[..], ",\"ordinal\":", ord,
            ",\"ts\":null,\"turnId\":", value::quoted(mid)[..],
            ",\"type\":\"user_message\",\"content\":[{\"type\":\"text\",\"text\":", value::quoted(draft)[..], "}]}");
        push_item(hub, slot, ord, "", user_item[..]);
        broadcast_thread_event(hub, slot, str("{\"type\":\"item_added\",\"item\":", user_item[..], "}")[..]);
        if channel::try_send(cmd_ch, str("{\"op\":\"send\",\"text\":", value::quoted(draft)[..], "}")[..]) != 1 {
            hub.threads[slot].last_error = true;
            var failed: u8[>..] = [];
            desktopcodex::append_switch_result(failed, tid, native, draft, candidate, source[..], "rejected", "queue_unavailable", false);
            send_text(sock, str("{\"id\":", id[..], ",\"result\":", failed[..], "}"));
            return;
        }
        var started: u8[>..] = [];
        desktopcodex::append_switch_result(started, tid, native, draft, candidate, source[..], "started", "", true);
        send_text(sock, str("{\"id\":", id[..], ",\"result\":", started[..], "}"));
        return;
    }
    if method == "agents.authenticate" {
        let agent_id = value::text(params, "agentId");
        if agent_id == "claude" {
            reply_rpc_error(sock, id[..], "auth_required", "Sign in using Claude Code's native terminal: claude auth login");
        } else if agent_id == "codex" {
            reply_rpc_error(sock, id[..], "auth_required", "Sign in using Codex's native terminal: codex login");
        } else if agent_id.len == 0 {
            reply_rpc_error(sock, id[..], "bad_request", "Missing agentId");
        } else {
            reply_unsupported(sock, id[..], method);
        }
        return;
    }
    if method == "agents.options" {
        let requested_agent = value::text(params, "agentId");
        if requested_agent.len > 0 && requested_agent != "aster" {
            send_text(sock, str("{\"id\":", id[..], ",\"result\":{\"options\":[],\"commands\":[],\"needsSession\":true}}"));
            return;
        }
        let req_cwd = value::text(params, "cwd");
        let base = if req_cwd.len > 0 { req_cwd } else { workspace };
        var out: u8[>..] = [];
        let issue = desktopdata::agent_options(base, state, product, out);
        if issue.message.len > 0 {
            reply_rpc_error(sock, id[..], issue.code, issue.message[..]);
            return;
        }
        send_text(sock, str("{\"id\":", id[..], ",\"result\":", out[..], "}"));
        return;
    }
    if method == "projects.list" {
        var out: u8[>..] = [];
        desktopdata::projects_list(workspace, state, out);
        send_text(sock, str("{\"id\":", id[..], ",\"result\":", out[..], "}"));
        return;
    }
    if method == "projects.add" {
        var out: u8[>..] = [];
        if desktopdata::projects_add(state, value::text(params, "path"), out) {
            send_text(sock, str("{\"id\":", id[..], ",\"result\":", out[..], "}"));
            var plist: u8[>..] = [];
            desktopdata::projects_list(workspace, state, plist);
            broadcast_all(hub, str("{\"event\":\"projects.updated\",\"data\":", plist[..], "}")[..]);
        } else {
            send_text(sock, str("{\"id\":", id[..], ",\"error\":{\"code\":\"bad_request\",\"message\":\"Project path unavailable\"}}"));
        }
        return;
    }
    if method == "projects.remove" {
        desktopdata::projects_remove(state, value::text(params, "path"));
        send_text(sock, str("{\"id\":", id[..], ",\"result\":{}}"));
        var plist: u8[>..] = [];
        desktopdata::projects_list(workspace, state, plist);
        broadcast_all(hub, str("{\"event\":\"projects.updated\",\"data\":", plist[..], "}")[..]);
        return;
    }
    if method == "projects.update" {
        let pp = value::text(params, "path");
        let base = if pp.len > 0 { pp } else { workspace };
        send_text(sock, str("{\"id\":", id[..], ",\"result\":{\"path\":", value::quoted(base)[..],
            ",\"name\":", value::quoted(path::base(base))[..], ",\"exists\":true,\"pinned\":", value::flag(params, "pinned"),
            ",\"hidden\":", value::flag(params, "hidden"), ",\"added\":true,\"threadCount\":0,\"lastActivityAt\":null,\"rootThreadCount\":0,\"lastRootActivityAt\":null}}"));
        return;
    }
    if method == "threads.grouped" {
        var grouped: u8[>..] = [];
        if desktopdata::grouped_threads(workspace, state, grouped) {
            send_text(sock, str("{\"id\":", id[..], ",\"result\":", grouped[..], "}"));
        } else {
            reply_rpc_error(sock, id[..], "internal", "Unable to group threads");
        }
        return;
    }
    if method == "sidebar.groups.update" {
        let key = value::text(params, "key");
        if key.len == 0 || key.len > 4096 || (!starts_with(key, "harness:") && !starts_with(key, "project:")) {
            reply_rpc_error(sock, id[..], "bad_request", "Missing or invalid group key");
            return;
        }
        var updated: u8[>..] = [];
        if desktopdata::sidebar_group_update(state, key, value::flag(params, "collapsed"), value::flag(params, "hidden"), updated) {
            send_text(sock, str("{\"id\":", id[..], ",\"result\":", updated[..], "}"));
        } else {
            reply_rpc_error(sock, id[..], "internal", "Unable to persist sidebar group state");
        }
        return;
    }
    if method == "threads.list" {
        var out = str("{\"threads\":[");
        var seen_ids: u8[>..] = [];
        var first = true;
        for i in MAX_THREADS {
            if hub.threads[i].active && hub.threads[i].native_id.len > 0 {
                let needle = str("|", hub.threads[i].native_id[..], "|");
                seen_ids.append(needle[..]);
                seen_ids.append(str("|", hub.threads[i].agent_id[..], ":", hub.threads[i].native_id[..], "|")[..]);
                if !hub.threads[i].created_here && !desktopharness::settings(state, hub.threads[i].agent_id).access.history { continue; }
                if !first { out.push(','); }
                first = false;
                format_live_summary(hub.threads[i], out);
            }
        }
        desktopdata::list_threads_into(workspace, state, seen_ids, first, out);
        out.append("],\"nextCursor\":null}");
        send_text(sock, str("{\"id\":", id[..], ",\"result\":", out[..], "}"));
        return;
    }
    if method == "threads.active" {
        var out = str("{\"threads\":[");
        var first = true;
        for i in MAX_THREADS {
            if hub.threads[i].active && hub.threads[i].turn_state != 0 {
                if !hub.threads[i].created_here && !desktopharness::settings(state, hub.threads[i].agent_id).access.history { continue; }
                if !first { out.push(','); }
                first = false;
                format_live_summary(hub.threads[i], out);
            }
        }
        out.append("],\"nextCursor\":null}");
        send_text(sock, str("{\"id\":", id[..], ",\"result\":", out[..], "}"));
        return;
    }
    if method == "tasks" && hub.clients[cidx].lan {
        reply_rpc_error(sock, id[..], "forbidden", "Tasks require a local connection");
        return;
    }
    let manual = method == "tasks" && value::text(params, "action") == "run";
    if method == "threads.start" || manual {
        var native_id: u8[>..] = [];
        uuid::format(uuid::v4(), native_id);
        var start: u8[>..] = [];
        var next_tasks: u8[>..] = [];
        var task_nodes: json::Node[>..] = [];
        var task_decoded: u8[>..] = [];
        if manual {
            if !desktopcatalog::prepare_run(state, value::text(params, "id"), native_id[..], start, next_tasks) {
                reply_rpc_error(sock, id[..], "bad_request", "Missing or invalid task");
                return;
            }
            let launch_params, parse_err = json::parse(start, task_nodes, task_decoded);
            if parse_err.len > 0 || !launch_params {
                reply_rpc_error(sock, id[..], "bad_request", "Invalid task launch");
                return;
            }
            start_thread(hub, cidx, id[..], launch_params, workspace, state, product, native_id, next_tasks);
        } else {
            start_thread(hub, cidx, id[..], params, workspace, state, product, native_id, next_tasks);
        }
        return;
    }
    if method == "threads.open" {
        let tid = value::text(params, "threadId");
        let native = native_thread_id(tid);
        let open_separator = find(tid, ":");
        let open_agent = if open_separator > 0 { tid[..open_separator] } else { "aster" };
        let lidx = find_live(hub, tid);
        let base = if lidx >= 0 { str(hub.threads[lidx].cwd[..]) }
            else if open_agent == "aster" { desktopdata::thread_workspace(state, workspace, native) }
            else { str(workspace) };
        var opts_wrap: u8[>..] = [];
        if open_agent == "aster" {
            desktopdata::agent_options(base[..], state, product, opts_wrap,
                if lidx >= 0 { hub.threads[lidx].mode[..] } else { "yolo" },
                if lidx >= 0 { hub.threads[lidx].model[..] } else { "" });
        } else { opts_wrap.append("{\"options\":[],\"commands\":[]}"); }
        var onodes: json::Node[>..] = [];
        var obuf: u8[>..] = [];
        let oparsed, oerr = json::parse(opts_wrap, onodes, obuf);
        let opts_arr: u8[>..] = if oerr.len == 0 && json::member(oparsed, "options") { value::encode(json::member(oparsed, "options")) } else { str("[]") };
        if lidx >= 0 {
            subscribe_client(hub.clients[cidx], hub.threads[lidx].id[..], hub.threads[lidx].seq);
            var summary: u8[>..] = [];
            format_live_summary(hub.threads[lidx], summary);
            var items_arr: u8[>..] = [];
            format_items_array(hub, lidx, items_arr);
            let cstart = hub.commands_start[lidx];
            let clen = hub.commands_len[lidx];
            let cmds: u8[>..] = if clen > 0 { str(hub.commands_pool[cstart..cstart + clen]) } else { str("[]") };
            send_text(sock, str("{\"id\":", id[..], ",\"result\":{\"thread\":", summary[..],
                ",\"items\":", items_arr[..], ",\"hasMore\":false,\"seq\":", hub.threads[lidx].seq,
                ",\"options\":", opts_arr[..], ",\"commands\":", cmds[..],
                ",\"usage\":{\"lastTurn\":null,\"total\":null,\"rateLimits\":[]},\"queue\":[],\"queuePaused\":false}}"));
            return;
        }
        var items_arr: u8[>..] = [];
        var dir: u8[>..] = [];
        var archived = false;
        var pinned = false;
        var title: u8[>..] = [];
        var native_summary: u8[>..] = [];
        if open_agent != "aster" && desktophistory::find_summary(open_agent, native, native_summary) {
            if !desktopdata::thread_items_array(native, workspace, state, items_arr, dir, open_agent) {
                items_arr.append("[]");
            }
        } else if desktopdata::thread_items_array(native, base[..], state, items_arr, dir, open_agent) {
            desktopdata::thread_flags(dir, archived, pinned);
            desktopdata::thread_title(dir, title);
        }
        let read_only = open_agent == "aster" && dir.len > 0 && desktopdata::history_read_only(dir, native);
        if read_only { desktopdata::append_recovery_notice(items_arr); }
        let full_id = str(open_agent, ":", native);
        subscribe_client(hub.clients[cidx], full_id[..], 0);
        let summary: u8[>..] = if native_summary.len > 0 { str(native_summary[..]) } else {
            str("{\"id\":", value::quoted(full_id)[..], ",\"agentId\":", value::quoted(open_agent)[..], ",\"nativeId\":",
            value::quoted(native)[..], ",\"title\":", value::quoted(title)[..], ",\"preview\":null,\"cwd\":",
            value::quoted(base)[..], ",\"createdAt\":null,\"updatedAt\":0,\"source\":", value::quoted(open_agent)[..], ",\"origin\":null,",
            "\"status\":\"idle\",\"live\":false,\"resumable\":", if (open_agent == "aster" && !read_only) || open_agent == "claude" || open_agent == "codex" { "true" } else { "false" }, ",\"parent\":null,\"childCount\":0,\"model\":null,",
            "\"archived\":", archived, ",\"pinned\":", pinned, ",\"internal\":false,\"unseenFailureId\":null}")
        };
        send_text(sock, str("{\"id\":", id[..], ",\"result\":{\"thread\":", summary[..],
            ",\"items\":", items_arr[..], ",\"hasMore\":false,\"seq\":0,\"options\":", opts_arr[..],
            ",\"commands\":[],\"usage\":{\"lastTurn\":null,\"total\":null,\"rateLimits\":[]},\"queue\":[],\"queuePaused\":false}}"));
        return;
    }
    if method == "threads.close" {
        unsubscribe_client(hub.clients[cidx], value::text(params, "threadId"));
        send_text(sock, str("{\"id\":", id[..], ",\"result\":{}}"));
        return;
    }
    if method == "threads.send" {
        let tid = value::text(params, "threadId");
        let native = native_thread_id(tid);
        let tid_separator = find(tid, ":");
        let requested_agent = if tid_separator > 0 { tid[..tid_separator] } else { "aster" };
        var text: u8[>..] = [];
        var blocks: u8[>..] = [];
        if !extract_content(params, requested_agent, text, blocks) {
            send_text(sock, str("{\"id\":", id[..], ",\"error\":{\"code\":\"bad_request\",\"message\":\"Missing, unsupported or oversized message content\"}}"));
            return;
        }
        if !desktopharness::settings(state, requested_agent).enabled {
            reply_rpc_error(sock, id[..], "agent_unavailable", "Harness is disabled");
            return;
        }
        let lidx = find_live(hub, tid);
        let base = if lidx >= 0 { str(hub.threads[lidx].cwd[..]) }
            else if requested_agent == "aster" { desktopdata::thread_workspace(state, workspace, native) }
            else { str(workspace) };
        if lidx < 0 && requested_agent == "aster" {
            var dir: u8[>..] = [];
            if desktopdata::locate_session_dir(state, base[..], native, dir) && desktopdata::history_read_only(dir, native) {
                send_text(sock, str("{\"id\":", id[..], ",\"error\":{\"code\":\"bad_request\",\"message\":",
                    value::quoted(desktopdata::HISTORY_READ_ONLY)[..], "}}"));
                return;
            }
        }
        let roots = json::member(params, "additionalDirectories");
        var directories: u8[>..] = [];
        if roots {
            if requested_agent != "aster" || hub.clients[cidx].lan || !value::is_array(roots) {
                reply_rpc_error(sock, id[..], "bad_request", "Directory grants require a local Aster chat");
                return;
            }
            value::write(directories, roots);
            if directories.len > 65536 {
                reply_rpc_error(sock, id[..], "bad_request", "Directory list is too large");
                return;
            }
        }
        let candidate = value::text(params, "codexCandidate");
        if json::member(params, "codexCandidate") {
            if hub.clients[cidx].lan || requested_agent != "codex" || candidate.len == 0 ||
               (lidx >= 0 && hub.threads[lidx].acp_alive) || !desktophistory::exists("codex", native) ||
               !installed_codex_candidate(state, candidate) {
                reply_rpc_error(sock, id[..], "candidate_not_selected", "Choose an installed Codex for a local inactive session");
                return;
            }
        }
        var acp_bin: u8[>..] = [];
        var discovered_binary: u8[>..] = [];
        let has_agent = candidate.len > 0 || (requested_agent == "aster" && desktopacp::find_acp_binary(acp_bin)) || (requested_agent != "aster" && desktopharness::resolve_binary(requested_agent, discovered_binary, state));
        if lidx >= 0 && hub.threads[lidx].acp_alive {
            let next_st = desktop_policy::turn_next(hub.threads[lidx].turn_state, 0);
            if next_st < 0 {
                send_text(sock, str("{\"id\":", id[..], ",\"error\":{\"code\":\"busy\",\"message\":\"Thread is already running\"}}"));
                return;
            }
            let command = if requested_agent == "claude" || requested_agent == "codex" {
                str("{\"op\":\"send\",\"text\":", value::quoted(text)[..], "}")
            } else if directories.len > 0 {
                str("{\"op\":\"send\",\"prompt\":", blocks[..], ",\"additionalDirectories\":", directories[..], "}")
            } else { str("{\"op\":\"send\",\"prompt\":", blocks[..], "}") };
            if channel::try_send(hub.threads[lidx].cmd_ch, command[..]) != 1 {
                send_text(sock, str("{\"id\":", id[..], ",\"error\":{\"code\":\"busy\",\"message\":\"Unable to queue message\"}}"));
                return;
            }
            hub.threads[lidx].turn_state = next_st;
            hub.threads[lidx].last_error = false;
            hub.threads[lidx].turn_counter++;
            hub.threads[lidx].ordinal++;
            let ord = hub.threads[lidx].ordinal;
            let mid = str("m-", ord);
            hub.threads[lidx].current_turn_id.clear();
            hub.threads[lidx].current_turn_id.append(mid[..]);
            if hub.threads[lidx].title.len == 0 {
                var fallback_title: u8[>..] = [];
                desktopdata::default_title_from_text(text[..], fallback_title);
                if fallback_title.len > 0 { hub.threads[lidx].title.append(fallback_title[..]); }
            }
            let user_item = str("{\"id\":", value::quoted(mid)[..], ",\"ordinal\":", ord,
                ",\"ts\":null,\"turnId\":", value::quoted(mid)[..],
                ",\"type\":\"user_message\",\"content\":", blocks[..], "}");
            push_item(hub, lidx, ord, "", user_item[..]);
            broadcast_thread_event(hub, lidx, str("{\"type\":\"item_added\",\"item\":", user_item[..], "}")[..]);
            var summary: u8[>..] = [];
            format_live_summary(hub.threads[lidx], summary);
            broadcast_thread_event(hub, lidx, str("{\"type\":\"summary\",\"thread\":", summary[..], "}")[..]);
            send_text(sock, str("{\"id\":", id[..], ",\"result\":{}}"));
            return;
        }
        if has_agent {
            let slot = if lidx >= 0 { lidx } else { alloc_live(hub) };
            if slot >= 0 {
                var cmd_ch = channel::ByteChannel { id: 0 };
                var ready_ch = channel::ByteChannel { id: 0 };
                var worker: i64 = 0;
                // Capture before ACP accepts the next prompt so the new message is not replayed twice.
                var prior: u8[>..] = [];
                if lidx < 0 && requested_agent == "aster" {
                    var prior_dir: u8[>..] = [];
                    desktopdata::thread_items_array(native, base[..], state, prior, prior_dir);
                } else { prior.append("[]"); }
                var prior_nodes: json::Node[>..] = [];
                var prior_text: u8[>..] = [];
                let items, issue = json::parse(prior, prior_nodes, prior_text);
                if !items || issue.len > 0 || !value::is_array(items) {
                    send_text(sock, str("{\"id\":", id[..], ",\"error\":{\"code\":\"internal\",\"message\":\"Cannot restore thread history\"}}"));
                    return;
                }
                let tmodel = if lidx >= 0 { str(hub.threads[lidx].model[..]) } else { str("") };
                let tmode = if lidx >= 0 { str(hub.threads[lidx].mode[..]) } else { str("yolo") };
                let claimed = requested_agent == "aster" && directories.len == 0 && claim_standby(hub, slot, base[..], native, false, tmodel[..], tmode[..], blocks[..], false, true,
                    workspace, state, product, cmd_ch, ready_ch, worker);
                if !claimed { ready_ch = channel::open_bytes(1, 512); }
                if !claimed && requested_agent == "aster" {
                    cmd_ch = channel::open_bytes(32, 1048576);
                    let launch = desktopacp::Launch {
                        slot: slot,
                        agent_id: requested_agent,
                        cwd: base[..],
                        state: state,
                        session_id: native,
                        new_session: false,
                        model: tmodel[..],
                        mode: tmode[..],
                        prompt: blocks[..],
                        directories: directories[..],
                        product: product,
                        cmd_ch: cmd_ch,
                        ready_ch: ready_ch,
                    };
                    worker = thread_spawn(desktopacp::session_worker, copy(launch));
                }
                if !claimed && requested_agent == "claude" {
                    cmd_ch = channel::open_bytes(32, 1048576);
                    let launch = desktopclaude::Launch { slot: slot, cwd: base[..], state: state, session_id: native, model: tmodel[..], mode: tmode[..], prompt: text[..], resume: desktopharness::settings(state, "claude").access.history && desktophistory::exists("claude", native), cmd_ch: cmd_ch, ready_ch: ready_ch };
                    worker = thread_spawn(desktopclaude::session_worker, copy(launch));
                }
                if !claimed && requested_agent == "codex" {
                    cmd_ch = channel::open_bytes(32, 1048576);
                    let launch = desktopcodex::Launch { slot: slot, cwd: base[..], state: state, session_id: native, binary: candidate, model: tmodel[..], mode: tmode[..], prompt: text[..], cmd_ch: cmd_ch, ready_ch: ready_ch };
                    worker = thread_spawn(desktopcodex::session_worker, copy(launch));
                }
                if !claimed && requested_agent != "aster" && requested_agent != "claude" && requested_agent != "codex" {
                    cmd_ch = channel::open_bytes(32, 1048576);
                    let launch = desktopacp::Launch { slot: slot, agent_id: requested_agent, cwd: base[..], state: state, session_id: native, new_session: false, model: tmodel[..], mode: tmode[..], prompt: blocks[..], product: product, cmd_ch: cmd_ch, ready_ch: ready_ch };
                    worker = thread_spawn(desktopacp::session_worker, copy(launch));
                }
                var rbuf: u8[>..] = [];
                var acp_ok = false;
                for _ in 0..8000 {
                    let got = channel::try_recv(ready_ch, rbuf);
                    if got == 1 {
                        if starts_with(rbuf, "OK:") { acp_ok = true; }
                        break;
                    }
                    if got < 0 { break; }
                    sleep_ms(1);
                }
                channel::release(ready_ch);
                if acp_ok {
                    if lidx < 0 {
                        clear_thread_items(hub, slot);
                        hub.threads[slot] = LiveThread {
                            active: true, agent_id: requested_agent, turn_state: 1, seq: 0, ordinal: 0, turn_counter: 1,
                            active_msg_slot: -1, active_thought_slot: -1, cmd_ch: cmd_ch, worker_thread: worker, acp_alive: true, ..
                        };
                        hub.threads[slot].id.append(str(requested_agent, ":", native)[..]);
                        hub.threads[slot].native_id.append(native);
                        hub.threads[slot].cwd.append(base[..]);
                        json::each(items) { item =>
                            let ordinal = value::number(item, "ordinal", 0);
                            hub.threads[slot].ordinal = max(hub.threads[slot].ordinal, ordinal);
                            push_item(hub, slot, ordinal, "", value::encode(item)[..]);
                        }
                        var existing_dir: u8[>..] = [];
                        var existing_title: u8[>..] = [];
                        if desktopdata::locate_session_dir(state, base[..], native, existing_dir) {
                            desktopdata::thread_title(existing_dir, existing_title);
                        }
                        if existing_title.len == 0 {
                            desktopdata::default_title_from_text(text[..], existing_title);
                        }
                        if existing_title.len > 0 { hub.threads[slot].title.append(existing_title[..]); }
                    } else {
                        hub.threads[slot].turn_state = 1;
                        hub.threads[slot].last_error = false;
                        hub.threads[slot].cmd_ch = cmd_ch;
                        hub.threads[slot].worker_thread = worker;
                        hub.threads[slot].acp_alive = true;
                        if hub.threads[slot].title.len == 0 {
                            var fallback_title: u8[>..] = [];
                            desktopdata::default_title_from_text(text[..], fallback_title);
                            if fallback_title.len > 0 { hub.threads[slot].title.append(fallback_title[..]); }
                        }
                    }
                    hub.threads[slot].ordinal++;
                    let ord = hub.threads[slot].ordinal;
                    let mid = str("m-", ord);
                    hub.threads[slot].current_turn_id.clear();
                    hub.threads[slot].current_turn_id.append(mid[..]);
                    let user_item = str("{\"id\":", value::quoted(mid)[..], ",\"ordinal\":", ord,
                        ",\"ts\":null,\"turnId\":", value::quoted(mid)[..],
                        ",\"type\":\"user_message\",\"content\":", blocks[..], "}");
                    push_item(hub, slot, ord, "", user_item[..]);
                    broadcast_thread_event(hub, slot, str("{\"type\":\"item_added\",\"item\":", user_item[..], "}")[..]);
                    send_text(sock, str("{\"id\":", id[..], ",\"result\":{}}"));
                    return;
                }
                channel::close(cmd_ch);
                thread_wait(worker);
                channel::release(cmd_ch);
            }
        }
        var dir: u8[>..] = [];
        if !desktopdata::locate_session_dir(state, workspace, native, dir) {
            send_text(sock, str("{\"id\":", id[..], ",\"error\":{\"code\":\"not_found\",\"message\":\"Thread not found\"}}"));
            return;
        }
        var raw: u8[>..] = [];
        let file = config::join_path(dir, str(native, ".jsonl"));
        if !store::read_bounded(file, store::MAX_HISTORY - 4096, raw) {
            send_text(sock, str("{\"id\":", id[..], ",\"error\":{\"code\":\"internal\",\"message\":\"Unable to read K session\"}}"));
            return;
        }
        var count: i64 = 0;
        for line in split(raw, '\n') { if line.len > 0 { count++; } }
        let nseq = count + 1;
        let key = str("m-", nseq);
        let fact = str("{\"seq\":", nseq, ",\"type\":\"user.message\",\"key\":", value::quoted(key)[..],
            ",\"cause\":null,\"payload\":{\"kind\":\"text\",\"text\":", value::quoted(text)[..], "}}\n");
        if !append_file(file, fact) || !sync_file(file) {
            send_text(sock, str("{\"id\":", id[..], ",\"error\":{\"code\":\"internal\",\"message\":\"Unable to persist K message\"}}"));
            return;
        }
        if lidx >= 0 {
            hub.threads[lidx].ordinal++;
            let uitem = str("{\"id\":", value::quoted(key)[..], ",\"ordinal\":", nseq,
                ",\"ts\":null,\"turnId\":", value::quoted(key)[..],
                ",\"type\":\"user_message\",\"content\":", blocks[..], "}");
            push_item(hub, lidx, nseq, "", uitem[..]);
            var arr: u8[>..] = [];
            format_items_array(hub, lidx, arr);
            desktopdata::save_items_snapshot(state, workspace, native, arr[..]);
        }
        send_text(sock, str("{\"id\":", id[..], ",\"result\":{}}"));
        return;
    }
    if method == "threads.interrupt" {
        let tid = value::text(params, "threadId");
        let lidx = find_live(hub, tid);
        if lidx >= 0 && hub.threads[lidx].acp_alive {
            let next_st = desktop_policy::turn_next(hub.threads[lidx].turn_state, 3);
            if next_st >= 0 {
                hub.threads[lidx].turn_state = next_st;
                channel::try_send(hub.threads[lidx].cmd_ch, "{\"op\":\"interrupt\"}");
            }
        }
        send_text(sock, str("{\"id\":", id[..], ",\"result\":{}}"));
        return;
    }
    if method == "threads.respond" {
        let tid = value::text(params, "threadId");
        let lidx = find_live(hub, tid);
        let idx = if lidx >= 0 { hub.threads[lidx].pending_permission } else { -1 };
        if idx < 0 || !hub.threads[lidx].acp_alive || hub.threads[lidx].turn_state != 2 ||
           value::text(params, "requestId") != str("req-", hub.items[idx].ordinal)[..] {
            reply_rpc_error(sock, id[..], "bad_request", "No matching pending request");
            return;
        }
        var nodes: json::Node[>..] = [];
        var buf: u8[>..] = [];
        let request, issue = json::parse(item_slice(hub, idx), nodes, buf);
        if issue.len > 0 || (hub.clients[cidx].lan && value::text(request, "detail").len > 0) {
            reply_rpc_error(sock, id[..], "forbidden", "This request needs local approval");
            return;
        }
        let res_node = json::member(params, "resolution");
        let res_json = if res_node { value::encode(res_node) } else { str("{\"type\":\"cancelled\"}") };
        var updated: u8[>..] = [];
        desktopcatalog::with_field(updated, request, "resolution", res_json);
        if channel::try_send(hub.threads[lidx].cmd_ch, str("{\"op\":\"respond\",\"resolution\":", res_json[..], "}")) != 1 {
            reply_rpc_error(sock, id[..], "internal", "Unable to send response");
            return;
        }
        hub.threads[lidx].pending_permission = -1;
        hub.threads[lidx].turn_state = desktop_policy::turn_next(2, 2);
        update_item(hub, idx, updated);
        broadcast_thread_event(hub, lidx, str("{\"type\":\"item_updated\",\"item\":", updated[..], "}")[..]);
        send_text(sock, str("{\"id\":", id[..], ",\"result\":{}}"));
        return;
    }
    if method == "threads.setOption" {
        let tid = value::text(params, "threadId");
        let oid = value::text(params, "optionId");
        let oval = value::text(params, "value");
        let lidx = find_live(hub, tid);
        if lidx >= 0 {
            if oid == "model" { hub.threads[lidx].model.clear(); hub.threads[lidx].model.append(oval); }
            if oid == "mode" { hub.threads[lidx].mode.clear(); hub.threads[lidx].mode.append(oval); }
            if hub.threads[lidx].acp_alive {
                channel::try_send(hub.threads[lidx].cmd_ch, str("{\"op\":\"set_option\",\"optionId\":",
                    value::quoted(oid)[..], ",\"value\":", value::quoted(oval)[..], "}"));
            }
        }
        var opts_wrap: u8[>..] = [];
        desktopdata::agent_options(if lidx >= 0 { hub.threads[lidx].cwd[..] } else { workspace }, state, product, opts_wrap,
            if lidx >= 0 { hub.threads[lidx].mode[..] } else { "yolo" },
            if lidx >= 0 { hub.threads[lidx].model[..] } else { "" });
        send_text(sock, str("{\"id\":", id[..], ",\"result\":", opts_wrap[..], "}"));
        return;
    }
    if method == "threads.detach" {
        let tid = value::text(params, "threadId");
        let lidx = find_live(hub, tid);
        if lidx >= 0 && hub.threads[lidx].acp_alive {
            channel::try_send(hub.threads[lidx].cmd_ch, "{\"op\":\"detach\"}");
        }
        send_text(sock, str("{\"id\":", id[..], ",\"result\":{}}"));
        return;
    }
    if method == "threads.items" {
        let tid = value::text(params, "threadId");
        let lidx = find_live(hub, tid);
        if lidx >= 0 {
            var arr: u8[>..] = [];
            format_items_array(hub, lidx, arr);
            send_text(sock, str("{\"id\":", id[..], ",\"result\":{\"items\":", arr[..], ",\"hasMore\":false}}"));
            return;
        }
        var items: u8[>..] = [];
        let items_sep = find(tid, ":");
        let items_agent = if items_sep > 0 { tid[..items_sep] } else { "aster" };
        let base = if items_agent == "aster" { desktopdata::thread_workspace(state, workspace, native_thread_id(tid)) }
            else { str(workspace) };
        desktopdata::thread_items(native_thread_id(tid), base[..], state, items, items_agent);
        send_text(sock, str("{\"id\":", id[..], ",\"result\":", items[..], "}"));
        return;
    }
    if method == "threads.turns" {
        let tid = value::text(params, "threadId");
        let native = native_thread_id(tid);
        let lidx = find_live(hub, tid);
        let base = if lidx >= 0 { str(hub.threads[lidx].cwd[..]) } else { desktopdata::thread_workspace(state, workspace, native) };
        var turns: u8[>..] = [];
        desktopdata::thread_turns(native, base[..], state, turns);
        send_text(sock, str("{\"id\":", id[..], ",\"result\":", turns[..], "}"));
        return;
    }
    if method == "threads.find" {
        let tid = value::text(params, "threadId");
        let native = native_thread_id(tid);
        let lidx = find_live(hub, tid);
        let base = if lidx >= 0 { str(hub.threads[lidx].cwd[..]) } else { desktopdata::thread_workspace(state, workspace, native) };
        var out: u8[>..] = [];
        desktopdata::thread_find(native, base[..], state, value::text(params, "query"), out);
        send_text(sock, str("{\"id\":", id[..], ",\"result\":", out[..], "}"));
        return;
    }
    if method == "threads.raw" {
        let tid = value::text(params, "threadId");
        let native = native_thread_id(tid);
        let lidx = find_live(hub, tid);
        if lidx >= 0 {
            var has_raw = false;
            var out = str("{\"entries\":[");
            var first = true;
            for r in hub.raws {
                if r.thread_slot != lidx { continue; }
                has_raw = true;
                if !first { out.push(','); }
                first = false;
                out.append(hub.raw_pool[r.start..r.start + r.length]);
            }
            if has_raw {
                out.append("]}");
                send_text(sock, str("{\"id\":", id[..], ",\"result\":", out[..], "}"));
                return;
            }
        }
        let base = if lidx >= 0 { str(hub.threads[lidx].cwd[..]) } else { desktopdata::thread_workspace(state, workspace, native) };
        var out: u8[>..] = [];
        desktopdata::thread_raw(native, base[..], state, out);
        send_text(sock, str("{\"id\":", id[..], ",\"result\":", out[..], "}"));
        return;
    }
    if method == "threads.fork" {
        let tid = value::text(params, "threadId");
        let native = native_thread_id(tid);
        let sep = find(tid, ":");
        let agent_id = if sep > 0 { tid[..sep] } else { "aster" };
        if (agent_id != "claude" && agent_id != "codex") || !desktophistory::exists(agent_id, native) {
            reply_rpc_error(sock, id[..], "not_resumable", "This thread cannot be forked");
            return;
        }
        var binary: u8[>..] = [];
        if !desktopharness::resolve_binary(agent_id, binary, state) {
            reply_rpc_error(sock, id[..], "agent_unavailable", "Harness is not installed");
            return;
        }
        let slot = alloc_live(hub);
        if slot < 0 {
            reply_rpc_error(sock, id[..], "busy", "Too many active threads");
            return;
        }
        var native_id: u8[>..] = [];
        uuid::format(uuid::v4(), native_id);
        var cmd_ch = channel::open_bytes(32, 1048576);
        var worker: i64 = 0;
        if agent_id == "claude" {
            let launch = desktopclaude::Launch { slot: slot, cwd: workspace, state: state, session_id: native_id[..], model: "", mode: "default", prompt: "", fork_from: native, cmd_ch: cmd_ch, ready_ch: channel::ByteChannel { id: 0 } };
            worker = thread_spawn(desktopclaude::session_worker, copy(launch));
        } else {
            var ready_ch = channel::open_bytes(1, 512);
            let launch = desktopcodex::Launch { slot: slot, cwd: workspace, state: state, session_id: native, model: "", mode: "default", prompt: "", fork: true, cmd_ch: cmd_ch, ready_ch: ready_ch };
            worker = thread_spawn(desktopcodex::session_worker, copy(launch));
            var waited = 0;
            while waited < 15000 {
                var ready_raw: u8[>..] = [];
                let got = channel::try_recv(ready_ch, ready_raw);
                if got < 0 { break; }
                if got == 1 {
                    if starts_with(ready_raw, "OK:") && ready_raw.len > 3 {
                        native_id.clear();
                        native_id.append(ready_raw[3..]);
                    }
                    break;
                }
                sleep_ms(20);
                waited += 20;
            }
            channel::release(ready_ch);
        }
        let thread_id = str(agent_id, ":", native_id[..]);
        hub.threads[slot] = LiveThread {
            active: true,
            agent_id: agent_id,
            turn_state: 0,
            seq: 0,
            ordinal: 0,
            cmd_ch: cmd_ch,
            worker_thread: worker,
            acp_alive: true,
            created_here: true,
            ..
        };
        hub.threads[slot].id.append(thread_id[..]);
        hub.threads[slot].native_id.append(native_id[..]);
        hub.threads[slot].cwd.append(workspace);
        var summary: u8[>..] = [];
        format_live_summary(hub.threads[slot], summary);
        send_text(sock, str("{\"id\":", id[..], ",\"result\":{\"thread\":", summary[..], "}}"));
        broadcast_all(hub, str("{\"event\":\"threads.upserted\",\"data\":{\"threads\":[", summary[..], "]}}")[..]);
        return;
    }
    if method == "threads.update" {
        let tid = value::text(params, "threadId");
        let native = native_thread_id(tid);
        let lidx = find_live(hub, tid);
        let base = if lidx >= 0 { str(hub.threads[lidx].cwd[..]) } else { desktopdata::thread_workspace(state, workspace, native) };
        var out: u8[>..] = [];
        if desktopdata::thread_update(native, base[..], state, params, out) {
            if lidx >= 0 {
                if json::member(params, "archived") { hub.threads[lidx].archived = value::flag(params, "archived"); }
                if json::member(params, "pinned") { hub.threads[lidx].pinned = value::flag(params, "pinned"); }
                let nt = trim(value::text(params, "title"));
                if nt.len > 0 { hub.threads[lidx].title.clear(); hub.threads[lidx].title.append(nt); }
                var live_summary: u8[>..] = [];
                format_live_summary(hub.threads[lidx], live_summary);
                send_text(sock, str("{\"id\":", id[..], ",\"result\":", live_summary[..], "}"));
            } else {
                send_text(sock, str("{\"id\":", id[..], ",\"result\":", out[..], "}"));
            }
        } else {
            send_text(sock, str("{\"id\":", id[..], ",\"error\":{\"code\":\"bad_request\",\"message\":\"Unable to update K session\"}}"));
        }
        return;
    }
    if method == "threads.deletePreview" {
        send_text(sock, str("{\"id\":", id[..], ",\"result\":[]}"));
        return;
    }
    if method == "threads.delete" {
        let tid = value::text(params, "threadId");
        let native = native_thread_id(tid);
        let lidx = find_live(hub, tid);
        let base = if lidx >= 0 { str(hub.threads[lidx].cwd[..]) } else { desktopdata::thread_workspace(state, workspace, native) };
        if lidx >= 0 {
            if hub.threads[lidx].acp_alive { channel::try_send(hub.threads[lidx].cmd_ch, "{\"op\":\"detach\"}"); }
            hub.threads[lidx].active = false;
            clear_thread_items(hub, lidx);
        }
        if !desktopdata::thread_delete(native, base[..], state) {
            send_text(sock, str("{\"id\":", id[..], ",\"error\":{\"code\":\"internal\",\"message\":\"Unable to delete K session\"}}"));
            return;
        }
        send_text(sock, str("{\"id\":", id[..], ",\"result\":{}}"));
        broadcast_all(hub, str("{\"event\":\"threads.removed\",\"data\":{\"threadIds\":[", value::quoted(tid)[..], "]}}")[..]);
        return;
    }
    if method == "threads.interruptedTurn" {
        let tid = value::text(params, "threadId");
        let separator = find(tid, ":");
        let open_agent = if separator > 0 { tid[..separator] } else { "aster" };
        if open_agent != "aster" {
            send_text(sock, str("{\"id\":", id[..], ",\"result\":false}"));
            return;
        }
        let native = native_thread_id(tid);
        let lidx = find_live(hub, tid);
        let base = if lidx >= 0 { hub.threads[lidx].cwd[..] } else { workspace };
        var runtime_state: u8[>..] = [];
        desktopacp::quick_chat_root(state, runtime_state);
        var resumable = if lidx >= 0 && hub.threads[lidx].turn_state != 0 {
            false
        } else {
            desktopdata::interrupted_turn_resumable(native, base, runtime_state)
        };
        if resumable && (lidx < 0 || !hub.threads[lidx].acp_alive) {
            var acp_bin: u8[>..] = [];
            if desktopacp::find_acp_binary(acp_bin) {
                let slot = if lidx >= 0 { lidx } else { alloc_live(hub) };
                if slot >= 0 {
                    let cmd_ch = channel::open_bytes(32, 1048576);
                    let ready_ch = channel::open_bytes(1, 512);
                    let launch = desktopacp::Launch {
                        slot: slot,
                        cwd: base,
                        state: state,
                        session_id: native,
                        new_session: false,
                        model: if lidx >= 0 { hub.threads[lidx].model[..] } else { "" },
                        mode: if lidx >= 0 { hub.threads[lidx].mode[..] } else { "yolo" },
                        prompt: "",
                        resume_interrupted: false,
                        product: product,
                        cmd_ch: cmd_ch,
                        ready_ch: ready_ch,
                    };
                    let worker = thread_spawn(desktopacp::session_worker, copy(launch));
                    var rbuf: u8[>..] = [];
                    var acp_ok = false;
                    for _ in 0..8000 {
                        let got = channel::try_recv(ready_ch, rbuf);
                        if got == 1 {
                            if starts_with(rbuf, "OK:") { acp_ok = true; }
                            break;
                        }
                        if got < 0 { break; }
                        sleep_ms(1);
                    }
                    channel::release(ready_ch);
                    if acp_ok {
                        if lidx < 0 {
                            clear_thread_items(hub, slot);
                            hub.threads[slot] = LiveThread {
                                active: true, agent_id: open_agent, turn_state: 0, seq: 0, ordinal: 100, turn_counter: 1,
                                active_msg_slot: -1, active_thought_slot: -1, cmd_ch: cmd_ch, worker_thread: worker,
                                acp_alive: true, last_error: true, ..
                            };
                            hub.threads[slot].id.append(str(open_agent, ":", native)[..]);
                            hub.threads[slot].native_id.append(native);
                            hub.threads[slot].cwd.append(base);
                            hub.threads[slot].current_turn_id.append("m-1");
                            subscribe_client(hub.clients[cidx], hub.threads[slot].id[..], 0);
                        } else {
                            hub.threads[slot].cmd_ch = cmd_ch;
                            hub.threads[slot].worker_thread = worker;
                            hub.threads[slot].acp_alive = true;
                        }
                    } else {
                        channel::close(cmd_ch);
                        thread_wait(worker);
                        channel::release(cmd_ch);
                    }
                }
            }
        }
        send_text(sock, str("{\"id\":", id[..], ",\"result\":", if resumable { "true" } else { "false" }, "}"));
        return;
    }
    if method == "threads.resumeInterruptedTurn" {
        let tid = value::text(params, "threadId");
        let separator = find(tid, ":");
        let open_agent = if separator > 0 { tid[..separator] } else { "aster" };
        if open_agent != "aster" {
            send_text(sock, str("{\"id\":", id[..], ",\"result\":false}"));
            return;
        }
        let native = native_thread_id(tid);
        let lidx = find_live(hub, tid);
        let base = if lidx >= 0 { hub.threads[lidx].cwd[..] } else { workspace };
        var runtime_state: u8[>..] = [];
        desktopacp::quick_chat_root(state, runtime_state);
        if (lidx >= 0 && hub.threads[lidx].turn_state != 0) || !desktopdata::interrupted_turn_resumable(native, base, runtime_state) {
            send_text(sock, str("{\"id\":", id[..], ",\"result\":false}"));
            return;
        }
        if lidx >= 0 && hub.threads[lidx].acp_alive {
            let next_st = desktop_policy::turn_next(hub.threads[lidx].turn_state, 0);
            if next_st < 0 {
                send_text(sock, str("{\"id\":", id[..], ",\"result\":false}"));
                return;
            }
            hub.threads[lidx].turn_state = next_st;
            hub.threads[lidx].last_error = false;
            var summary: u8[>..] = [];
            format_live_summary(hub.threads[lidx], summary);
            broadcast_thread_event(hub, lidx, str("{\"type\":\"summary\",\"thread\":", summary[..], "}")[..]);
            channel::try_send(hub.threads[lidx].cmd_ch, "{\"op\":\"resume\"}");
            send_text(sock, str("{\"id\":", id[..], ",\"result\":true}"));
            return;
        }
        var acp_bin: u8[>..] = [];
        if !desktopacp::find_acp_binary(acp_bin) {
            send_text(sock, str("{\"id\":", id[..], ",\"result\":false}"));
            return;
        }
        let slot = if lidx >= 0 { lidx } else { alloc_live(hub) };
        if slot < 0 {
            send_text(sock, str("{\"id\":", id[..], ",\"result\":false}"));
            return;
        }
        let cmd_ch = channel::open_bytes(32, 1048576);
        let ready_ch = channel::open_bytes(1, 512);
        let launch = desktopacp::Launch {
            slot: slot,
            cwd: base,
            state: state,
            session_id: native,
            new_session: false,
            model: if lidx >= 0 { hub.threads[lidx].model[..] } else { "" },
            mode: if lidx >= 0 { hub.threads[lidx].mode[..] } else { "yolo" },
            prompt: "",
            resume_interrupted: true,
            product: product,
            cmd_ch: cmd_ch,
            ready_ch: ready_ch,
        };
        let worker = thread_spawn(desktopacp::session_worker, copy(launch));
        var rbuf: u8[>..] = [];
        var acp_ok = false;
        for _ in 0..8000 {
            let got = channel::try_recv(ready_ch, rbuf);
            if got == 1 {
                if starts_with(rbuf, "OK:") { acp_ok = true; }
                break;
            }
            if got < 0 { break; }
            sleep_ms(1);
        }
        channel::release(ready_ch);
        if !acp_ok {
            channel::close(cmd_ch);
            thread_wait(worker);
            channel::release(cmd_ch);
            send_text(sock, str("{\"id\":", id[..], ",\"result\":false}"));
            return;
        }
        if lidx < 0 {
            clear_thread_items(hub, slot);
            hub.threads[slot] = LiveThread {
                active: true, agent_id: open_agent, turn_state: 1, seq: 0, ordinal: 100, turn_counter: 1,
                active_msg_slot: -1, active_thought_slot: -1, cmd_ch: cmd_ch, worker_thread: worker, acp_alive: true, ..
            };
            hub.threads[slot].id.append(str(open_agent, ":", native)[..]);
            hub.threads[slot].native_id.append(native);
            hub.threads[slot].cwd.append(base);
            var existing_dir: u8[>..] = [];
            var existing_title: u8[>..] = [];
            if desktopdata::locate_session_dir(state, base, native, existing_dir) {
                desktopdata::thread_title(existing_dir, existing_title);
            }
            if existing_title.len > 0 { hub.threads[slot].title.append(existing_title[..]); }
            hub.threads[slot].current_turn_id.append("m-1");
            subscribe_client(hub.clients[cidx], hub.threads[slot].id[..], 0);
        } else {
            hub.threads[slot].turn_state = 1;
            hub.threads[slot].cmd_ch = cmd_ch;
            hub.threads[slot].worker_thread = worker;
            hub.threads[slot].acp_alive = true;
        }
        var summary: u8[>..] = [];
        format_live_summary(hub.threads[slot], summary);
        broadcast_thread_event(hub, slot, str("{\"type\":\"summary\",\"thread\":", summary[..], "}")[..]);
        send_text(sock, str("{\"id\":", id[..], ",\"result\":true}"));
        return;
    }
    if method == "threads.acknowledgeFailure" {
        let tid = value::text(params, "threadId");
        let separator = find(tid, ":");
        let open_agent = if separator > 0 { tid[..separator] } else { "aster" };
        let lidx = find_live(hub, tid);
        var summary: u8[>..] = [];
        if lidx >= 0 { format_live_summary(hub.threads[lidx], summary); }
        else {
            let native = native_thread_id(tid);
            var existing_dir: u8[>..] = [];
            var existing_title: u8[>..] = [];
            if desktopdata::locate_session_dir(state, workspace, native, existing_dir) {
                desktopdata::thread_title(existing_dir, existing_title);
            }
            summary.append(str("{\"id\":", value::quoted(tid)[..], ",\"agentId\":", value::quoted(open_agent)[..], ",\"nativeId\":", value::quoted(native)[..], ",\"title\":", value::quoted(existing_title)[..], ",\"preview\":null,\"cwd\":", value::quoted(workspace)[..], ",\"createdAt\":null,\"updatedAt\":0,\"source\":", value::quoted(open_agent)[..], ",\"origin\":null,\"status\":\"idle\",\"live\":false,\"resumable\":", if open_agent == "aster" { "true" } else { "false" }, ",\"parent\":null,\"childCount\":0,\"model\":null,\"archived\":false,\"pinned\":false,\"internal\":false,\"unseenFailureId\":null}")[..]);
        }
        send_text(sock, str("{\"id\":", id[..], ",\"result\":{\"thread\":", summary[..], "}}"));
        return;
    }
    if method == "search.threads" {
        var out: u8[>..] = [];
        desktopdata::search_threads(workspace, state, value::text(params, "query"), out);
        send_text(sock, str("{\"id\":", id[..], ",\"result\":", out[..], "}"));
        return;
    }
    if method == "settings.get" {
        var out: u8[>..] = [];
        desktopdata::settings_get(state, out, !hub.clients[cidx].lan);
        send_text(sock, str("{\"id\":", id[..], ",\"result\":", out[..], "}"));
        return;
    }
    if method == "settings.update" {
        var out: u8[>..] = [];
        let isolation_patch = json::member(json::member(params, "patch"), "strictIsolation");
        let isolated = isolation_patch && desktopacp::strict_isolation(state);
        if desktopdata::settings_update(payload, state, out, !hub.clients[cidx].lan) {
            let changed = isolation_patch && isolated != desktopacp::strict_isolation(state);
            let access = json::member(json::member(params, "patch"), "clientAccess");
            if access && !changed { release_workers(hub, access, false, "aster"); }
            let agents = json::member(json::member(params, "patch"), "agents");
            if changed || agents { release_workers(hub, agents, changed); }
            if changed || access || json::member(agents, "aster") {
                invalidate_standby(hub, workspace, state, product);
            }
            send_text(sock, str("{\"id\":", id[..], ",\"result\":", out[..], "}"));
        } else {
            send_text(sock, str("{\"id\":", id[..], ",\"error\":{\"code\":\"bad_request\",\"message\":\"Invalid K settings patch\"}}"));
        }
        return;
    }
    if method == "prefs.get" {
        var out: u8[>..] = [];
        desktopdata::prefs_get(state, out);
        send_text(sock, str("{\"id\":", id[..], ",\"result\":", out[..], "}"));
        return;
    }
    if method == "prefs.set" {
        desktopdata::prefs_set(state, params);
        send_text(sock, str("{\"id\":", id[..], ",\"result\":{}}"));
        return;
    }
    if method == "fs.list" {
        let task = AsyncRpcTask { connection: hub.clients[cidx].connection, cidx: cidx, id: id[..], method: "fs.list", arg1: value::text(params, "path"), arg2: "", workspace: workspace, product: product };
        thread_spawn(async_rpc_worker, copy(task));
        return;
    }
    if method == "fs.find" {
        let task = AsyncRpcTask { connection: hub.clients[cidx].connection, cidx: cidx, id: id[..], method: "fs.find", arg1: value::text(params, "cwd"), arg2: value::text(params, "query"), workspace: workspace, product: product };
        thread_spawn(async_rpc_worker, copy(task));
        return;
    }
    if method == "workspace.readFile" {
        var out: u8[>..] = [];
        if desktopdata::workspace_file(value::text(params, "path"), value::text(params, "cwd"), workspace, out, state) {
            send_text(sock, str("{\"id\":", id[..], ",\"result\":", out[..], "}"));
        } else {
            send_text(sock, str("{\"id\":", id[..], ",\"error\":{\"code\":\"bad_request\",\"message\":\"File unavailable\"}}"));
        }
        return;
    }
    if method == "workspace.saveFile" {
        if desktopdata::workspace_save(params, workspace, state) {
            send_text(sock, str("{\"id\":", id[..], ",\"result\":{}}"));
            broadcast_all(hub, "{\"event\":\"workspace.changed\",\"data\":{}}");
        } else {
            send_text(sock, str("{\"id\":", id[..], ",\"error\":{\"code\":\"conflict\",\"message\":\"Workspace file changed or is unavailable\"}}"));
        }
        return;
    }
    if method == "workspace.entry" {
        if desktopdata::workspace_entry(params, workspace, state) {
            send_text(sock, str("{\"id\":", id[..], ",\"result\":{}}"));
            broadcast_all(hub, "{\"event\":\"workspace.changed\",\"data\":{}}");
        } else {
            send_text(sock, str("{\"id\":", id[..], ",\"error\":{\"code\":\"bad_request\",\"message\":\"Workspace entry operation failed\"}}"));
        }
        return;
    }
    if method == "workspace.gitStatus" {
        let task = AsyncRpcTask { connection: hub.clients[cidx].connection, cidx: cidx, id: id[..], method: "workspace.gitStatus", arg1: value::text(params, "cwd"), arg2: "", workspace: workspace, product: product };
        thread_spawn(async_rpc_worker, copy(task));
        return;
    }
    if method == "workspace.gitDiff" {
        let task = AsyncRpcTask { connection: hub.clients[cidx].connection, cidx: cidx, id: id[..], method: "workspace.gitDiff", arg1: value::text(params, "cwd"), arg2: value::text(params, "path"), workspace: workspace, product: product };
        thread_spawn(async_rpc_worker, copy(task));
        return;
    }
    if method == "workspace.worktrees" {
        let task = AsyncRpcTask { connection: hub.clients[cidx].connection, cidx: cidx, id: id[..], method: "workspace.worktrees", arg1: value::text(params, "cwd"), arg2: "", workspace: workspace, product: product };
        thread_spawn(async_rpc_worker, copy(task));
        return;
    }
    if method == "workspace.openExternal" {
        if hub.clients[cidx].lan {
            reply_rpc_error(sock, id[..], "forbidden", "Opening host targets requires a local client");
            return;
        }
        if desktopdata::workspace_open_external(params, workspace, state) {
            send_text(sock, str("{\"id\":", id[..], ",\"result\":{}}"));
        } else {
            reply_rpc_error(sock, id[..], "bad_request", "Unable to open the requested workspace target");
        }
        return;
    }
    if method == "providers" {
        if hub.clients[cidx].lan {
            reply_rpc_error(sock, id[..], "forbidden", "Provider management requires a local client");
            return;
        }
        var out: u8[>..] = [];
        let err = desktopconnections::change(state, params, out);
        if err.len > 0 {
            let message = if err == "credential_store" { "System credential store unavailable or connection changed" }
                else if err == "missing_provider_env" { "The provider environment variable is missing" }
                else if err == "internal" { "Provider settings unavailable" }
                else { "Invalid provider" };
            reply_rpc_error(sock, id[..], err, message);
            return;
        }
        if value::text(params, "action") != "list" {
            release_workers(hub, params, false, "aster");
            invalidate_standby(hub, workspace, state, product);
        }
        send_text(sock, str("{\"id\":", id[..], ",\"result\":", out[..], "}"));
        return;
    }
    if method == "providers.probe" {
        if hub.clients[cidx].lan {
            reply_rpc_error(sock, id[..], "forbidden", "Provider checks require a local client");
            return;
        }
        let encoded = value::encode(params);
        if encoded.len > 32768 {
            reply_rpc_error(sock, id[..], "bad_request", "Provider request too large");
            return;
        }
        let task = AsyncRpcTask { connection: hub.clients[cidx].connection, cidx: cidx, id: id[..], method: "providers.probe", arg1: encoded[..], arg2: "", workspace: workspace, product: product };
        thread_spawn(async_rpc_worker, copy(task));
        return;
    }
    if method == "providers.native" {
        let task = AsyncRpcTask { connection: hub.clients[cidx].connection, cidx: cidx, id: id[..], method: "providers.native", arg1: "", arg2: "", workspace: workspace, product: product };
        thread_spawn(async_rpc_worker, copy(task));
        return;
    }
    if method == "providers.file" {
        if hub.clients[cidx].lan {
            reply_rpc_error(sock, id[..], "forbidden", "Provider files require a local client");
            return;
        }
        let action = value::text(params, "action");
        var out: u8[>..] = [];
        if action == "reload" {
            if !value::fields(params, " action ") {
                reply_rpc_error(sock, id[..], "bad_request", "Unexpected reload parameters");
                return;
            }
            out.append("{\"entries\":[]}");
        } else if !desktopdata::provider_file_action(params, workspace, product, out) {
            reply_rpc_error(sock, id[..], "internal", "Provider file unavailable");
            return;
        }
        if action == "reload" || action == "remove" {
            release_workers(hub, params, false, "aster");
            invalidate_standby(hub, workspace, state, product);
        }
        send_text(sock, str("{\"id\":", id[..], ",\"result\":", out[..], "}"));
        return;
    }
    if method == "remote.status" {
        var out: u8[>..] = [];
        desktopremote::status(state, out);
        send_text(sock, str("{\"id\":", id[..], ",\"result\":", out[..], "}"));
        return;
    }
    if method == "remote.set" {
        if hub.clients[cidx].lan {
            reply_rpc_error(sock, id[..], "forbidden", "Remote settings require a local client");
            return;
        }
        var out: u8[>..] = [];
        var message: u8[>..] = [];
        var port_raw: u8[>..] = [];
        var port: i64 = 0;
        if store::read_bounded(config::join_path(state, "desktop-listen-port"), 16, port_raw) {
            let parsed, ok = parse_int(trim(port_raw));
            if ok { port = parsed; }
        }
        if !desktopremote::set_remote(state, params, port, out, message) {
            reply_rpc_error(sock, id[..], "bad_request", if message.len > 0 { message[..] } else { "Unable to change remote access" });
        } else {
            send_text(sock, str("{\"id\":", id[..], ",\"result\":", out[..], "}"));
            broadcast_all(hub, str("{\"event\":\"remote.updated\",\"data\":{\"status\":", out[..], "}}")[..]);
        }
        return;
    }
    if method == "remote.createPairing" {
        if hub.clients[cidx].lan {
            reply_rpc_error(sock, id[..], "forbidden", "Pairing creation requires a local client");
            return;
        }
        var out: u8[>..] = [];
        var message: u8[>..] = [];
        if !desktopremote::create_pairing(state, value::flag(params, "manageHost"), out, message) {
            reply_rpc_error(sock, id[..], "bad_request", if message.len > 0 { message[..] } else { "Unable to create pairing" });
        } else {
            send_text(sock, str("{\"id\":", id[..], ",\"result\":", out[..], "}"));
        }
        return;
    }
    if method == "remote.revokeDevice" {
        if hub.clients[cidx].lan {
            reply_rpc_error(sock, id[..], "forbidden", "Device revocation requires a local client");
            return;
        }
        var out: u8[>..] = [];
        var message: u8[>..] = [];
        if !desktopremote::revoke(state, value::text(params, "deviceId"), out, message) {
            reply_rpc_error(sock, id[..], "bad_request", if message.len > 0 { message[..] } else { "Unable to revoke device" });
        } else {
            send_text(sock, str("{\"id\":", id[..], ",\"result\":", out[..], "}"));
        }
        return;
    }
    if method == "voice.transcribe" {
        let task = AsyncRpcTask { connection: hub.clients[cidx].connection, cidx: cidx, id: id[..], method: method, arg1: payload, arg2: "", workspace: workspace, product: product, state: state };
        thread_spawn(async_rpc_worker, copy(task));
        return;
    }
    if method == "skills" {
        var out: u8[>..] = [];
        desktopcatalog::skills(value::text(params, "path"), state, out);
        send_text(sock, str("{\"id\":", id[..], ",\"result\":", out[..], "}"));
        return;
    }
    if method == "spirits" {
        var out: u8[>..] = [];
        var message: u8[>..] = [];
        if desktopcatalog::spirits(state, params, out, message) {
            send_text(sock, str("{\"id\":", id[..], ",\"result\":", out[..], "}"));
        } else {
            reply_rpc_error(sock, id[..], "bad_request", if message.len > 0 { message[..] } else { "Invalid spirit" });
        }
        return;
    }
    if method == "tasks" {
        var out: u8[>..] = [];
        var message: u8[>..] = [];
        if desktopcatalog::tasks(state, params, out, message) {
            send_text(sock, str("{\"id\":", id[..], ",\"result\":", out[..], "}"));
        } else {
            reply_rpc_error(sock, id[..], "bad_request", if message.len > 0 { message[..] } else { "Invalid task" });
        }
        return;
    }
    if method == "connectors" || method == "market" {
        if hub.clients[cidx].lan || !desktopharness::settings(state, "aster").enabled {
            reply_rpc_error(sock, id, "forbidden", "Connector settings require a local Aster client");
            return;
        }
        let action = value::text(params, "action");
        if method == "market" && action == "installed" && value::text(params, "kind") == "skill" {
            send_text(sock, str("{\"id\":", id[..], ",\"result\":{\"items\":[],\"total\":0}}"));
            return;
        }
        if method == "market" && (action == "browse" || action == "detail") {
            if value::text(params, "kind") != "connector" { reply_unsupported(sock, id, method); return; }
            let task = AsyncRpcTask { connection: hub.clients[cidx].connection, cidx: cidx, id: id[..], method: method,
                arg1: value::encode(params)[..], arg2: "", workspace: workspace, product: product };
            thread_spawn(async_rpc_worker, copy(task));
            return;
        }
        var out: u8[>..] = [];
        let ok = if method == "connectors" { desktopcatalog::connectors(params, out) }
            else { desktopcatalog::market(state, params, "", out) };
        if !ok {
            reply_rpc_error(sock, id, "bad_request", "Cannot apply this connector request. Check its name, command or public URL and reload the installed list.");
            return;
        }
        send_text(sock, str("{\"id\":", id[..], ",\"result\":", out[..], "}"));
        return;
    }
    if method == "app.notify" || method == "app.setBadge" || method == "app.presence" {
        var extra: u8[>..] = [];
        if method == "app.notify" {
            format(extra, "\"title\":", value::quoted(value::text(params, "title"))[..],
                ",\"body\":", value::quoted(value::text(params, "body"))[..]);
            if value::text(params, "threadId").len > 0 {
                extra.append(",\"threadId\":"); extra.append(value::quoted(value::text(params, "threadId")));
            }
        } else if method == "app.setBadge" {
            format(extra, "\"count\":", value::number(params, "count", 0));
        } else {
            format(extra, "\"visible\":", value::flag(params, "visible"));
        }
        var out: u8[>..] = [];
        let window_method = if method == "app.notify" { "notify" } else if method == "app.setBadge" { "badge" } else { "presence" };
        if desktopwindow::bridge_ready() {
            if desktopwindow::request(window_method, extra[..], 5000, out) {
                send_text(sock, str("{\"id\":", id[..], ",\"result\":{}}"));
            } else {
                reply_rpc_error(sock, id[..], "internal", if out.len > 0 { out[..] } else { "Desktop window request failed" });
            }
        } else {
            send_text(sock, str("{\"id\":", id[..], ",\"result\":{}}"));
        }
        return;
    }
    if method == "app.checkUpdate" || method == "app.installUpdate" {
        let task = AsyncRpcTask { connection: hub.clients[cidx].connection, cidx: cidx, id: id[..], method: method, arg1: "", arg2: "", workspace: workspace, product: product, state: state };
        thread_spawn(async_rpc_worker, copy(task));
        return;
    }
    if method == "storage.status" {
        var out: u8[>..] = [];
        desktopdata::storage_status(state, out);
        send_text(sock, str("{\"id\":", id[..], ",\"result\":", out[..], "}"));
        return;
    }
    if method == "storage.set" {
        if hub.clients[cidx].lan {
            reply_rpc_error(sock, id[..], "forbidden", "Storage management requires a local client");
            return;
        }
        var out: u8[>..] = [];
        if desktopdata::storage_set(state, params, out) {
            if value::text(params, "kind") == "quick_chats" { invalidate_standby(hub, workspace, state, product); }
            send_text(sock, str("{\"id\":", id[..], ",\"result\":", out[..], "}"));
            broadcast_all(hub, str("{\"event\":\"storage.updated\",\"data\":{\"status\":", out[..], "}}")[..]);
        } else {
            send_text(sock, str("{\"id\":", id[..], ",\"error\":{\"code\":\"bad_request\",\"message\":\"Storage folder must be an empty absolute directory\"}}"));
        }
        return;
    }
    if method == "storage.clearDiagnostics" {
        if hub.clients[cidx].lan {
            reply_rpc_error(sock, id[..], "forbidden", "Diagnostic cleanup requires a local client");
            return;
        }
        var out: u8[>..] = [];
        if desktopdata::storage_clear_diagnostics(state, out) {
            send_text(sock, str("{\"id\":", id[..], ",\"result\":", out[..], "}"));
        } else {
            send_text(sock, str("{\"id\":", id[..], ",\"error\":{\"code\":\"internal\",\"message\":\"Unable to clear diagnostics\"}}"));
        }
        return;
    }
    if method == "push.status" || method == "push.subscribe" || method == "push.unsubscribe" {
        send_text(sock, str("{\"id\":", id[..], ",\"result\":{\"available\":false,\"publicKey\":null,\"subscribed\":false}}"));
        return;
    }
    if method == "app.checkUpdate" {
        send_text(sock, str("{\"id\":", id[..], ",\"result\":{\"currentVersion\":\"9.5.2\",\"latestVersion\":null,\"available\":false,\"canAutoInstall\":false,\"releaseUrl\":null,\"notes\":null,\"publishedAt\":null}}"));
        return;
    }
    if starts_with(method, "koffice.") {
        if method == "koffice.openNative" && hub.clients[cidx].lan {
            reply_rpc_error(sock, id[..], "forbidden", "Native Office launch requires a local client");
            return;
        }
        let km = str(method);
        let kid = str(id[..]);
        let kp = if params { value::encode(params) } else { str("{}") };
        handle_koffice_rpc(ko, ko_peer, sock, kid[..], km[..], kp[..], workspace, state);
        return;
    }
    reply_rpc_error(sock, id[..], "not_found", "Unknown desktop RPC method");
}

fn handle_koffice_rpc(ko: desktopkoffice::Bridge&, ko_peer: rpc::Peer&, sock: i64,
                      id_raw: const u8[:], method_raw: const u8[:], params_raw: const u8[:],
                      workspace: const u8[:], state: const u8[:]) {
    let id = str(id_raw);
    let method = str(method_raw);
    let pbuf = str(params_raw);
    var pnodes: json::Node[>..] = [];
    var pdec: u8[>..] = [];
    let params, _ = json::parse(pbuf, pnodes, pdec);
    if method[..] == "koffice.status" {
        var out: u8[>..] = [];
        desktopkoffice::status_json(workspace, out);
        send_text(sock, str("{\"id\":", id[..], ",\"result\":", out[..], "}"));
        return;
    }
    if method[..] == "koffice.open" {
        let cwd_p = str(value::text(params, "cwd"));
        let rel_p = str(value::text(params, "path"));
        var resolved: u8[>..] = [];
        var root: u8[>..] = [];
        if !desktophttp::resolve_target(cwd_p[..], rel_p[..], workspace, resolved, root) || stat_kind(resolved, false) != 1 {
            send_text(sock, str("{\"id\":", id[..], ",\"error\":{\"code\":\"not_found\",\"message\":\"Office file not found\"}}"));
            return;
        }
        let w = value::number(params, "width", 900);
        let h = value::number(params, "height", 640);
        let dark = value::flag(params, "dark");
        let english = value::flag(params, "english");
        let compact = value::flag(params, "compact");
        let readonly = value::flag(params, "readonly");
        var out: u8[>..] = [];
        var err_msg: u8[>..] = [];
        if desktopkoffice::open_session(ko, ko_peer, workspace, state, resolved[..], w, h, dark, english, compact, readonly, out, err_msg) {
            send_text(sock, str("{\"id\":", id[..], ",\"result\":", out[..], "}"));
        } else {
            send_text(sock, str("{\"id\":", id[..], ",\"error\":{\"code\":\"koffice_error\",\"message\":", value::quoted(err_msg)[..], "}}"));
        }
        return;
    }
    if method[..] == "koffice.close" {
        let sid = value::number(params, "sessionId");
        let discard = if json::member(params, "discard") { value::flag(params, "discard") } else { true };
        desktopkoffice::close_session(ko, ko_peer, workspace, state, sid, discard);
        send_text(sock, str("{\"id\":", id[..], ",\"result\":{\"closed\":true}}"));
        return;
    }
    if method[..] == "koffice.configure" {
        let sid = value::number(params, "sessionId");
        let w = value::number(params, "width", 900);
        let h = value::number(params, "height", 640);
        let dark = value::flag(params, "dark");
        let english = value::flag(params, "english");
        let compact = value::flag(params, "compact");
        var out: u8[>..] = [];
        var err_msg: u8[>..] = [];
        if desktopkoffice::configure_session(ko, ko_peer, workspace, state, sid, w, h, dark, english, compact, out, err_msg) {
            send_text(sock, str("{\"id\":", id[..], ",\"result\":", out[..], "}"));
        } else {
            send_text(sock, str("{\"id\":", id[..], ",\"error\":{\"code\":\"koffice_error\",\"message\":", value::quoted(err_msg)[..], "}}"));
        }
        return;
    }
    if method[..] == "koffice.execute" {
        let sid = value::number(params, "sessionId");
        let expected = value::number(params, "expected");
        let cmd_node = json::member(params, "command");
        let batch_node = json::member(params, "commands");
        let payload_is_batch = batch_node != null;
        let payload_json: u8[>..] = if batch_node { value::encode(batch_node) } else if cmd_node { value::encode(cmd_node) } else { str("") };
        var out: u8[>..] = [];
        var err_msg: u8[>..] = [];
        let ok = if payload_json.len > 0 {
            desktopkoffice::execute_op(ko, ko_peer, workspace, state, sid,
                if payload_is_batch { "batch" } else { "execute" }, expected,
                if payload_is_batch { "commands" } else { "command" }, payload_json[..], out, err_msg)
        } else { false };
        if ok {
            send_text(sock, str("{\"id\":", id[..], ",\"result\":", out[..], "}"));
        } else {
            send_text(sock, str("{\"id\":", id[..], ",\"error\":{\"code\":\"koffice_error\",\"message\":",
                value::quoted(if err_msg.len > 0 { err_msg[..] } else { "Missing KOffice command" })[..], "}}"));
        }
        return;
    }
    if method[..] == "koffice.undo" || method[..] == "koffice.redo" {
        let sid = value::number(params, "sessionId");
        let expected = value::number(params, "expected");
        let is_undo = method[..] == "koffice.undo";
        var out: u8[>..] = [];
        var err_msg: u8[>..] = [];
        if desktopkoffice::execute_op(ko, ko_peer, workspace, state, sid, if is_undo { "undo" } else { "redo" }, expected, "", "", out, err_msg) {
            send_text(sock, str("{\"id\":", id[..], ",\"result\":", out[..], "}"));
        } else {
            send_text(sock, str("{\"id\":", id[..], ",\"error\":{\"code\":\"koffice_error\",\"message\":", value::quoted(err_msg)[..], "}}"));
        }
        return;
    }
    if method[..] == "koffice.pointer" {
        let sid = value::number(params, "sessionId");
        let expected = value::number(params, "expected");
        let x = value::number(params, "x");
        let y = value::number(params, "y");
        let extend = value::flag(params, "extend");
        var out: u8[>..] = [];
        var err_msg: u8[>..] = [];
        if desktopkoffice::pointer_op(ko, ko_peer, workspace, state, sid, expected, x, y, extend, out, err_msg) {
            send_text(sock, str("{\"id\":", id[..], ",\"result\":", out[..], "}"));
        } else {
            send_text(sock, str("{\"id\":", id[..], ",\"error\":{\"code\":\"koffice_error\",\"message\":", value::quoted(err_msg)[..], "}}"));
        }
        return;
    }
    if method[..] == "koffice.query" {
        let sid = value::number(params, "sessionId");
        let term = str(value::text(params, "term"));
        var out: u8[>..] = [];
        var err_msg: u8[>..] = [];
        if desktopkoffice::query_op(ko, ko_peer, workspace, sid, term[..], out, err_msg) {
            send_text(sock, str("{\"id\":", id[..], ",\"result\":", out[..], "}"));
        } else {
            send_text(sock, str("{\"id\":", id[..], ",\"error\":{\"code\":\"koffice_error\",\"message\":", value::quoted(err_msg)[..], "}}"));
        }
        return;
    }
    if method[..] == "koffice.propose" {
        let sid = value::number(params, "sessionId");
        let expected = value::number(params, "expected");
        let actor = str(value::text(params, "actor"));
        let ttl = value::number(params, "ttlMs", 300000);
        let cmds = json::member(params, "commands");
        let cmds_j: u8[>..] = if cmds { value::encode(cmds) } else { str("") };
        var out: u8[>..] = [];
        var err_msg: u8[>..] = [];
        if cmds_j.len > 0 && desktopkoffice::propose_op(ko, ko_peer, workspace, sid, expected, actor[..], cmds_j[..], ttl, out, err_msg) {
            send_text(sock, str("{\"id\":", id[..], ",\"result\":", out[..], "}"));
        } else {
            send_text(sock, str("{\"id\":", id[..], ",\"error\":{\"code\":\"koffice_error\",\"message\":",
                value::quoted(if err_msg.len > 0 { err_msg[..] } else { "Missing KOffice proposal commands" })[..], "}}"));
        }
        return;
    }
    if method[..] == "koffice.decide" {
        let sid = value::number(params, "sessionId");
        let proposal = value::number(params, "proposal");
        let approve = value::flag(params, "approve");
        var out: u8[>..] = [];
        var err_msg: u8[>..] = [];
        if desktopkoffice::decide_op(ko, ko_peer, workspace, state, sid, proposal, approve, out, err_msg) {
            send_text(sock, str("{\"id\":", id[..], ",\"result\":", out[..], "}"));
        } else {
            send_text(sock, str("{\"id\":", id[..], ",\"error\":{\"code\":\"koffice_error\",\"message\":", value::quoted(err_msg)[..], "}}"));
        }
        return;
    }
    if method[..] == "koffice.prepareExport" {
        let sid = value::number(params, "sessionId");
        var out: u8[>..] = [];
        var err_msg: u8[>..] = [];
        if desktopkoffice::prepare_export(ko, ko_peer, workspace, state, sid, out, err_msg) {
            send_text(sock, str("{\"id\":", id[..], ",\"result\":", out[..], "}"));
        } else {
            send_text(sock, str("{\"id\":", id[..], ",\"error\":{\"code\":\"koffice_error\",\"message\":", value::quoted(err_msg)[..], "}}"));
        }
        return;
    }
    if method[..] == "koffice.save" {
        let sid = value::number(params, "sessionId");
        let expected = value::number(params, "expected");
        var out: u8[>..] = [];
        var err_msg: u8[>..] = [];
        if desktopkoffice::save_session(ko, ko_peer, workspace, state, sid, expected, out, err_msg) {
            send_text(sock, str("{\"id\":", id[..], ",\"result\":", out[..], "}"));
        } else {
            send_text(sock, str("{\"id\":", id[..], ",\"error\":{\"code\":\"koffice_error\",\"message\":", value::quoted(err_msg)[..], "}}"));
        }
        return;
    }
    if method[..] == "koffice.openNative" {
        let cwd_p = str(value::text(params, "cwd"));
        let rel_p = str(value::text(params, "path"));
        var resolved: u8[>..] = [];
        var root: u8[>..] = [];
        if !desktophttp::resolve_target(cwd_p[..], rel_p[..], workspace, resolved, root) || stat_kind(resolved, false) != 1 {
            send_text(sock, str("{\"id\":", id[..], ",\"error\":{\"code\":\"not_found\",\"message\":\"Office file not found\"}}"));
            return;
        }
        var err_msg: u8[>..] = [];
        if desktopkoffice::open_native(workspace, resolved[..], err_msg) {
            send_text(sock, str("{\"id\":", id[..], ",\"result\":{\"opened\":true}}"));
        } else {
            send_text(sock, str("{\"id\":", id[..], ",\"error\":{\"code\":\"koffice_error\",\"message\":", value::quoted(err_msg)[..], "}}"));
        }
        return;
    }
    send_text(sock, str("{\"id\":", id[..], ",\"error\":{\"code\":\"not_found\",\"message\":\"Unknown KOffice RPC method\"}}"));
}

fn append_permission_options(options: json::Node?, opts_json: u8[>..]&) {
    guard options else { return; }
    if !value::is_array(options) { return; }
    var first = true;
    json::each(options) { opt =>
        if !first { opts_json.push(','); }
        first = false;
        let oid = value::text(opt, "optionId");
        let oname = value::text(opt, "name");
        let okind = value::text(opt, "kind");
        format(opts_json, "{\"id\":", value::quoted(oid)[..], ",\"label\":", value::quoted(oname)[..],
            ",\"kind\":", value::quoted(if okind.len > 0 { okind } else { "allow_once" })[..], "}");
    }
}

fn handle_acp_event(hub: Hub&, ev: const desktopev::HostEvent&, state: const u8[:]) {
    let slot = ev.slot;
    if slot < 0 || slot >= MAX_THREADS { return; }
    if !hub.threads[slot].active {
        if ev.kind == desktopev::ACP_EXITED {
            hub.threads[slot].acp_alive = false;
            hub.threads[slot].release_after_turn = false;
            if hub.threads[slot].worker_thread != 0 {
                thread_wait(hub.threads[slot].worker_thread);
                hub.threads[slot].worker_thread = 0;
            }
            if hub.threads[slot].cmd_ch.id != 0 {
                channel::close(hub.threads[slot].cmd_ch);
                channel::release(hub.threads[slot].cmd_ch);
                hub.threads[slot].cmd_ch = channel::ByteChannel { id: 0 };
            }
        }
        return;
    }
    if ev.kind == desktopev::ACP_READY {
        if hub.threads[slot].ordinal == 1 {
            var arr: u8[>..] = [];
            format_items_array(hub, slot, arr);
            desktopdata::save_items_snapshot(state, hub.threads[slot].cwd[..], hub.threads[slot].native_id[..], arr[..]);
        }
        return;
    }
    if ev.kind == desktopev::ACP_RAW {
        if hub.raws.len < 8000 {
            let entry = str("{\"ts\":0,\"direction\":", value::quoted(ev.key)[..], ",\"text\":", value::quoted(ev.data)[..], "}");
            let start = hub.raw_pool.len;
            hub.raw_pool.append(entry[..]);
            hub.raws.push(RawSlot { thread_slot: slot, start: start, length: entry.len });
        }
        return;
    }
    if ev.kind == desktopev::ACP_THOUGHT {
        let tj = turn_id_json(hub.threads[slot]);
        if hub.threads[slot].active_thought_slot < 0 {
            hub.threads[slot].ordinal++;
            let ord = hub.threads[slot].ordinal;
            let tid = str("thought-", ord);
            hub.threads[slot].active_thought_id.clear();
            hub.threads[slot].active_thought_id.append(tid[..]);
            hub.threads[slot].active_thought_ord = ord;
            clear_chunks(hub, slot, 1);
            append_chunk(hub, slot, 1, ev.data[..]);
            let item = str("{\"id\":", value::quoted(tid)[..], ",\"ordinal\":", ord,
                ",\"ts\":null,\"turnId\":", tj[..], ",\"type\":\"reasoning\",\"text\":",
                value::quoted(ev.data)[..], ",\"streaming\":true}");
            hub.threads[slot].active_thought_slot = push_item(hub, slot, ord, "", item[..]);
            broadcast_thread_event(hub, slot, str("{\"type\":\"item_added\",\"item\":", item[..], "}")[..]);
        } else {
            append_chunk(hub, slot, 1, ev.data[..]);
            broadcast_thread_event(hub, slot, str("{\"type\":\"text_delta\",\"itemId\":",
                value::quoted(hub.threads[slot].active_thought_id)[..], ",\"delta\":", value::quoted(ev.data)[..], "}")[..]);
        }
        return;
    }
    if ev.kind == desktopev::ACP_TEXT {
        let tj = turn_id_json(hub.threads[slot]);
        if hub.threads[slot].active_thought_slot >= 0 {
            var ttext: u8[>..] = [];
            collect_chunks(hub, slot, 1, ttext);
            let done_t = str("{\"id\":", value::quoted(hub.threads[slot].active_thought_id)[..],
                ",\"ordinal\":", hub.threads[slot].active_thought_ord,
                ",\"ts\":null,\"turnId\":", tj[..], ",\"type\":\"reasoning\",\"text\":",
                value::quoted(ttext)[..], ",\"streaming\":false}");
            update_item(hub, hub.threads[slot].active_thought_slot, done_t[..]);
            broadcast_thread_event(hub, slot, str("{\"type\":\"item_updated\",\"item\":", done_t[..], "}")[..]);
            hub.threads[slot].active_thought_slot = -1;
            hub.threads[slot].active_thought_id.clear();
            clear_chunks(hub, slot, 1);
        }
        if hub.threads[slot].active_msg_slot < 0 {
            hub.threads[slot].ordinal++;
            let ord = hub.threads[slot].ordinal;
            let mid = str("msg-", ord);
            hub.threads[slot].active_msg_id.clear();
            hub.threads[slot].active_msg_id.append(mid[..]);
            hub.threads[slot].active_msg_ord = ord;
            clear_chunks(hub, slot, 0);
            append_chunk(hub, slot, 0, ev.data[..]);
            let item = str("{\"id\":", value::quoted(mid)[..], ",\"ordinal\":", ord,
                ",\"ts\":null,\"turnId\":", tj[..], ",\"type\":\"agent_message\",\"text\":",
                value::quoted(ev.data)[..], ",\"streaming\":true}");
            hub.threads[slot].active_msg_slot = push_item(hub, slot, ord, "", item[..]);
            broadcast_thread_event(hub, slot, str("{\"type\":\"item_added\",\"item\":", item[..], "}")[..]);
        } else {
            append_chunk(hub, slot, 0, ev.data[..]);
            broadcast_thread_event(hub, slot, str("{\"type\":\"text_delta\",\"itemId\":",
                value::quoted(hub.threads[slot].active_msg_id)[..], ",\"delta\":", value::quoted(ev.data)[..], "}")[..]);
        }
        return;
    }
    if ev.kind == desktopev::ACP_TOOL_ADD || ev.kind == desktopev::ACP_TOOL_UPDATE {
        finalize_streaming_items(hub, slot);
        var nodes: json::Node[>..] = [];
        var buf: u8[>..] = [];
        let u, err = json::parse(ev.data, nodes, buf);
        if err.len != 0 { return; }
        let call_id = value::text(u, "toolCallId");
        if call_id.len == 0 { return; }
        let existing_idx = find_tool_item(hub, slot, call_id);
        let raw_kind = value::text(u, "kind");
        let raw_title = value::text(u, "title");
        let raw_status = value::text(u, "status");
        let meta = json::member(u, "_meta");
        let meta_name = value::text(meta, "toolName");
        let raw_in = json::member(u, "rawInput");
        let raw_out = json::member(u, "rawOutput");
        let content_node = json::member(u, "content");
        let loc_node = json::member(u, "locations");

        if existing_idx < 0 {
            hub.threads[slot].ordinal++;
            let ord = hub.threads[slot].ordinal;
            let kind = normalize_tool_kind(raw_kind);
            let status = normalize_tool_status(if raw_status.len > 0 { raw_status } else { "pending" });
            let tname = if meta_name.len > 0 { meta_name } else { raw_title };
            let in_json: u8[>..] = if raw_in { value::encode(raw_in) } else { str("null") };
            let out_json: u8[>..] = if raw_out { value::encode(raw_out) } else { str("null") };
            var mapped_content: u8[>..] = [];
            map_tool_content(content_node, mapped_content);
            var mapped_locs: u8[>..] = [];
            map_locations(loc_node, mapped_locs);
            let tj = turn_id_json(hub.threads[slot]);
            let item = str("{\"id\":", value::quoted(call_id)[..], ",\"ordinal\":", ord,
                ",\"ts\":null,\"turnId\":", tj[..], ",\"type\":\"tool_call\",\"callId\":", value::quoted(call_id)[..],
                ",\"kind\":", value::quoted(kind)[..],
                ",\"name\":", value::quoted(tname)[..],
                ",\"title\":", value::quoted(if raw_title.len > 0 { raw_title } else { tname })[..],
                ",\"status\":", value::quoted(status)[..],
                ",\"input\":", in_json[..], ",\"output\":", out_json[..],
                ",\"content\":", mapped_content[..], ",\"locations\":", mapped_locs[..], ",\"childThreadIds\":[]}");
            push_item(hub, slot, ord, call_id, item[..]);
            broadcast_thread_event(hub, slot, str("{\"type\":\"item_added\",\"item\":", item[..], "}")[..]);
        } else {
            var pnodes: json::Node[>..] = [];
            var pbuf: u8[>..] = [];
            let prev, perr = json::parse(item_slice(hub, existing_idx), pnodes, pbuf);
            if perr.len != 0 { return; }
            let ord = hub.items[existing_idx].ordinal;
            let kind = if raw_kind.len > 0 { normalize_tool_kind(raw_kind) } else { value::text(prev, "kind") };
            let tname = if meta_name.len > 0 { meta_name } else { value::text(prev, "name") };
            let title = if raw_title.len > 0 { raw_title } else { value::text(prev, "title") };
            let status = if raw_status.len > 0 { normalize_tool_status(raw_status) } else { value::text(prev, "status") };
            let in_json: u8[>..] = if raw_in { value::encode(raw_in) } else if json::member(prev, "input") { value::encode(json::member(prev, "input")) } else { str("null") };
            let out_json: u8[>..] = if raw_out { value::encode(raw_out) } else if json::member(prev, "output") { value::encode(json::member(prev, "output")) } else { str("null") };
            var mapped_content: u8[>..] = [];
            if content_node { map_tool_content(content_node, mapped_content); }
            else if json::member(prev, "content") { mapped_content.append(value::encode(json::member(prev, "content"))[..]); }
            else { mapped_content.append("[]"); }
            var mapped_locs: u8[>..] = [];
            if loc_node { map_locations(loc_node, mapped_locs); }
            else if json::member(prev, "locations") { mapped_locs.append(value::encode(json::member(prev, "locations"))[..]); }
            else { mapped_locs.append("[]"); }
            let tj = turn_id_json(hub.threads[slot]);
            let item = str("{\"id\":", value::quoted(call_id)[..], ",\"ordinal\":", ord,
                ",\"ts\":null,\"turnId\":", tj[..], ",\"type\":\"tool_call\",\"callId\":", value::quoted(call_id)[..],
                ",\"kind\":", value::quoted(kind)[..],
                ",\"name\":", value::quoted(tname)[..],
                ",\"title\":", value::quoted(title)[..],
                ",\"status\":", value::quoted(status)[..],
                ",\"input\":", in_json[..], ",\"output\":", out_json[..],
                ",\"content\":", mapped_content[..], ",\"locations\":", mapped_locs[..], ",\"childThreadIds\":[]}");
            update_item(hub, existing_idx, item[..]);
            broadcast_thread_event(hub, slot, str("{\"type\":\"item_updated\",\"item\":", item[..], "}")[..]);
        }
        return;
    }
    if ev.kind == desktopev::ACP_COMMANDS {
        hub.commands_start[slot] = hub.commands_pool.len;
        hub.commands_len[slot] = ev.data.len;
        hub.commands_pool.append(ev.data[..]);
        broadcast_thread_event(hub, slot, str("{\"type\":\"commands\",\"commands\":", ev.data[..], "}")[..]);
        return;
    }
    if ev.kind == desktopev::ACP_PERMISSION {
        let next_st = desktop_policy::turn_next(hub.threads[slot].turn_state, 1);
        if next_st >= 0 { hub.threads[slot].turn_state = next_st; }
        hub.threads[slot].ordinal++;
        let ord = hub.threads[slot].ordinal;
        let rid = str("req-", ord);
        var pnodes: json::Node[>..] = [];
        var pbuf: u8[>..] = [];
        let params, perr = json::parse(ev.data, pnodes, pbuf);
        let tc = if perr.len == 0 { json::member(params, "toolCall") } else { null };
        let title = if tc && value::text(tc, "title").len > 0 { value::text(tc, "title") } else { "Permission required" };
        var opts_json = str("[");
        if perr.len == 0 {
            append_permission_options(json::member(params, "options"), opts_json);
        }
        opts_json.push(']');
        let detail = if value::flag(json::member(params, "_meta"), "aster/explicitReview") {
            value::quoted(value::text(json::member(tc, "rawInput"), "command"))
        } else { str("null") };
        let tj = turn_id_json(hub.threads[slot]);
        let item = str("{\"id\":", value::quoted(rid)[..], ",\"ordinal\":", ord,
            ",\"ts\":null,\"turnId\":", tj[..], ",\"type\":\"request\",\"requestId\":", value::quoted(rid)[..],
            ",\"callId\":null,\"title\":", value::quoted(title)[..], ",\"detail\":", detail[..], ",\"body\":{\"type\":\"permission\",\"options\":",
            opts_json[..], "},\"resolution\":null,\"resolvedAt\":null,\"fileWrite\":null,\"confirmationTimeout\":null,\"timedOut\":null}");
        hub.threads[slot].pending_permission = push_item(hub, slot, ord, "", item[..]);
        broadcast_thread_event(hub, slot, str("{\"type\":\"item_added\",\"item\":", item[..], "}")[..]);
        var summary: u8[>..] = [];
        format_live_summary(hub.threads[slot], summary);
        broadcast_thread_event(hub, slot, str("{\"type\":\"summary\",\"thread\":", summary[..], "}")[..]);
        return;
    }
    if ev.kind == desktopev::ACP_ERROR {
        finalize_streaming_items(hub, slot);
        hub.threads[slot].turn_state = 0;
        hub.threads[slot].last_error = true;
        let tj = turn_id_json(hub.threads[slot]);
        let err_text = if ev.data.len > 0 { ev.data[..] } else { "Agent error" };
        hub.threads[slot].ordinal++;
        let nord = hub.threads[slot].ordinal;
        let notice = str("{\"id\":\"notice-", nord, "\",\"ordinal\":", nord,
            ",\"ts\":null,\"turnId\":", tj[..], ",\"type\":\"notice\",\"level\":\"error\",\"text\":",
            value::quoted(err_text)[..], "}");
        push_item(hub, slot, nord, "", notice[..]);
        broadcast_thread_event(hub, slot, str("{\"type\":\"item_added\",\"item\":", notice[..], "}")[..]);
        hub.threads[slot].ordinal++;
        let ord = hub.threads[slot].ordinal;
        let te = str("{\"id\":\"turn-", ord, "\",\"ordinal\":", ord,
            ",\"ts\":null,\"turnId\":", tj[..], ",\"type\":\"turn_end\",\"stopReason\":\"error\",\"usage\":null,\"durationMs\":null}");
        push_item(hub, slot, ord, "", te[..]);
        broadcast_thread_event(hub, slot, str("{\"type\":\"item_added\",\"item\":", te[..], "}")[..]);
        var summary: u8[>..] = [];
        format_live_summary(hub.threads[slot], summary);
        broadcast_thread_event(hub, slot, str("{\"type\":\"summary\",\"thread\":", summary[..], "}")[..]);
        broadcast_all(hub, str("{\"event\":\"thread.completed\",\"data\":{\"thread\":", summary[..], "}}")[..]);
        broadcast_all(hub, str("{\"event\":\"threads.upserted\",\"data\":{\"threads\":[", summary[..], "]}}")[..]);
        return;
    }
    if ev.kind == desktopev::ACP_TURN_DONE {
        if hub.threads[slot].release_after_turn { channel::close(hub.threads[slot].cmd_ch); }
        finalize_streaming_items(hub, slot);
        let next_st = desktop_policy::turn_next(hub.threads[slot].turn_state, 4);
        if next_st >= 0 { hub.threads[slot].turn_state = next_st; } else { hub.threads[slot].turn_state = 0; }
        let stop_reason = if ev.key.len > 0 { ev.key[..] } else { "end_turn" };
        hub.threads[slot].last_error = stop_reason == "error";
        let tj = turn_id_json(hub.threads[slot]);
        if stop_reason == "error" && ev.data.len > 0 {
            hub.threads[slot].ordinal++;
            let nord = hub.threads[slot].ordinal;
            let notice = str("{\"id\":\"notice-", nord, "\",\"ordinal\":", nord,
                ",\"ts\":null,\"turnId\":", tj[..], ",\"type\":\"notice\",\"level\":\"error\",\"text\":",
                value::quoted(ev.data[..])[..], "}");
            push_item(hub, slot, nord, "", notice[..]);
            broadcast_thread_event(hub, slot, str("{\"type\":\"item_added\",\"item\":", notice[..], "}")[..]);
        }
        hub.threads[slot].ordinal++;
        let ord = hub.threads[slot].ordinal;
        let te = str("{\"id\":\"turn-", ord, "\",\"ordinal\":", ord,
            ",\"ts\":null,\"turnId\":", tj[..], ",\"type\":\"turn_end\",\"stopReason\":",
            value::quoted(stop_reason)[..], ",\"usage\":null,\"durationMs\":null}");
        push_item(hub, slot, ord, "", te[..]);
        broadcast_thread_event(hub, slot, str("{\"type\":\"item_added\",\"item\":", te[..], "}")[..]);
        var arr: u8[>..] = [];
        format_items_array(hub, slot, arr);
        desktopdata::save_items_snapshot(state, hub.threads[slot].cwd[..], hub.threads[slot].native_id[..], arr[..]);
        desktopdata::save_default_title(state, hub.threads[slot].cwd[..], hub.threads[slot].native_id[..], hub.threads[slot].title[..]);
        var summary: u8[>..] = [];
        format_live_summary(hub.threads[slot], summary);
        broadcast_thread_event(hub, slot, str("{\"type\":\"summary\",\"thread\":", summary[..], "}")[..]);
        broadcast_all(hub, str("{\"event\":\"thread.completed\",\"data\":{\"thread\":", summary[..], "}}")[..]);
        broadcast_all(hub, str("{\"event\":\"threads.upserted\",\"data\":{\"threads\":[", summary[..], "]}}")[..]);
        return;
    }
    if ev.kind == desktopev::ACP_EXITED {
        hub.threads[slot].acp_alive = false;
        hub.threads[slot].release_after_turn = false;
        if hub.threads[slot].worker_thread != 0 {
            thread_wait(hub.threads[slot].worker_thread);
            hub.threads[slot].worker_thread = 0;
        }
        if hub.threads[slot].cmd_ch.id != 0 {
            channel::close(hub.threads[slot].cmd_ch);
            channel::release(hub.threads[slot].cmd_ch);
            hub.threads[slot].cmd_ch = channel::ByteChannel { id: 0 };
        }
        if hub.threads[slot].turn_state != 0 {
            finalize_streaming_items(hub, slot);
            hub.threads[slot].turn_state = 0;
            var summary: u8[>..] = [];
            format_live_summary(hub.threads[slot], summary);
            broadcast_thread_event(hub, slot, str("{\"type\":\"summary\",\"thread\":", summary[..], "}")[..]);
            broadcast_all(hub, str("{\"event\":\"thread.completed\",\"data\":{\"thread\":", summary[..], "}}")[..]);
        }
    }
}

struct AsyncRpcTask {
    connection: i64,
    cidx: i64,
    id: u8[],
    method: u8[],
    arg1: u8[],
    arg2: u8[],
    workspace: u8[],
    product: u8[],
    state: u8[] = "",
    include_alternatives: bool = false,
}

thread_fn async_rpc_worker(task: AsyncRpcTask) {
    var out: u8[>..] = [];
    var payload: u8[>..] = [];
    if task.method[..] == "fs.list" {
        if desktopdata::fs_list(task.arg1[..], task.workspace[..], out) {
            format(payload, "{\"id\":", task.id[..], ",\"result\":", out[..], "}");
        } else {
            format(payload, "{\"id\":", task.id[..], ",\"error\":{\"code\":\"bad_request\",\"message\":\"Directory unavailable\"}}");
        }
    } else if task.method[..] == "fs.find" {
        if desktopdata::fs_find(task.arg1[..], task.arg2[..], task.workspace[..], out) {
            format(payload, "{\"id\":", task.id[..], ",\"result\":", out[..], "}");
        } else {
            format(payload, "{\"id\":", task.id[..], ",\"error\":{\"code\":\"bad_request\",\"message\":\"File search unavailable\"}}");
        }
    } else if task.method[..] == "workspace.gitStatus" {
        desktopdata::git_status(task.arg1[..], task.workspace[..], out);
        format(payload, "{\"id\":", task.id[..], ",\"result\":", out[..], "}");
    } else if task.method[..] == "workspace.gitDiff" {
        desktopdata::git_diff(task.arg1[..], task.arg2[..], task.workspace[..], out);
        format(payload, "{\"id\":", task.id[..], ",\"result\":", out[..], "}");
    } else if task.method[..] == "workspace.worktrees" {
        desktopdata::git_worktrees(task.arg1[..], task.workspace[..], out);
        format(payload, "{\"id\":", task.id[..], ",\"result\":", out[..], "}");
    } else if task.method[..] == "agents.probe" {
        var paths: u8[>..] = [];
        desktopharness::codex_candidates(paths, task.state[..], task.arg2.len == 0 || task.include_alternatives);
        codex_candidate_results(paths[..], task.arg1[..], task.arg2[..], task.state[..], out);
        format(payload, "{\"id\":", task.id[..], ",\"result\":{\"candidatePaths\":", paths[..],
            ",\"candidateResults\":", out[..], "}}");
    } else if task.method[..] == "agents.refresh" {
        desktopacp::refresh_agents(task.state, task.product, out);
        format(payload, "{\"id\":", task.id[..], ",\"result\":", out[..], "}");
    } else if task.method[..] == "market" {
        if desktopcatalog::registry(task.arg1, out) {
            format(payload, "{\"id\":", task.id[..], ",\"result\":", out[..], "}");
        } else {
            format(payload, "{\"id\":", task.id[..], ",\"error\":{\"code\":\"market_unavailable\",\"message\":\"Connector catalog unavailable. Retry or open Installed.\"}}");
        }
    } else if task.method[..] == "providers.probe" {
        let status = desktopproviders::probe(task.arg1, out);
        format(payload, "{\"id\":", task.id[..], ",\"result\":{\"status\":", value::quoted(status)[..]);
        if status == "available" { format(payload, ",\"models\":[", out[..], "]"); }
        payload.append("}}");
    } else if task.method[..] == "providers.native" {
        desktopdata::providers_native(task.workspace[..], task.product[..], out);
        format(payload, "{\"id\":", task.id[..], ",\"result\":", out[..], "}");
    } else if task.method[..] == "voice.transcribe" {
        var nodes: json::Node[>..] = [];
        var decoded: u8[>..] = [];
        let req, err = json::parse(task.arg1, nodes, decoded);
        let params = if err.len == 0 { json::member(req, "params") } else { json::member(req, "missing") };
        var message: u8[>..] = [];
        if desktopvoice::transcribe(params, out, message) {
            format(payload, "{\"id\":", task.id[..], ",\"result\":", out[..], "}");
        } else {
            format(payload, "{\"id\":", task.id[..], ",\"error\":{\"code\":\"bad_request\",\"message\":",
                value::quoted(if message.len > 0 { message[..] } else { "Voice request failed" })[..], "}}");
        }
    } else if task.method[..] == "app.checkUpdate" {
        if desktopwindow::bridge_ready() && desktopwindow::request("checkUpdate", "", 60000, out) {
            format(payload, "{\"id\":", task.id[..], ",\"result\":", out[..], "}");
        } else {
            format(payload, "{\"id\":", task.id[..], ",\"result\":{\"currentVersion\":\"9.5.2\",\"latestVersion\":null,\"available\":false,\"canAutoInstall\":false,\"releaseUrl\":null,\"notes\":null,\"publishedAt\":null}}");
        }
    } else if task.method[..] == "app.installUpdate" {
        if desktopwindow::bridge_ready() && desktopwindow::request("installUpdate", "", 120000, out) {
            format(payload, "{\"id\":", task.id[..], ",\"result\":", out[..], "}");
        } else {
            format(payload, "{\"id\":", task.id[..], ",\"error\":{\"code\":\"unsupported_method\",\"message\":\"app.installUpdate requires the desktop window\"}}");
        }
    } else {
        return;
    }
    desktopev::post(desktopev::HostEvent {
        kind: desktopev::RPC_REPLY,
        slot: task.cidx,
        code: task.connection,
        data: payload[..],
        ..
    });
}

// Single-owner central event loop. Serializes all WebSocket writes and owns all mutable state.
fn event_loop(workspace: const u8[:], state: const u8[:], product: const u8[:], secret: const u8[:]) {
    var hub = Hub { .. };
    var ko = desktopkoffice::Bridge { .. };
    var ko_peer = rpc::Peer { .. };
    spawn_standby(hub, workspace, state, product);
    var connection: i64 = 0;
    var checked_at: i64 = 0;
    loop {
        poll_standby(hub);
        let at = time::wall_ns() / 1000000;
        if at < checked_at || at - checked_at >= 1000 {
            checked_at = at;
            dispatch_due(hub, workspace, state, product, at);
        }
        let ev, available = qget<desktopev::HostEvent>(100);
        if !available { continue; }
        if ev.kind == desktopev::WS_OPENED {
            var assigned: i64 = -1;
            if desktop_policy::slot_admitted(hub.active_clients, MAX_CLIENTS) {
                for i in MAX_CLIENTS {
                    if !hub.clients[i].active {
                        connection++;
                        hub.clients[i] = Client {
                            connection: connection,
                            active: true,
                            socket: ev.socket,
                            authenticated: ev.flag,
                            hello: false,
                            lan: ev.extra[..] == "1",
                            ..
                        };
                        hub.active_clients++;
                        assigned = i;
                        break;
                    }
                }
            }
            channel::try_send(ev.mailbox, str(assigned));
            continue;
        }
        if ev.kind == desktopev::WS_CLOSED {
            if ev.slot >= 0 && ev.slot < MAX_CLIENTS && hub.clients[ev.slot].active {
                net::close(hub.clients[ev.slot].socket);
                hub.clients[ev.slot] = Client { .. };
                if hub.active_clients > 0 { hub.active_clients--; }
            }
            continue;
        }
        if ev.kind == desktopev::WS_CONTROL {
            if ev.slot >= 0 && ev.slot < MAX_CLIENTS && hub.clients[ev.slot].active {
                send_frame(hub.clients[ev.slot].socket, ev.code as! u8, ev.data);
            }
            continue;
        }
        if ev.kind == desktopev::WS_RPC {
            if ev.slot >= 0 && ev.slot < MAX_CLIENTS && hub.clients[ev.slot].active {
                handle_rpc(hub, ko, ko_peer, ev.slot, ev.data, workspace, state, product, secret);
                compact_pools_if_idle(hub);
            }
            continue;
        }
        if ev.kind == desktopev::RPC_REPLY {
            // A reload can reuse both the client slot and request ID while a worker is running.
            if ev.slot >= 0 && ev.slot < MAX_CLIENTS && hub.clients[ev.slot].active &&
               hub.clients[ev.slot].connection == ev.code {
                send_text(hub.clients[ev.slot].socket, ev.data[..]);
            }
            continue;
        }
        if ev.kind >= desktopev::ACP_READY {
            handle_acp_event(hub, ev, state);
            compact_pools_if_idle(hub);
        }
    }
}
