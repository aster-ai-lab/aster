// Small Codex app-server bridge for the K Desktop Host.
namespace desktopcodex;

import std;
import json;
import sync;
import os;
import uuid;
import aster_os;
import aster_core.process;
import aster_core.accounts;
import aster_core.store_files;
import aster_core.config;
import aster_core.config_paths;
import channel;
import aster_core.stdio_rpc;
import aster_core.value;
import .events;
import .harnesses;
import .acp_runtime;
import .history;

struct Launch {
    slot: i64,
    cwd: u8[],
    state: u8[],
    session_id: u8[],
    binary: u8[] = "",
    model: u8[],
    mode: u8[],
    prompt: u8[],
    fork: bool = false,
    cmd_ch: channel::ByteChannel,
    ready_ch: channel::ByteChannel,
}

fn append_switch_result(out: u8[>..]&, thread_id: const u8[:], session_id: const u8[:],
                        draft: const u8[:], candidate: const u8[:], source: const u8[:],
                        status: const u8[:], reason: const u8[:], mutated: bool) {
    out.clear();
    out.append("{\"threadId\":"); out.append(value::quoted(thread_id)[..]);
    out.append(",\"originalSessionId\":"); out.append(value::quoted(session_id)[..]);
    out.append(",\"draft\":"); out.append(value::quoted(draft)[..]);
    out.append(",\"candidatePath\":"); out.append(value::quoted(candidate)[..]);
    out.append(",\"candidateSource\":"); out.append(value::quoted(source)[..]);
    out.append(",\"status\":"); out.append(value::quoted(status)[..]);
    out.append(",\"failureReason\":");
    if reason.len > 0 { out.append(value::quoted(reason)[..]); } else { out.append("null"); }
    format(out, ",\"mutatedOriginalSession\":", mutated, "}");
}

fn send(peer: rpc::Peer&, payload: const u8[:]) -> bool { return rpc::send(peer, payload); }

fn receive(peer: rpc::Peer&, out: u8[>..]&) -> i64 {
    out.clear();
    return desktopacp::recv_line_poll(peer, out);
}

fn wait_reply(peer: rpc::Peer&, expected: i64, out: u8[>..]&) -> bool {
    out.clear();
    for _ in 0..8192 {
        if !rpc::live(peer) { return false; }
        var line: u8[>..] = [];
        let status = receive(peer, line);
        if status < 0 { return false; }
        if status == 0 { sleep_ms(1); continue; }
        var nodes: json::Node[>..] = [];
        var decoded: u8[>..] = [];
        let packet, issue = json::parse(line, nodes, decoded);
        if issue.len != 0 { continue; }
        if value::number(packet, "id", -1) == expected {
            if json::member(packet, "error") { return false; }
            let result = json::member(packet, "result");
            if result { out.append(value::encode(result)[..]); }
            return true;
        }
    }
    return false;
}

const CODEX_PROBE_MS: i64 = 2500;

fn probe_reply(peer: rpc::Peer&, expected: i64, out: u8[>..]&, reason: u8[>..]&) -> bool {
    out.clear();
    reason.clear();
    for _ in 0..8192 {
        if !rpc::live(peer) { reason.append("deadline"); return false; }
        var line: u8[>..] = [];
        let status = receive(peer, line);
        if status < 0 { reason.append("eof"); return false; }
        if status == 0 { continue; }
        var nodes: json::Node[>..] = [];
        var decoded: u8[>..] = [];
        let packet, issue = json::parse(line, nodes, decoded);
        if issue.len != 0 { continue; }
        if value::number(packet, "id", -1) != expected { continue; }
        let error = json::member(packet, "error");
        if error {
            let code = value::text(error, "code");
            if code == "thread_not_found" || code == "method_not_found" || code == "unsupported" ||
               code == "thread_read_unsupported" || code == "thread_turns_unsupported" {
                reason.append(code);
            } else if value::number(error, "code") == -32601 { reason.append("method_not_found"); }
            else { reason.append("rpc_error"); }
            return false;
        }
        let result = json::member(packet, "result");
        if !result { reason.append("missing_result"); return false; }
        out.append(value::encode(result)[..]);
        return true;
    }
    reason.append("reply_limit");
    return false;
}

fn append_probe_result(out: u8[>..]&, binary: const u8[:], source: const u8[:], session_id: const u8[:],
                      capability: const u8[:], version: const u8[:], reason: const u8[:], deadline_ms: i64) {
    out.clear();
    out.append("{\"candidatePath\":"); out.append(value::quoted(binary)[..]);
    out.append(",\"candidateSource\":"); out.append(value::quoted(source)[..]);
    out.append(",\"version\":");
    if version.len > 0 { out.append(value::quoted(version)[..]); } else { out.append("null"); }
    out.append(",\"capability\":"); out.append(value::quoted(capability)[..]);
    out.append(",\"failureReason\":");
    if reason.len > 0 { out.append(value::quoted(reason)[..]); } else { out.append("null"); }
    format(out, ",\"probeDeadlineMs\":", deadline_ms,
        ",\"originalSessionId\":", value::quoted(session_id)[..],
        ",\"mutatedOriginalSession\":false}");
}

// A version query must never use the account's live models_cache.json.
fn cli_version(binary: const u8[:], state: const u8[:], version: u8[>..]&) {
    if state.len == 0 || !store::private_dir(state) { return; }
    var id: u8[>..] = [];
    uuid::format(uuid::v4(), id);
    let dir = config::join_path(state, str("codex-probe-", id[..]));
    if stat_kind(dir, false) != 0 || !store::private_dir(dir) { return; }
    defer remove_dir_all(dir);
    let env = str("HOME=", dir[..], "\0USERPROFILE=", dir[..], "\0CODEX_HOME=", dir[..], "\0ASTER_HOME=", dir[..], "\0");
    let argv = str(binary, "\0--version\0\0");
    var stdout: u8[>..] = [];
    var stderr: u8[>..] = [];
    if process::run(argv, dir, " ", CODEX_PROBE_MS, 1024, sync::cancel_token_none(), stdout, stderr, -1, "", env, true) != 0 { return; }
    let program, reported, ok = split_once(trim(stdout[..]), ' ');
    if ok && program == "codex-cli" && accounts::codex_release(reported) >= 0 {
        for c in reported {
            if !contains("0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ.-+", c) { return; }
        }
        version.append(reported);
    }
}

// Probe only read methods against a copied identifier. In particular, this
// path never sends thread/start, thread/resume, thread/fork, or turn/start.
fn probe(binary: const u8[:], cwd: const u8[:], session_id: const u8[:], state: const u8[:], out: u8[>..]&) -> bool {
    var source: u8[>..] = [];
    desktopharness::codex_source(binary, source, state);
    if session_id.len == 0 || session_id.len > 512 {
        append_probe_result(out, binary, source[..], session_id, "invalid", "", "missing_session_id", CODEX_PROBE_MS);
        return false;
    }
    var token = sync::cancel_token_new();
    defer sync::cancel_token_release(token);
    var argv: u8[>..] = [];
    desktopharness::append_codex_argv(binary, argv);
    var env_block: u8[>..] = [];
    let pref = desktopharness::settings(state, "codex");
    desktopharness::apply_arguments(pref, argv);
    // A read probe needs its own session home, not the credentials of other providers.
    if pref.access.managed {
        desktopacp::build_acp_env(state, env_block, pref.search, "", "codex");
        if !pref.enabled || !pref.access.history || env_block.len == 0 {
            append_probe_result(out, binary, source[..], session_id, "unavailable", "", "access_denied", CODEX_PROBE_MS);
            return false;
        }
    } else if desktopacp::strict_isolation(state) {
        format(env_block, "ASTER_HOME=", state, "\0HOME=", state, "\0USERPROFILE=", state, "\0ASTER_STRICT_ISOLATION=1\0");
    } else {
        var codex_home: u8[>..] = [];
        if env("CODEX_HOME", codex_home) && codex_home.len > 0 {
            format(env_block, "CODEX_HOME=", codex_home[..], "\0");
        }
    }
    if !pref.access.managed && pref.search.len > 0 { format(env_block, "PATH=", pref.search[..], "\0"); }
    var peer = rpc::Peer { .. };
    if !rpc::open(peer, argv[..], cwd, token, CODEX_PROBE_MS, false, env_block[..], true) {
        append_probe_result(out, binary, source[..], session_id, "unavailable", "", "spawn_failed", CODEX_PROBE_MS);
        return false;
    }
    defer rpc::close(peer);
    if !send(peer, "{\"id\":1,\"method\":\"initialize\",\"params\":{\"clientInfo\":{\"name\":\"aster-codex-probe\",\"version\":\"9.5.2\"},\"capabilities\":{\"experimentalApi\":true}}}") {
        append_probe_result(out, binary, source[..], session_id, "unavailable", "", "initialize_send_failed", CODEX_PROBE_MS);
        return false;
    }
    var response: u8[>..] = [];
    var reason: u8[>..] = [];
    if !probe_reply(peer, 1, response, reason) {
        append_probe_result(out, binary, source[..], session_id, if reason[..] == "deadline" { "timeout" } else { "incompatible" }, "", reason[..], CODEX_PROBE_MS);
        return false;
    }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let init, parse_error = json::parse(response, nodes, decoded);
    if parse_error.len != 0 {
        append_probe_result(out, binary, source[..], session_id, "incompatible", "", "invalid_initialize", CODEX_PROBE_MS);
        return false;
    }
    var version: u8[>..] = [];
    let server_info = json::member(init, "serverInfo");
    let reported = value::text(server_info, "version");
    if reported.len > 0 { version.append(reported); }
    else {
        let top_version = value::text(init, "version");
        if top_version.len > 0 { version.append(top_version); }
    }
    if !send(peer, "{\"method\":\"initialized\",\"params\":{}}") {
        append_probe_result(out, binary, source[..], session_id, "incompatible", version[..], "initialized_send_failed", CODEX_PROBE_MS);
        return false;
    }
    let read_request = str("{\"id\":2,\"method\":\"thread/read\",\"params\":{\"threadId\":", value::quoted(session_id)[..], "}}");
    if !send(peer, read_request[..]) || !probe_reply(peer, 2, response, reason) {
        append_probe_result(out, binary, source[..], session_id, if reason[..] == "deadline" { "timeout" } else { "incompatible" }, version[..], if reason.len > 0 { reason[..] } else { "thread_read_failed" }, CODEX_PROBE_MS);
        return false;
    }
    let turns_request = str("{\"id\":3,\"method\":\"thread/turns/list\",\"params\":{\"threadId\":", value::quoted(session_id)[..], ",\"limit\":1}}");
    if !send(peer, turns_request[..]) || !probe_reply(peer, 3, response, reason) {
        append_probe_result(out, binary, source[..], session_id, if reason[..] == "deadline" { "timeout" } else { "incompatible" }, version[..], if reason.len > 0 { reason[..] } else { "thread_turns_list_failed" }, CODEX_PROBE_MS);
        return false;
    }
    append_probe_result(out, binary, source[..], session_id, "compatible", version[..], "", CODEX_PROBE_MS);
    return true;
}

fn run_turn(slot: i64, peer: rpc::Peer&, thread_id: const u8[:], prompt: const u8[:], cmd_ch: channel::ByteChannel, request_id: i64&) -> bool {
    request_id++;
    let turn = str("{\"id\":", request_id, ",\"method\":\"turn/start\",\"params\":{\"threadId\":", value::quoted(thread_id)[..],
        ",\"input\":[{\"type\":\"text\",\"text\":", value::quoted(prompt)[..], ",\"text_elements\":[]}]}}");
    desktopacp::post_raw(slot, "sent", turn[..]);
    if !send(peer, turn[..]) { return false; }
    var turn_id: u8[>..] = [];
    let startup_deadline = clock_ns() + 30000000000;
    var idle: i64 = 0;
    loop {
        if turn_id.len == 0 && clock_ns() >= startup_deadline {
            desktopev::post(desktopev::HostEvent { kind: desktopev::ACP_ERROR, slot: slot, data: "Codex turn startup timed out", .. });
            desktopev::post(desktopev::HostEvent { kind: desktopev::ACP_TURN_DONE, slot: slot, key: "error", .. });
            return false;
        }
        var cmd: u8[>..] = [];
        let got = channel::try_recv(cmd_ch, cmd);
        if got < 0 { return false; }
        if got == 1 {
            var cn: json::Node[>..] = [];
            var cb: u8[>..] = [];
            let request, err = json::parse(cmd, cn, cb);
            if err.len == 0 {
                let op = value::text(request, "op");
                if op == "detach" { return false; }
                if op == "interrupt" {
                    if turn_id.len == 0 { return false; }
                    request_id++;
                    send(peer, str("{\"id\":", request_id, ",\"method\":\"turn/interrupt\",\"params\":{\"threadId\":", value::quoted(thread_id)[..], ",\"turnId\":", value::quoted(turn_id[..])[..], "}}"));
                }
                if op == "send" {
                    let next = value::text(request, "text");
                    if next.len > 0 { continue; }
                }
            }
        }
        var line: u8[>..] = [];
        let status = receive(peer, line);
        if status < 0 { return false; }
        if status == 0 { idle++; sleep_ms(if idle < 50 { 1 } else { 5 }); continue; }
        idle = 0;
        var nodes: json::Node[>..] = [];
        var decoded: u8[>..] = [];
        let packet, issue = json::parse(line, nodes, decoded);
        if issue.len != 0 { continue; }
        desktopacp::post_raw(slot, "received", line[..]);
        if value::number(packet, "id", -1) == request_id {
            let error = json::member(packet, "error");
            if error {
                let message = value::text(error, "message");
                let error_text = str(if message.len > 0 { message } else { "Codex turn/start failed" });
                desktopev::post(desktopev::HostEvent { kind: desktopev::ACP_ERROR, slot: slot, data: error_text[..], .. });
                desktopev::post(desktopev::HostEvent { kind: desktopev::ACP_TURN_DONE, slot: slot, key: "error", .. });
                return false;
            }
            let result = json::member(packet, "result");
            let started_turn = json::member(result, "turn");
            let id = value::text(started_turn, "id");
            if id.len > 0 {
                let saved_id = str(id);
                turn_id.clear();
                turn_id.append(saved_id[..]);
            }
            continue;
        }
        let method = value::text(packet, "method");
        let params = json::member(packet, "params");
        if method == "item/agentMessage/delta" {
            let delta = value::text(params, "delta");
            if delta.len > 0 { desktopev::post(desktopev::HostEvent { kind: desktopev::ACP_TEXT, slot: slot, data: delta, .. }); }
        } else if method == "item/reasoning/summaryTextDelta" || method == "item/reasoning/textDelta" {
            let delta = value::text(params, "delta");
            if delta.len > 0 { desktopev::post(desktopev::HostEvent { kind: desktopev::ACP_THOUGHT, slot: slot, data: delta, .. }); }
        } else if method == "turn/completed" {
            let turn = json::member(params, "turn");
            let status_name = value::text(turn, "status");
            desktopev::post(desktopev::HostEvent { kind: desktopev::ACP_TURN_DONE, slot: slot, key: if status_name == "failed" { "error" } else { "end_turn" }, .. });
            return true;
        } else if method == "item/started" || method == "item/completed" {
            let item = json::member(params, "item");
            let item_type = value::text(item, "type");
            if item_type == "commandExecution" || item_type == "fileChange" || item_type == "mcpToolCall" {
                var update = str("{\"toolCallId\":", value::quoted(value::text(item, "id"))[..], ",\"kind\":\"", if item_type == "fileChange" { "edit" } else { "execute" }, "\",\"title\":", value::quoted(item_type)[..], ",\"status\":\"", if method == "item/completed" { "completed" } else { "in_progress" }, "\",\"rawInput\":", value::encode(item)[..], "}");
                desktopev::post(desktopev::HostEvent { kind: if method == "item/completed" { desktopev::ACP_TOOL_UPDATE } else { desktopev::ACP_TOOL_ADD }, slot: slot, data: update[..], .. });
            }
        }
    }
}

thread_fn session_worker(launch: Launch) {
    var binary: u8[>..] = [];
    let token = sync::cancel_token_new();
    defer sync::cancel_token_release(token);
    if launch.binary.len > 0 {
        binary.append(launch.binary[..]);
    } else if !desktopharness::resolve_binary("codex", binary, launch.state) {
        if launch.ready_ch.id != 0 { channel::try_send(launch.ready_ch, "ERR:spawn"); }
        desktopev::post(desktopev::HostEvent { kind: desktopev::ACP_ERROR, slot: launch.slot, data: "Codex executable not found", .. });
        desktopev::post(desktopev::HostEvent { kind: desktopev::ACP_EXITED, slot: launch.slot, .. });
        return;
    }
    var argv: u8[>..] = [];
    desktopharness::append_codex_argv(binary[..], argv);
    var env_block: u8[>..] = [];
    let pref = desktopharness::settings(launch.state[..], "codex");
    desktopharness::apply_arguments(pref, argv);
    desktopacp::build_acp_env(launch.state[..], env_block, pref.search, "", if pref.access.managed { "codex" } else { "" });
    var peer = rpc::Peer { .. };
    if !pref.enabled || env_block.len == 0 || !rpc::open(peer, argv[..], launch.cwd[..], token, 3600000, false, env_block[..], true) {
        if launch.ready_ch.id != 0 { channel::try_send(launch.ready_ch, "ERR:spawn"); }
        desktopev::post(desktopev::HostEvent { kind: desktopev::ACP_ERROR, slot: launch.slot, data: "Failed to start Codex app-server", .. });
        desktopev::post(desktopev::HostEvent { kind: desktopev::ACP_EXITED, slot: launch.slot, .. });
        return;
    }
    defer rpc::close(peer);
    if !send(peer, "{\"id\":1,\"method\":\"initialize\",\"params\":{\"clientInfo\":{\"name\":\"aster\",\"version\":\"9.5.2\"},\"capabilities\":{\"experimentalApi\":true}}}") {
        desktopev::post(desktopev::HostEvent { kind: desktopev::ACP_ERROR, slot: launch.slot, data: "Codex initialize send failed", .. });
        desktopev::post(desktopev::HostEvent { kind: desktopev::ACP_EXITED, slot: launch.slot, .. });
        return;
    }
    var response: u8[>..] = [];
    if !wait_reply(peer, 1, response) || !send(peer, "{\"method\":\"initialized\",\"params\":{}}") {
        if launch.ready_ch.id != 0 { channel::try_send(launch.ready_ch, "ERR:init"); }
        desktopev::post(desktopev::HostEvent { kind: desktopev::ACP_ERROR, slot: launch.slot, data: "Codex initialize failed", .. });
        desktopev::post(desktopev::HostEvent { kind: desktopev::ACP_EXITED, slot: launch.slot, .. });
        return;
    }
    let start = if launch.fork && launch.session_id.len > 0 {
        str("{\"id\":2,\"method\":\"thread/fork\",\"params\":{\"threadId\":", value::quoted(launch.session_id[..])[..],
            ",\"excludeTurns\":true,\"cwd\":", value::quoted(launch.cwd[..])[..], "}}")
    } else if launch.session_id.len > 0 && (launch.binary.len > 0 || (pref.access.history && desktophistory::exists("codex", launch.session_id[..]))) {
        str("{\"id\":2,\"method\":\"thread/resume\",\"params\":{\"threadId\":", value::quoted(launch.session_id[..])[..],
            ",\"excludeTurns\":true,\"cwd\":", value::quoted(launch.cwd[..])[..], "}}")
    } else {
        str("{\"id\":2,\"method\":\"thread/start\",\"params\":{\"cwd\":", value::quoted(launch.cwd[..])[..], "}}")
    };
    if !send(peer, start[..]) || !wait_reply(peer, 2, response) {
        if launch.ready_ch.id != 0 { channel::try_send(launch.ready_ch, "ERR:thread"); }
        desktopev::post(desktopev::HostEvent { kind: desktopev::ACP_ERROR, slot: launch.slot, data: "Codex thread setup failed", .. });
        desktopev::post(desktopev::HostEvent { kind: desktopev::ACP_EXITED, slot: launch.slot, .. });
        return;
    }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let thread_result, parse_error = json::parse(response, nodes, decoded);
    if parse_error.len != 0 { return; }
    let thread = json::member(thread_result, "thread");
    let native = value::text(thread, "id");
    if launch.binary.len > 0 && launch.prompt.len > 0 && native != launch.session_id[..] {
        desktopev::post(desktopev::HostEvent { kind: desktopev::ACP_ERROR, slot: launch.slot, data: "Codex returned a different session", .. });
        desktopev::post(desktopev::HostEvent { kind: desktopev::ACP_EXITED, slot: launch.slot, .. });
        return;
    }
    if native.len == 0 { return; }
    let native_id = str(native);
    if launch.ready_ch.id != 0 { channel::try_send(launch.ready_ch, str("OK:", native_id[..])); }
    var request_id: i64 = 2;
    if launch.prompt.len > 0 && !run_turn(launch.slot, peer, native_id[..], launch.prompt[..], launch.cmd_ch, request_id) {
        desktopev::post(desktopev::HostEvent { kind: desktopev::ACP_EXITED, slot: launch.slot, .. });
        return;
    }
    loop {
        var cmd: u8[>..] = [];
        let got = channel::try_recv(launch.cmd_ch, cmd);
        if got < 0 { break; }
        if got == 0 { sleep_ms(10); continue; }
        var cn: json::Node[>..] = [];
        var cb: u8[>..] = [];
        let request, err = json::parse(cmd, cn, cb);
        if err.len != 0 { continue; }
        let op = value::text(request, "op");
        if op == "detach" { break; }
        if op == "send" {
            let text = value::text(request, "text");
            if text.len > 0 && !run_turn(launch.slot, peer, native_id[..], text, launch.cmd_ch, request_id) { break; }
        }
    }
    desktopev::post(desktopev::HostEvent { kind: desktopev::ACP_EXITED, slot: launch.slot, .. });
}
