// Small Codex app-server bridge for the K Desktop Host.
namespace desktopcodex;

import std;
import json;
import sync;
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
    model: u8[],
    mode: u8[],
    prompt: u8[],
    fork: bool = false,
    cmd_ch: channel::ByteChannel,
    ready_ch: channel::ByteChannel,
}

fn send(peer: rpc::Peer&, payload: const u8[:]) -> bool { return rpc::send(peer, payload); }

fn receive(peer: rpc::Peer&, out: u8[>..]&) -> i64 {
    out.clear();
    return desktopacp::recv_line_poll(peer, out);
}

fn wait_reply(peer: rpc::Peer&, expected: i64, out: u8[>..]&) -> bool {
    out.clear();
    for _ in 0..8192 {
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
    if !desktopharness::resolve_binary("codex", binary) {
        if launch.ready_ch.id != 0 { channel::try_send(launch.ready_ch, "ERR:spawn"); }
        desktopev::post(desktopev::HostEvent { kind: desktopev::ACP_ERROR, slot: launch.slot, data: "Codex executable not found", .. });
        desktopev::post(desktopev::HostEvent { kind: desktopev::ACP_EXITED, slot: launch.slot, .. });
        return;
    }
    var argv: u8[>..] = [];
    desktopharness::append_codex_argv(binary[..], argv);
    var env_block: u8[>..] = [];
    desktopacp::build_acp_env(launch.state[..], env_block);
    var peer = rpc::Peer { .. };
    if !rpc::open(peer, argv[..], launch.cwd[..], token, 3600000, false, env_block[..]) {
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
    } else if launch.session_id.len > 0 && desktophistory::exists("codex", launch.session_id[..]) {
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
