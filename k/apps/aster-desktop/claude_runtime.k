// Minimal Claude Code stream-json bridge used by the K Desktop Host.
namespace desktopclaude;

import std;
import os;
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
    resume: bool = false,
    fork_from: u8[] = "",
    cmd_ch: channel::ByteChannel,
    ready_ch: channel::ByteChannel,
}

fn send(peer: rpc::Peer&, payload: const u8[:]) -> bool { return rpc::send(peer, payload); }

fn receive(peer: rpc::Peer&, out: u8[>..]&) -> i64 {
    out.clear();
    let status = desktopacp::recv_line_poll(peer, out);
    return status;
}

fn text_from_content(content: json::Node?, out: u8[>..]&) {
    if !content { return; }
    if value::text(content, "type") == "text" {
        out.append(value::text(content, "text"));
    }
}

fn emit_content(slot: i64, content: json::Node?) {
    var text: u8[>..] = [];
    guard content else { return; }
    let actual .= content;
    if value::is_array(actual) {
        json::each(actual) { part => text_from_content(part, text); }
    } else { text_from_content(actual, text); }
    if text.len > 0 {
        desktopev::post(desktopev::HostEvent { kind: desktopev::ACP_TEXT, slot: slot, data: text[..], .. });
    }
}

fn run_turn(slot: i64, peer: rpc::Peer&, session_id: const u8[:], prompt: const u8[:], cmd_ch: channel::ByteChannel) -> bool {
    let user = str("{\"type\":\"user\",\"uuid\":", value::quoted(session_id)[..],
        ",\"session_id\":", value::quoted(session_id)[..], ",\"parent_tool_use_id\":null,\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":",
        value::quoted(prompt)[..], "}]}}");
    if !send(peer, user[..]) { return false; }
    var fallback_text: u8[>..] = [];
    var streamed_text = false;
    var idle: i64 = 0;
    loop {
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
                if op == "interrupt" { send(peer, "{\"type\":\"control_request\",\"request_id\":\"interrupt\",\"request\":{\"subtype\":\"interrupt\"}}"); }
                if op == "send" {
                    let next = value::text(request, "text");
                    if next.len > 0 { send(peer, str("{\"type\":\"user\",\"uuid\":", value::quoted(session_id)[..], ",\"session_id\":", value::quoted(session_id)[..], ",\"parent_tool_use_id\":null,\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":", value::quoted(next)[..], "}]}}")); }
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
        let typ = value::text(packet, "type");
        if typ == "stream_event" {
            let event = json::member(packet, "event");
            let delta = json::member(event, "delta");
            let dt = value::text(delta, "text");
            if dt.len > 0 {
                streamed_text = true;
                desktopev::post(desktopev::HostEvent { kind: desktopev::ACP_TEXT, slot: slot, data: dt, .. });
            }
        } else if typ == "assistant" {
            if !streamed_text { emit_content(slot, json::member(json::member(packet, "message"), "content")); }
        } else if typ == "result" {
            let failed = value::flag(packet, "is_error") || value::text(packet, "subtype") == "error";
            desktopev::post(desktopev::HostEvent { kind: desktopev::ACP_TURN_DONE, slot: slot, key: if failed { "error" } else { "end_turn" }, data: value::text(packet, "result"), .. });
            return true;
        }
        if fallback_text.len > 1048576 { fallback_text.clear(); }
    }
}

thread_fn session_worker(launch: Launch) {
    var binary: u8[>..] = [];
    let token = sync::cancel_token_new();
    defer sync::cancel_token_release(token);
    if !desktopharness::resolve_binary("claude", binary, launch.state) {
        if launch.ready_ch.id != 0 { channel::try_send(launch.ready_ch, "ERR:spawn"); }
        desktopev::post(desktopev::HostEvent { kind: desktopev::ACP_ERROR, slot: launch.slot, data: "Claude Code executable not found", .. });
        desktopev::post(desktopev::HostEvent { kind: desktopev::ACP_EXITED, slot: launch.slot, .. });
        return;
    }
    var argv: u8[>..] = [];
    let resume = launch.resume || (launch.fork_from.len == 0 && desktopharness::settings(launch.state[..], "claude").access.history && desktophistory::exists("claude", launch.session_id[..]));
    desktopharness::append_claude_argv(binary[..], launch.session_id[..], launch.model[..], launch.mode[..], argv, resume, launch.fork_from[..]);
    var env_block: u8[>..] = [];
    let pref = desktopharness::settings(launch.state[..], "claude");
    desktopharness::apply_arguments(pref, argv);
    desktopacp::build_acp_env(launch.state[..], env_block, pref.search, "", if pref.access.managed { "claude" } else { "" });
    var peer = rpc::Peer { .. };
    if !pref.enabled || env_block.len == 0 || !rpc::open(peer, argv[..], launch.cwd[..], token, 3600000, false, env_block[..]) {
        if launch.ready_ch.id != 0 { channel::try_send(launch.ready_ch, "ERR:spawn"); }
        desktopev::post(desktopev::HostEvent { kind: desktopev::ACP_ERROR, slot: launch.slot, data: "Failed to start Claude Code", .. });
        desktopev::post(desktopev::HostEvent { kind: desktopev::ACP_EXITED, slot: launch.slot, .. });
        return;
    }
    defer rpc::close(peer);
    if !send(peer, "{\"type\":\"control_request\",\"request_id\":\"initialize\",\"request\":{\"subtype\":\"initialize\"}}") {
        desktopev::post(desktopev::HostEvent { kind: desktopev::ACP_ERROR, slot: launch.slot, data: "Claude Code initialize send failed", .. });
        desktopev::post(desktopev::HostEvent { kind: desktopev::ACP_EXITED, slot: launch.slot, .. });
        return;
    }
    var initialized = false;
    for _ in 0..8192 {
        var line: u8[>..] = [];
        let status = receive(peer, line);
        if status < 0 { break; }
        if status == 0 { sleep_ms(1); continue; }
        var nodes: json::Node[>..] = [];
        var decoded: u8[>..] = [];
        let packet, issue = json::parse(line, nodes, decoded);
        if issue.len == 0 && value::text(packet, "type") == "control_response" { initialized = true; break; }
    }
    if !initialized {
        if launch.ready_ch.id != 0 { channel::try_send(launch.ready_ch, "ERR:init"); }
        desktopev::post(desktopev::HostEvent { kind: desktopev::ACP_ERROR, slot: launch.slot, data: "Claude Code initialize failed", .. });
        desktopev::post(desktopev::HostEvent { kind: desktopev::ACP_EXITED, slot: launch.slot, .. });
        return;
    }
    if launch.ready_ch.id != 0 { channel::try_send(launch.ready_ch, str("OK:", launch.session_id[..])); }
    if launch.prompt.len > 0 && !run_turn(launch.slot, peer, launch.session_id[..], launch.prompt[..], launch.cmd_ch) {
        desktopev::post(desktopev::HostEvent { kind: desktopev::ACP_EXITED, slot: launch.slot, .. });
        return;
    }
    loop {
        var cmd: u8[>..] = [];
        let got = channel::try_recv(launch.cmd_ch, cmd);
        if got < 0 { break; }
        if got == 0 { sleep_ms(10); continue; }
        var nodes: json::Node[>..] = [];
        var decoded: u8[>..] = [];
        let request, err = json::parse(cmd, nodes, decoded);
        if err.len != 0 { continue; }
        let op = value::text(request, "op");
        if op == "detach" { break; }
        if op == "send" {
            let text = value::text(request, "text");
            if text.len > 0 && !run_turn(launch.slot, peer, launch.session_id[..], text, launch.cmd_ch) { break; }
        }
    }
    desktopev::post(desktopev::HostEvent { kind: desktopev::ACP_EXITED, slot: launch.slot, .. });
}
