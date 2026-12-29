// KOffice native SDK bridge & launcher for K Desktop Host.
// Owned exclusively by the main event loop thread (websocket.k).
// Renders PNG frames atomically into `<state>/koffice-frames/frame-<sid>.png` so
// multi-threaded HTTP workers in http.k serve them lock-free with zero contention.
namespace desktopkoffice;

import std;
import os;
import json;
import path;
import sync;
import crypto;
import aster_core.config;
import aster_core.process;
import aster_core.stdio_rpc;
import aster_core.store;
import aster_core.store_files;
import aster_core.value;

const MAX_SESSIONS = 16;

struct SessionEntry {
    active: bool = false,
    session_id: i64 = 0,
    editor_id: i64 = 0,
    width: i64 = 900,
    height: i64 = 640,
    revision: i64 = 0,
    frame_seq: i64 = 0,
    dirty: bool = false,
    kind: u8[..16] = "",
    resolved: u8[..4096] = "",
    etag: u8[..64] = "",
}

struct Bridge {
    peer_open: bool = false,
    sessions: SessionEntry[MAX_SESSIONS] = [SessionEntry { .. }; MAX_SESSIONS],
}

fn encode_or_null(node: json::Node?) -> u8[>..] {
    if node { return value::encode(node); }
    return str("null");
}

fn try_file(candidate: const u8[:], out: u8[>..]&) -> bool {
    if candidate.len == 0 { return false; }
    if stat_kind(candidate, true) == 1 {
        out.clear();
        out.append(candidate);
        return true;
    }
    return false;
}

fn try_dir(candidate: const u8[:], out: u8[>..]&) -> bool {
    if candidate.len == 0 { return false; }
    if stat_kind(candidate, true) == 2 {
        out.clear();
        out.append(candidate);
        return true;
    }
    return false;
}

fn find_tool(env_key: const u8[:], name: const u8[:], workspace: const u8[:], out: u8[>..]&) -> bool {
    out.clear();
    var direct: u8[>..] = [];
    if env_key.len > 0 && env(env_key, direct) {
        if direct[..] == "none" || direct[..] == "off" { return false; }
        if try_file(direct[..], out) { return true; }
    }
    var ko_dir: u8[>..] = [];
    if env("ASTER_KOFFICE_DIR", ko_dir) && ko_dir.len > 0 {
        if try_file(config::join_path(ko_dir, str("bin/", name)[..]), out) { return true; }
        if try_file(config::join_path(ko_dir, name), out) { return true; }
    }
    var invoked: u8[>..] = [];
    var exe: u8[>..] = [];
    arg(0, invoked);
    if invoked.len > 0 && realpath(invoked, exe) && exe.len > 0 {
        let dir = path::dir(exe);
        if try_file(config::join_path(dir, name), out) { return true; }
        if try_file(config::join_path(dir, str("koffice/bin/", name)[..]), out) { return true; }
        if try_file(config::join_path(dir, str("../koffice/bin/", name)[..]), out) { return true; }
        if try_file(config::join_path(dir, str("../Resources/koffice/bin/", name)[..]), out) { return true; }
        if try_file(config::join_path(dir, str("../../koffice/bin/", name)[..]), out) { return true; }
    }
    if workspace.len > 0 {
        if try_file(config::join_path(workspace, str("target/koffice/bin/", name)[..]), out) { return true; }
    }
    return false;
}

fn find_fonts(workspace: const u8[:], out: u8[>..]&) -> bool {
    out.clear();
    var direct: u8[>..] = [];
    if env("KOFFICE_FONTS_DIR", direct) && try_dir(direct[..], out) { return true; }
    var ko_dir: u8[>..] = [];
    if env("ASTER_KOFFICE_DIR", ko_dir) && ko_dir.len > 0 {
        if try_dir(config::join_path(ko_dir, "assets/fonts"), out) { return true; }
    }
    var invoked: u8[>..] = [];
    var exe: u8[>..] = [];
    arg(0, invoked);
    if invoked.len > 0 && realpath(invoked, exe) && exe.len > 0 {
        let dir = path::dir(exe);
        if try_dir(config::join_path(dir, "../Resources/koffice/assets/fonts"), out) { return true; }
        if try_dir(config::join_path(dir, "../koffice/assets/fonts"), out) { return true; }
        if try_dir(config::join_path(dir, "../../koffice/assets/fonts"), out) { return true; }
    }
    if workspace.len > 0 && try_dir(config::join_path(workspace, "target/koffice/assets/fonts"), out) { return true; }
    return false;
}

fn format_kind(file_path: const u8[:]) -> const u8[:] {
    var lower = str(file_path);
    to_lower(lower[..]);
    if ends_with(lower, ".docx") { return "docx"; }
    if ends_with(lower, ".xlsx") { return "xlsx"; }
    if ends_with(lower, ".pptx") { return "pptx"; }
    if ends_with(lower, ".pdf") { return "pdf"; }
    if ends_with(lower, ".md") || ends_with(lower, ".markdown") { return "md"; }
    return "";
}

fn frames_dir(state: const u8[:]) -> u8[>..] {
    let dir = config::join_path(state, "koffice-frames");
    store::private_dir(state);
    store::private_dir(dir);
    return dir;
}

fn frame_path(state: const u8[:], session_id: i64) -> u8[>..] {
    return config::join_path(config::join_path(state, "koffice-frames"), str("frame-", session_id, ".png"));
}

fn export_path(state: const u8[:], session_id: i64) -> u8[>..] {
    return config::join_path(config::join_path(state, "koffice-frames"), str("export-", session_id, ".bin"));
}

fn ensure_bridge(br: Bridge&, peer: rpc::Peer&, workspace: const u8[:]) -> bool {
    if br.peer_open { return true; }
    var bridge: u8[>..] = [];
    if !find_tool("ASTER_KOFFICE_BRIDGE", "koffice-bridge", workspace, bridge) { return false; }
    var fonts: u8[>..] = [];
    find_fonts(workspace, fonts);
    var argv: u8[>..] = [];
    argv.append(bridge[..]);
    argv.push(0);
    if fonts.len > 0 {
        argv.append(fonts[..]);
        argv.push(0);
    }
    argv.push(0);
    let dir = if workspace.len > 0 { workspace } else { "/" };
    peer.incoming.clear();
    peer.pos = 0;
    peer.total = 0;
    peer.lsp = false;
    let tok = sync::cancel_token_new();
    if !rpc::open(peer, argv[..], dir, tok, 3600000, false) {
        sync::cancel_token_release(tok);
        return false;
    }
    br.peer_open = true;
    return true;
}

fn reset_bridge(br: Bridge&, peer: rpc::Peer&) {
    if br.peer_open {
        rpc::close(peer);
        sync::cancel_token_release(peer.token);
        br.peer_open = false;
    }
    for i in MAX_SESSIONS { br.sessions[i].active = false; }
}

fn bridge_call(br: Bridge&, peer: rpc::Peer&, workspace: const u8[:], request: const u8[:], reply: u8[>..]&) -> bool {
    reply.clear();
    if !ensure_bridge(br, peer, workspace) { return false; }
    peer.deadline = clock_ns() + 30000 * 1000000;
    if !rpc::send(peer, request) || !rpc::receive(peer, reply) {
        reset_bridge(br, peer);
        return false;
    }
    return reply.len > 0;
}

fn find_slot(br: const Bridge&, session_id: i64) -> i64 {
    for i in MAX_SESSIONS {
        if br.sessions[i].active && br.sessions[i].session_id == session_id { return i; }
    }
    return -1;
}

fn alloc_slot(br: const Bridge&) -> i64 {
    for i in MAX_SESSIONS {
        if !br.sessions[i].active { return i; }
    }
    return -1;
}

fn file_sha256(file_path: const u8[:], out: u8[>..]&) -> bool {
    out.clear();
    var bytes: u8[>..] = [];
    if !store::read_bounded(file_path, 20971520, bytes) { return false; }
    crypto::sha256_hex(bytes[..], out);
    return out.len == 64;
}

fn render_slot(br: Bridge&, peer: rpc::Peer&, workspace: const u8[:], state: const u8[:], slot: i64) -> bool {
    let dir = frames_dir(state);
    let out_file = config::join_path(dir, str("frame-", br.sessions[slot].session_id, ".png"));
    let req = str("{\"op\":\"render\",\"editor\":", br.sessions[slot].editor_id,
        ",\"width\":", br.sessions[slot].width, ",\"height\":", br.sessions[slot].height,
        ",\"outPath\":", value::quoted(out_file)[..], "}");
    var reply: u8[>..] = [];
    if !bridge_call(br, peer, workspace, req[..], reply) { return false; }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let parsed, issue = json::parse(reply, nodes, decoded);
    if issue.len != 0 || !value::flag(parsed, "ok") { return false; }
    br.sessions[slot].frame_seq++;
    return true;
}

fn status_json(workspace: const u8[:], out: u8[>..]&) {
    var bridge: u8[>..] = [];
    var native: u8[>..] = [];
    var cli: u8[>..] = [];
    let has_bridge = find_tool("ASTER_KOFFICE_BRIDGE", "koffice-bridge", workspace, bridge);
    let has_native = find_tool("ASTER_KOFFICE_BIN", "koffice", workspace, native);
    let has_cli = find_tool("ASTER_KOFFICE_CLI", "koffice-cli", workspace, cli);
    format(out, "{\"available\":", has_bridge, ",\"nativeAvailable\":", has_native,
        ",\"cliAvailable\":", has_cli, ",\"formats\":[\"docx\",\"xlsx\",\"pptx\",\"pdf\",\"md\"]}");
}

fn open_session(br: Bridge&, peer: rpc::Peer&, workspace: const u8[:], state: const u8[:], resolved: const u8[:], width: i64, height: i64,
                dark: bool, english: bool, compact: bool, readonly: bool, out: u8[>..]&, err_msg: u8[>..]&) -> bool {
    let kind = format_kind(resolved);
    if kind.len == 0 { err_msg.append("Unsupported KOffice format"); return false; }
    var etag: u8[>..] = [];
    if !file_sha256(resolved, etag) { err_msg.append("Unable to read document"); return false; }
    let w = if width < 640 { 640 } else if width > 4096 { 4096 } else { width };
    let h = if height < 400 { 400 } else if height > 4096 { 4096 } else { height };
    let slot = alloc_slot(br);
    if slot < 0 { err_msg.append("Too many open KOffice sessions"); return false; }
    let req = str("{\"op\":\"open\",\"kind\":", value::quoted(kind)[..],
        ",\"filePath\":", value::quoted(resolved)[..],
        ",\"readonly\":", readonly,
        ",\"width\":", w, ",\"height\":", h,
        ",\"dark\":", dark, ",\"english\":", english, ",\"compact\":", compact, "}");
    var reply: u8[>..] = [];
    if !bridge_call(br, peer, workspace, req[..], reply) {
        err_msg.append("KOffice bridge unavailable");
        return false;
    }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let parsed, issue = json::parse(reply, nodes, decoded);
    if issue.len != 0 || !value::flag(parsed, "ok") {
        let e = if issue.len == 0 { value::text(parsed, "error") } else { "" };
        err_msg.append(if e.len > 0 { e } else { "Failed to open KOffice document" });
        return false;
    }
    let sid = value::number(parsed, "session");
    let eid = value::number(parsed, "editor");
    let rev = value::number(parsed, "revision");
    let dirty = value::flag(parsed, "dirty");
    br.sessions[slot] = SessionEntry {
        active: true, session_id: sid, editor_id: eid, width: w, height: h, revision: rev, frame_seq: 0, dirty: dirty, ..
    };
    br.sessions[slot].kind.append(kind);
    br.sessions[slot].resolved.append(resolved);
    br.sessions[slot].etag.append(etag[..]);
    let insp_j = encode_or_null(json::member(parsed, "inspect"));
    let sel_j = encode_or_null(json::member(parsed, "selection"));
    render_slot(br, peer, workspace, state, slot);
    format(out, "{\"sessionId\":", sid, ",\"editorId\":", eid, ",\"kind\":", value::quoted(kind)[..],
        ",\"revision\":", rev, ",\"frameSeq\":", br.sessions[slot].frame_seq,
        ",\"dirty\":", dirty, ",\"etag\":", value::quoted(etag)[..],
        ",\"width\":", w, ",\"height\":", h,
        ",\"inspect\":", insp_j[..], ",\"selection\":", sel_j[..], "}");
    return true;
}

fn close_session(br: Bridge&, peer: rpc::Peer&, workspace: const u8[:], state: const u8[:], session_id: i64, discard: bool) -> bool {
    let slot = find_slot(br, session_id);
    if slot < 0 { return true; }
    let eid = br.sessions[slot].editor_id;
    br.sessions[slot].active = false;
    delete_file(frame_path(state, session_id));
    delete_file(export_path(state, session_id));
    var reply: u8[>..] = [];
    let req = str("{\"op\":\"close\",\"session\":", session_id, ",\"editor\":", eid, ",\"discard\":", discard, "}");
    bridge_call(br, peer, workspace, req[..], reply);
    return true;
}

fn configure_session(br: Bridge&, peer: rpc::Peer&, workspace: const u8[:], state: const u8[:], session_id: i64, width: i64, height: i64,
                     dark: bool, english: bool, compact: bool, out: u8[>..]&, err_msg: u8[>..]&) -> bool {
    let w = if width < 640 { 640 } else if width > 4096 { 4096 } else { width };
    let h = if height < 400 { 400 } else if height > 4096 { 4096 } else { height };
    let slot = find_slot(br, session_id);
    if slot < 0 { err_msg.append("KOffice session not found"); return false; }
    let req = str("{\"op\":\"configure\",\"editor\":", br.sessions[slot].editor_id,
        ",\"width\":", w, ",\"height\":", h, ",\"dark\":", dark, ",\"english\":", english, ",\"compact\":", compact, "}");
    var reply: u8[>..] = [];
    if !bridge_call(br, peer, workspace, req[..], reply) { err_msg.append("KOffice bridge failed"); return false; }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let parsed, issue = json::parse(reply, nodes, decoded);
    if issue.len != 0 || !value::flag(parsed, "ok") {
        err_msg.append("KOffice configure failed");
        return false;
    }
    br.sessions[slot].width = w;
    br.sessions[slot].height = h;
    render_slot(br, peer, workspace, state, slot);
    format(out, "{\"width\":", w, ",\"height\":", h, ",\"frameSeq\":", br.sessions[slot].frame_seq, "}");
    return true;
}

fn execute_op(br: Bridge&, peer: rpc::Peer&, workspace: const u8[:], state: const u8[:], session_id: i64, op_name: const u8[:], expected: i64,
              payload_key: const u8[:], payload_json: const u8[:], out: u8[>..]&, err_msg: u8[>..]&) -> bool {
    let slot = find_slot(br, session_id);
    if slot < 0 { err_msg.append("KOffice session not found"); return false; }
    var req: u8[>..] = [];
    format(req, "{\"op\":", value::quoted(op_name)[..], ",\"session\":", session_id,
        ",\"editor\":", br.sessions[slot].editor_id, ",\"expected\":", expected);
    if payload_key.len > 0 && payload_json.len > 0 {
        format(req, ",", value::quoted(payload_key)[..], ":", payload_json);
    }
    req.push('}');
    var reply: u8[>..] = [];
    if !bridge_call(br, peer, workspace, req[..], reply) { err_msg.append("KOffice bridge failed"); return false; }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let parsed, issue = json::parse(reply, nodes, decoded);
    if issue.len != 0 || !value::flag(parsed, "ok") {
        let e = if issue.len == 0 { value::text(parsed, "error") } else { "" };
        err_msg.append(if e.len > 0 { e } else { "KOffice operation failed" });
        return false;
    }
    br.sessions[slot].revision = value::number(parsed, "revision");
    br.sessions[slot].dirty = value::flag(parsed, "dirty");
    let insp_j = encode_or_null(json::member(parsed, "inspect"));
    let sel_j = encode_or_null(json::member(parsed, "selection"));
    render_slot(br, peer, workspace, state, slot);
    format(out, "{\"sessionId\":", session_id, ",\"revision\":", br.sessions[slot].revision,
        ",\"frameSeq\":", br.sessions[slot].frame_seq,
        ",\"dirty\":", br.sessions[slot].dirty, ",\"etag\":", value::quoted(br.sessions[slot].etag[..])[..],
        ",\"inspect\":", insp_j[..], ",\"selection\":", sel_j[..], "}");
    return true;
}

fn pointer_op(br: Bridge&, peer: rpc::Peer&, workspace: const u8[:], state: const u8[:], session_id: i64, expected: i64, x: i64, y: i64, extend: bool,
              out: u8[>..]&, err_msg: u8[>..]&) -> bool {
    let slot = find_slot(br, session_id);
    if slot < 0 { err_msg.append("KOffice session not found"); return false; }
    let req = str("{\"op\":\"pointer\",\"editor\":", br.sessions[slot].editor_id,
        ",\"session\":", session_id, ",\"expected\":", expected,
        ",\"x\":", x, ",\"y\":", y, ",\"extend\":", extend, "}");
    var reply: u8[>..] = [];
    if !bridge_call(br, peer, workspace, req[..], reply) { err_msg.append("KOffice bridge failed"); return false; }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let parsed, issue = json::parse(reply, nodes, decoded);
    if issue.len != 0 || !value::flag(parsed, "ok") {
        let e = if issue.len == 0 { value::text(parsed, "error") } else { "" };
        err_msg.append(if e.len > 0 { e } else { "KOffice pointer failed" });
        return false;
    }
    let sel_j = encode_or_null(json::member(parsed, "selection"));
    render_slot(br, peer, workspace, state, slot);
    format(out, "{\"selection\":", sel_j[..], ",\"frameSeq\":", br.sessions[slot].frame_seq, "}");
    return true;
}

fn query_op(br: Bridge&, peer: rpc::Peer&, workspace: const u8[:], session_id: i64, term: const u8[:], out: u8[>..]&, err_msg: u8[>..]&) -> bool {
    let slot = find_slot(br, session_id);
    if slot < 0 { err_msg.append("KOffice session not found"); return false; }
    let req = str("{\"op\":\"query\",\"session\":", session_id, ",\"term\":", value::quoted(term)[..], "}");
    var reply: u8[>..] = [];
    if !bridge_call(br, peer, workspace, req[..], reply) { err_msg.append("KOffice bridge failed"); return false; }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let parsed, issue = json::parse(reply, nodes, decoded);
    if issue.len != 0 || !value::flag(parsed, "ok") { err_msg.append("KOffice query failed"); return false; }
    let res = json::member(parsed, "result");
    let res_j: u8[>..] = if res { value::encode(res) } else { str("{\"total\":0,\"matches\":[]}") };
    out.append(res_j[..]);
    return true;
}

fn propose_op(br: Bridge&, peer: rpc::Peer&, workspace: const u8[:], session_id: i64, expected: i64, actor: const u8[:],
              commands_json: const u8[:], ttl_ms: i64, out: u8[>..]&, err_msg: u8[>..]&) -> bool {
    let slot = find_slot(br, session_id);
    if slot < 0 { err_msg.append("KOffice session not found"); return false; }
    let req = str("{\"op\":\"propose\",\"session\":", session_id, ",\"expected\":", expected,
        ",\"actor\":", value::quoted(if actor.len > 0 { actor } else { "aster-ai" })[..],
        ",\"ttlMs\":", if ttl_ms > 0 { ttl_ms } else { 300000 },
        ",\"commands\":", commands_json, "}");
    var reply: u8[>..] = [];
    if !bridge_call(br, peer, workspace, req[..], reply) { err_msg.append("KOffice bridge failed"); return false; }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let parsed, issue = json::parse(reply, nodes, decoded);
    if issue.len != 0 || !value::flag(parsed, "ok") {
        let e = if issue.len == 0 { value::text(parsed, "error") } else { "" };
        err_msg.append(if e.len > 0 { e } else { "KOffice proposal failed" });
        return false;
    }
    let pid = value::number(parsed, "proposal");
    let prev_j = encode_or_null(json::member(parsed, "preview"));
    format(out, "{\"proposal\":", pid, ",\"preview\":", prev_j[..], "}");
    return true;
}

fn decide_op(br: Bridge&, peer: rpc::Peer&, workspace: const u8[:], state: const u8[:], session_id: i64, proposal: i64, approve: bool,
             out: u8[>..]&, err_msg: u8[>..]&) -> bool {
    let slot = find_slot(br, session_id);
    if slot < 0 { err_msg.append("KOffice session not found"); return false; }
    let req = str("{\"op\":\"decide\",\"session\":", session_id,
        ",\"editor\":", br.sessions[slot].editor_id, ",\"proposal\":", proposal, ",\"approve\":", approve, "}");
    var reply: u8[>..] = [];
    if !bridge_call(br, peer, workspace, req[..], reply) { err_msg.append("KOffice bridge failed"); return false; }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let parsed, issue = json::parse(reply, nodes, decoded);
    if issue.len != 0 || !value::flag(parsed, "ok") {
        let e = if issue.len == 0 { value::text(parsed, "error") } else { "" };
        err_msg.append(if e.len > 0 { e } else { "KOffice decision failed" });
        return false;
    }
    br.sessions[slot].revision = value::number(parsed, "revision");
    br.sessions[slot].dirty = value::flag(parsed, "dirty");
    let insp_j = encode_or_null(json::member(parsed, "inspect"));
    let sel_j = encode_or_null(json::member(parsed, "selection"));
    render_slot(br, peer, workspace, state, slot);
    format(out, "{\"sessionId\":", session_id, ",\"approved\":", approve,
        ",\"revision\":", br.sessions[slot].revision, ",\"frameSeq\":", br.sessions[slot].frame_seq,
        ",\"dirty\":", br.sessions[slot].dirty, ",\"inspect\":", insp_j[..], ",\"selection\":", sel_j[..], "}");
    return true;
}

fn save_session(br: Bridge&, peer: rpc::Peer&, workspace: const u8[:], state: const u8[:], session_id: i64, expected: i64,
                out: u8[>..]&, err_msg: u8[>..]&) -> bool {
    let slot = find_slot(br, session_id);
    if slot < 0 { err_msg.append("KOffice session not found"); return false; }
    let target = str(br.sessions[slot].resolved[..]);
    var current_etag: u8[>..] = [];
    if !file_sha256(target[..], current_etag) { err_msg.append("Target file unreadable"); return false; }
    if current_etag[..] != br.sessions[slot].etag[..] {
        format(out, "{\"saved\":false,\"conflict\":true,\"etag\":", value::quoted(current_etag)[..],
            ",\"revision\":", br.sessions[slot].revision, ",\"dirty\":", br.sessions[slot].dirty, "}");
        return true;
    }
    let dir = frames_dir(state);
    let tmp_out = config::join_path(dir, str("save-", session_id, "-", expected, ".bin"));
    let req = str("{\"op\":\"export\",\"session\":", session_id, ",\"expected\":", expected,
        ",\"outPath\":", value::quoted(tmp_out)[..], "}");
    var reply: u8[>..] = [];
    if !bridge_call(br, peer, workspace, req[..], reply) { err_msg.append("KOffice export failed"); return false; }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let parsed, issue = json::parse(reply, nodes, decoded);
    if issue.len != 0 || !value::flag(parsed, "ok") {
        delete_file(tmp_out);
        err_msg.append("KOffice export rejected");
        return false;
    }
    var exported: u8[>..] = [];
    let read_ok = store::read_bounded(tmp_out, 20971520, exported);
    delete_file(tmp_out);
    if !read_ok || exported.len == 0 { err_msg.append("Exported document empty"); return false; }
    if !write_file_atomic(target[..], exported[..]) || !sync_file(target[..]) {
        err_msg.append("Failed to persist document");
        return false;
    }
    var next_etag: u8[>..] = [];
    crypto::sha256_hex(exported[..], next_etag);
    br.sessions[slot].etag.clear();
    br.sessions[slot].etag.append(next_etag[..]);
    let ack_req = str("{\"op\":\"ackSave\",\"session\":", session_id,
        ",\"editor\":", br.sessions[slot].editor_id, ",\"expected\":", expected, "}");
    var ack_reply: u8[>..] = [];
    if bridge_call(br, peer, workspace, ack_req[..], ack_reply) {
        var an: json::Node[>..] = [];
        var ad: u8[>..] = [];
        let ap, ai = json::parse(ack_reply, an, ad);
        if ai.len == 0 && value::flag(ap, "ok") {
            br.sessions[slot].revision = value::number(ap, "revision");
            br.sessions[slot].dirty = value::flag(ap, "dirty");
        }
    }
    render_slot(br, peer, workspace, state, slot);
    format(out, "{\"saved\":true,\"conflict\":false,\"etag\":", value::quoted(next_etag)[..],
        ",\"revision\":", br.sessions[slot].revision, ",\"frameSeq\":", br.sessions[slot].frame_seq,
        ",\"dirty\":", br.sessions[slot].dirty, "}");
    return true;
}

fn prepare_export(br: Bridge&, peer: rpc::Peer&, workspace: const u8[:], state: const u8[:], session_id: i64, out: u8[>..]&, err_msg: u8[>..]&) -> bool {
    let slot = find_slot(br, session_id);
    if slot < 0 { err_msg.append("KOffice session not found"); return false; }
    let dir = frames_dir(state);
    let tmp_out = config::join_path(dir, str("export-", session_id, ".bin"));
    let req = str("{\"op\":\"export\",\"session\":", session_id,
        ",\"expected\":", br.sessions[slot].revision,
        ",\"outPath\":", value::quoted(tmp_out)[..], "}");
    var reply: u8[>..] = [];
    if !bridge_call(br, peer, workspace, req[..], reply) { err_msg.append("KOffice export failed"); return false; }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let parsed, issue = json::parse(reply, nodes, decoded);
    if issue.len != 0 || !value::flag(parsed, "ok") { err_msg.append("KOffice export rejected"); return false; }
    format(out, "{\"sessionId\":", session_id, ",\"kind\":", value::quoted(br.sessions[slot].kind[..])[..],
        ",\"bytes\":", value::number(parsed, "bytes"), "}");
    return true;
}

fn open_native(workspace: const u8[:], resolved: const u8[:], err_msg: u8[>..]&) -> bool {
    var bin: u8[>..] = [];
    if !find_tool("ASTER_KOFFICE_BIN", "koffice", workspace, bin) {
        err_msg.append("KOffice desktop binary not found");
        return false;
    }
    if stat_kind(resolved, false) != 1 {
        err_msg.append("Document file not found");
        return false;
    }
    var argv: u8[>..] = [];
    argv.append("/bin/sh"); argv.push(0);
    argv.append("-c"); argv.push(0);
    argv.append("nohup \"$1\" --open \"$2\" --gui >/dev/null 2>&1 &"); argv.push(0);
    argv.append("sh"); argv.push(0);
    argv.append(bin[..]); argv.push(0);
    argv.append(resolved); argv.push(0);
    argv.push(0);
    var out: u8[>..] = [];
    var err: u8[>..] = [];
    let tok = sync::cancel_token_new();
    defer sync::cancel_token_release(tok);
    let code = process::run(argv[..], path::dir(resolved), " ", 5000, 4096, tok, out, err);
    if code != 0 {
        err_msg.append("Failed to launch KOffice native window");
        return false;
    }
    return true;
}
