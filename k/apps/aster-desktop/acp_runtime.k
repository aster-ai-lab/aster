// Live persistent K ACP session worker for K Desktop Host.
// Drives the bundled K `aster-acp` binary over stdio JSON-RPC, streaming every
// thought/text delta, tool call, permission prompt, and cancellation in real time.
namespace desktopacp;

import std;
import os;
import json;
import sync;
import channel;
import path;
import aster_core.config;
import aster_core.config_paths;
import aster_core.process;
import aster_core.stdio_rpc;
import aster_core.store;
import aster_core.store_files;
import aster_core.value;
import .events;
import .harnesses;
import .connections;
import .computer;

struct Launch {
    slot: i64,
    agent_id: u8[] = "aster",
    cwd: u8[],
    state: u8[],
    session_id: u8[],
    new_session: bool,
    model: u8[],
    mode: u8[],
    prompt: u8[],
    directories: u8[] = "",
    servers: u8[] = "",
    resume_interrupted: bool = false,
    product: u8[],
    cmd_ch: channel::ByteChannel,
    ready_ch: channel::ByteChannel,
}

fn find_acp_binary(out: u8[>..]&) -> bool {
    out.clear();
    if env("ASTER_ACP_BIN", out) {
        if out[..] == "none" || out[..] == "off" { out.clear(); return false; }
        if stat_kind(out, true) == 1 { return true; }
    }
    out.clear();
    if env("ASTER_ACP_AGENT_BIN", out) {
        if out[..] == "none" || out[..] == "off" { out.clear(); return false; }
        if stat_kind(out, true) == 1 { return true; }
    }
    out.clear();
    if env("TOWORK_ACP", out) && stat_kind(out, true) == 1 { return true; }
    out.clear();
    if env("ASTER_LOCAL_ACP", out) && stat_kind(out, true) == 1 { return true; }
    out.clear();
    // Check sibling directory of current executable (bundled .app / local-k)
    var invoked: u8[>..] = [];
    var exe: u8[>..] = [];
    arg(0, invoked);
    if invoked.len > 0 && realpath(invoked, exe) && exe.len > 0 {
        let dir = path::dir(exe);
        let sib = config::join_path(dir, "aster-acp");
        if stat_kind(sib, true) == 1 { out.append(sib[..]); return true; }
        let sib_exe = config::join_path(dir, "aster-acp.exe");
        if stat_kind(sib_exe, true) == 1 { out.append(sib_exe[..]); return true; }
    }
    var home: u8[>..] = [];
    if env("ASTER_HOME", home) {
        let candidate = config::join_path(home, "../../bin/aster-acp");
        if stat_kind(candidate, true) == 1 { out.append(candidate[..]); return true; }
        let candidate2 = config::join_path(home, "../bin/aster-acp");
        if stat_kind(candidate2, true) == 1 { out.append(candidate2[..]); return true; }
    }
    // Search PATH for aster-acp
    var path_env: u8[>..] = [];
    if env("PATH", path_env) {
        for entry in split(path_env, ':') {
            if entry.len == 0 { continue; }
            let candidate = config::join_path(entry, "aster-acp");
            if stat_kind(candidate, true) == 1 { out.append(candidate[..]); return true; }
        }
    }
    return false;
}

fn strict_isolation(state: const u8[:]) -> bool {
    if config::env_flag("ASTER_STRICT_ISOLATION") { return true; }
    var raw: u8[>..] = [];
    if state.len == 0 || !store::read_bounded(config::join_path(state, "desktop-settings.jsonl"), 1048576, raw) { return false; }
    var enabled = false;
    for line in split(raw, '\n') {
        if line.len == 0 { continue; }
        var nodes: json::Node[>..] = [];
        var decoded: u8[>..] = [];
        let request, issue = json::parse(line, nodes, decoded);
        if issue.len != 0 { continue; }
        let patch = json::member(json::member(request, "params"), "patch");
        if !patch || !json::member(patch, "strictIsolation") { continue; }
        let value, valid = json::as_bool(json::member(patch, "strictIsolation"));
        if valid { enabled = value; }
    }
    return enabled;
}

fn storage_config(state: const u8[:], quick: u8[>..]&) {
    var raw: u8[>..] = [];
    if !store::read_bounded(config::join_path(state, "desktop-storage.json"), 65536, raw) { return; }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let record, issue = json::parse(raw, nodes, decoded);
    if issue.len != 0 { return; }
    let configured_quick = value::text(record, "quickChats");
    if configured_quick.len > 0 { quick.append(configured_quick); }
}

fn quick_chat_root(state: const u8[:], out: u8[>..]&) {
    var quick: u8[>..] = [];
    storage_config(state, quick);
    out.clear();
    if quick.len > 0 { out.append(quick[..]); } else { out.append(state); }
}

fn build_acp_env(state: const u8[:], env_out: u8[>..]&, search: const u8[:] = "", storage: const u8[:] = "", private_client: const u8[:] = "") {
    env_out.clear();
    if private_client.len > 0 {
        let root = config::join_path(state, str("isolated-", private_client)[..]);
        if !store::private_dir(root) { return; }
        var dirs: u8[>..] = [];
        if search.len > 0 { dirs.append(search); } else { desktopharness::augmented_path(dirs); }
        format(env_out, "HOME=", root[..], "\0USERPROFILE=", root[..], "\0PATH=", dirs[..], "\0");
        if private_client == "codex" { format(env_out, "CODEX_HOME=", root[..], "\0"); }
        return;
    }
    let isolated = strict_isolation(state);
    let home = if storage.len > 0 { storage } else { state };
    if home.len > 0 && !contains(home, 0) {
        format(env_out, "ASTER_HOME=", home, "\0");
    }
    var explicit_cfg: u8[>..] = [];
    if env("ASTER_CONFIG", explicit_cfg) && explicit_cfg.len > 0 && !contains(explicit_cfg[..], 0) {
        format(env_out, "ASTER_CONFIG=", explicit_cfg[..], "\0");
    } else {
        let orig_home = store::product_home();
        if orig_home.len > 0 {
            let orig_cfg = config::join_path(orig_home, "config.acl");
            if stat_kind(orig_cfg, true) == 1 && !contains(orig_cfg[..], 0) {
                format(env_out, "ASTER_CONFIG=", orig_cfg[..], "\0");
            }
        }
    }
    var selections: desktopharness::Preference[>..] = [];
    desktopharness::read_preferences(state, selections);
    let pref = desktopharness::preference(selections, "aster");
    let codex = desktopharness::preference(selections, "codex").access;
    let cursor = desktopharness::preference(selections, "cursor").access;
    let grok = desktopharness::preference(selections, "grok").access;
    let quark = desktopharness::preference(selections, "quark").access;
    let no_codex = codex.managed && !codex.credentials;
    let no_cursor = cursor.managed && !cursor.credentials;
    let no_grok = grok.managed && !grok.credentials;
    let no_quark = quark.managed && !quark.credentials;
    if no_codex { env_out.append("ASTER_DISABLE_CODEX_ACCOUNT=1\0"); }
    if no_cursor { env_out.append("ASTER_DISABLE_CURSOR_ACCOUNT=1\0"); }
    if no_grok { env_out.append("ASTER_DISABLE_GROK_ACCOUNT=1\0"); }
    if no_quark { env_out.append("ASTER_DISABLE_QUARK_ACCOUNT=1\0"); }
    if storage.len > 0 && !isolated && !pref.deny {
        if !no_codex && pref.version.len > 0 { format(env_out, "ASTER_CODEX_MODEL_VERSION=", pref.version[..], "\0"); }
        for key in ["ASTER_CURSOR_HOME", "ASTER_CURSOR_TOKEN_FILE", "ASTER_CURSOR_MODELS_FILE",
                    "ASTER_CURSOR_CLIENT_VERSION", "CURSOR_API_ENDPOINT", "ASTER_GROK_HOME"] {
            if (key == "ASTER_GROK_HOME" && no_grok) || (key != "ASTER_GROK_HOME" && no_cursor) { continue; }
            var val: u8[>..] = [];
            if env(key, val) && !contains(val, 0) { format(env_out, key, "=", val[..], "\0"); }
        }
    }
    for key in [
        "TOWORK_HOME", "TOWORK_ACL", "ASTER_STATE_HOME",
        "ASTER_DEFAULT_MODEL", "ASTER_MODEL", "ASTER_BASE_URL",
        "ASTER_PERMISSION_ASK_TIMEOUT_SECS", "ASTER_TRUST_WORKSPACE",
        "ASTER_NO_EMBEDDING", "ASTER_LOG_FILE", "ASTER_LOG_DIR",
        "ASTER_API_KEY", "TOWORK_API_KEY", "OPENAI_API_KEY", "ANTHROPIC_API_KEY",
        "GEMINI_API_KEY", "XAI_API_KEY", "DEEPSEEK_API_KEY", "KIMI_API_KEY",
        "MOONSHOT_API_KEY", "OPENROUTER_API_KEY", "MINIMAX_API_KEY", "ZHIPU_API_KEY",
        "GROQ_API_KEY", "TOGETHER_API_KEY", "AZURE_OPENAI_API_KEY",
        "ASTER_DISABLE_GROK_ACCOUNT", "ASTER_DISABLE_CURSOR_ACCOUNT",
        "ASTER_DISABLE_CODEX_ACCOUNT", "ASTER_DISABLE_QUARK_ACCOUNT",
        "ASTERX_HOME", "CODEX_HOME", "ASTER_CODEX_MODEL_VERSION", "HOME", "USERPROFILE", "TMPDIR", "LANG", "TERM",
        "SSL_CERT_FILE", "NODE_EXTRA_CA_CERTS",
        "HTTP_PROXY", "HTTPS_PROXY", "NO_PROXY", "http_proxy", "https_proxy", "no_proxy"
    ] {
        if isolated && config::strict_isolation_env_key(key) { continue; }
        if no_codex && (key == "ASTER_DISABLE_CODEX_ACCOUNT" || key == "CODEX_HOME" || key == "ASTERX_HOME" || key == "ASTER_CODEX_MODEL_VERSION") { continue; }
        if (no_cursor && key == "ASTER_DISABLE_CURSOR_ACCOUNT") || (no_grok && key == "ASTER_DISABLE_GROK_ACCOUNT") ||
           (no_quark && key == "ASTER_DISABLE_QUARK_ACCOUNT") { continue; }
        if key == "ASTER_CODEX_MODEL_VERSION" && (pref.version.len > 0 || storage.len == 0 || isolated || pref.deny) { continue; }
        var val: u8[>..] = [];
        if env(key, val) && !contains(val[..], 0) {
            format(env_out, key, "=", val[..], "\0");
        }
    }
    if isolated {
        if state.len > 0 && !contains(state, 0) {
            format(env_out, "HOME=", state, "\0USERPROFILE=", state, "\0");
        }
        format(env_out, "ASTER_STRICT_ISOLATION=1\0");
    }
    env_out.append("ASTER_SUMMARIZE_REFUSAL=1\0");
    var path_value: u8[>..] = [];
    if search.len > 0 { path_value.append(search); }
    else { desktopharness::augmented_path(path_value); }
    if path_value.len > 0 { format(env_out, "PATH=", path_value[..], "\0"); }
}

fn post_raw(slot: i64, direction: const u8[:], line: const u8[:]) {
    desktopev::post(desktopev::HostEvent {
        kind: desktopev::ACP_RAW,
        slot: slot,
        key: direction,
        data: line,
        ..
    });
}

fn send_acp(slot: i64, peer: rpc::Peer&, message: const u8[:]) -> bool {
    post_raw(slot, "sent", message);
    return rpc::send(peer, message);
}

fn recv_line_poll(peer: rpc::Peer&, out: u8[>..]&) -> i64 {
    // Returns 1 if a non-empty line was received, 0 if no full line yet, -1 on EOF/error.
    out.clear();
    let prefix = peer.pos;
    let end = find(peer.incoming[prefix..], "\n");
    if end >= 0 {
        out.append(trim(peer.incoming[prefix..prefix + end]));
        peer.pos = prefix + end + 1;
        if peer.incoming.len == peer.pos { peer.incoming.clear(); peer.pos = 0; }
        return if out.len > 0 { 1 } else { 0 };
    }
    if peer.incoming.len == peer.pos { peer.incoming.clear(); peer.pos = 0; }
    let n = duplex::pull(peer.io, peer.incoming, 5);
    if n < 0 { return -1; }
    peer.total += n;
    if peer.incoming.len - peer.pos > 16777216 { return -1; }
    let end2 = find(peer.incoming[peer.pos..], "\n");
    if end2 >= 0 {
        out.append(trim(peer.incoming[peer.pos..peer.pos + end2]));
        peer.pos = peer.pos + end2 + 1;
        if peer.incoming.len == peer.pos { peer.incoming.clear(); peer.pos = 0; }
        return if out.len > 0 { 1 } else { 0 };
    }
    return 0;
}

fn wait_reply_id(slot: i64, peer: rpc::Peer&, expected_id: i64, response: u8[>..]&) -> bool {
    response.clear();
    for _ in 0..8192 {
        var line: u8[>..] = [];
        let status = recv_line_poll(peer, line);
        if status < 0 { return false; }
        if status == 0 { continue; }
        post_raw(slot, "received", line);
        var nodes: json::Node[>..] = [];
        var decoded: u8[>..] = [];
        let packet, issue = json::parse(line, nodes, decoded);
        if issue.len != 0 { continue; }
        let method = value::text(packet, "method");
        if method.len > 0 {
            if method == "session/update" {
                let update = json::member(json::member(packet, "params"), "update");
                if value::text(update, "sessionUpdate") == "available_commands_update" {
                    let cmds = json::member(update, "availableCommands");
                    if cmds {
                        desktopev::post(desktopev::HostEvent {
                            kind: desktopev::ACP_COMMANDS,
                            slot: slot,
                            data: value::encode(cmds)[..],
                            ..
                        });
                    }
                }
            }
            continue;
        }
        if value::number(packet, "id", -1) == expected_id {
            let err_node = json::member(packet, "error");
            if err_node {
                let msg = value::text(err_node, "message");
                if msg.len > 0 { response.append(msg); }
                let detail = json::member(err_node, "data");
                let stage = value::text(detail, "stage");
                let code = value::text(detail, "reason_code");
                if stage.len > 0 && code.len > 0 {
                    format(response, " (", value::text(detail, "server"), ", ", stage, ", ", code, "). Check the executable, dependency PATH and permissions, then retry.");
                }
                return false;
            }
            let result = json::member(packet, "result");
            if result { response.append(value::encode(result)[..]); }
            return true;
        }
    }
    return false;
}

fn first_allow_option(params: json::Node?, out: u8[>..]&) -> bool {
    out.clear();
    let options = json::member(params, "options");
    if !options || !value::is_array(options) { return false; }
    var fallback: u8[>..] = [];
    json::each(options) { opt =>
        let oid = value::text(opt, "optionId");
        let kind = value::text(opt, "kind");
        if fallback.len == 0 && oid.len > 0 { fallback.append(oid); }
        if out.len == 0 && (kind == "allow_once" || kind == "allow_always") && oid.len > 0 {
            out.append(oid);
        }
    }
    if out.len == 0 && fallback.len > 0 { out.append(fallback[..]); }
    return out.len > 0;
}

fn handle_acp_update(slot: i64, update: json::Node?) {
    if !update { return; }
    let kind = value::text(update, "sessionUpdate");
    if kind == "agent_message_chunk" {
        let content = json::member(update, "content");
        let text = value::text(content, "text");
        if text.len > 0 {
            desktopev::post(desktopev::HostEvent {
                kind: desktopev::ACP_TEXT,
                slot: slot,
                data: text,
                ..
            });
        }
        return;
    }
    if kind == "agent_thought_chunk" {
        let content = json::member(update, "content");
        let text = value::text(content, "text");
        if text.len > 0 {
            desktopev::post(desktopev::HostEvent {
                kind: desktopev::ACP_THOUGHT,
                slot: slot,
                data: text,
                ..
            });
        }
        return;
    }
    if kind == "tool_call" {
        desktopev::post(desktopev::HostEvent {
            kind: desktopev::ACP_TOOL_ADD,
            slot: slot,
            data: value::encode(update)[..],
            ..
        });
        return;
    }
    if kind == "tool_call_update" {
        desktopev::post(desktopev::HostEvent {
            kind: desktopev::ACP_TOOL_UPDATE,
            slot: slot,
            data: value::encode(update)[..],
            ..
        });
        return;
    }
    if kind == "available_commands_update" {
        let cmds = json::member(update, "availableCommands");
        if cmds {
            desktopev::post(desktopev::HostEvent {
                kind: desktopev::ACP_COMMANDS,
                slot: slot,
                data: value::encode(cmds)[..],
                ..
            });
        }
        return;
    }
    if kind == "plan" {
        desktopev::post(desktopev::HostEvent {
            kind: desktopev::ACP_PLAN,
            slot: slot,
            data: value::encode(update)[..],
            ..
        });
        return;
    }
    if kind == "usage_update" || kind == "model_info" {
        desktopev::post(desktopev::HostEvent {
            kind: desktopev::ACP_USAGE,
            slot: slot,
            data: value::encode(update)[..],
            ..
        });
        return;
    }
}

fn run_prompt_turn(slot: i64, peer: rpc::Peer&, session_id: const u8[:], prompt_blocks: const u8[:],
                   req_id: i64&, auto_approve: bool, cmd_ch: channel::ByteChannel, resume_interrupted: bool = false,
                   pre_sent_id: i64 = 0, directories: const u8[:] = "") -> bool {
    let prompt_id = if pre_sent_id > 0 { pre_sent_id } else { req_id };
    if pre_sent_id <= 0 {
        req_id++;
        var meta: u8[>..] = [];
        if directories.len > 0 || desktopcomputer::bridge_ready() {
            meta.append(",\"_meta\":{");
            if directories.len > 0 { format(meta, "\"aster/additionalDirectories\":", directories); }
            if desktopcomputer::bridge_ready() {
                if directories.len > 0 { meta.push(','); }
                meta.append("\"aster/computerUse\":true");
            }
            meta.push('}');
        }
        let msg: u8[>..] = if resume_interrupted {
            str("{\"jsonrpc\":\"2.0\",\"id\":", prompt_id,
                ",\"method\":\"session/prompt\",\"params\":{\"sessionId\":", value::quoted(session_id)[..],
                ",\"prompt\":[],\"_meta\":{\"aster/resumeInterruptedTurn\":true}}}")
        } else {
            str("{\"jsonrpc\":\"2.0\",\"id\":", prompt_id,
                ",\"method\":\"session/prompt\",\"params\":{\"sessionId\":", value::quoted(session_id)[..],
                ",\"prompt\":", prompt_blocks,
                meta[..],
                "}}")
        };
        if !send_acp(slot, peer, msg[..]) {
            desktopev::post(desktopev::HostEvent { kind: desktopev::ACP_ERROR, slot: slot, data: "Failed to send prompt to K ACP", .. });
            return false;
        }
    }
    var cancel_sent = false;
    loop {
        // Poll incoming host commands (interrupt / respond / setOption) without waiting for stdout.
        var cmd_raw: u8[>..] = [];
        let got_cmd = channel::try_recv(cmd_ch, cmd_raw);
        if got_cmd < 0 { return false; }
        if got_cmd == 1 && cmd_raw.len > 0 {
            var cnodes: json::Node[>..] = [];
            var cbuf: u8[>..] = [];
            let cmd, cerr = json::parse(cmd_raw, cnodes, cbuf);
            if cerr.len == 0 {
                let op = value::text(cmd, "op");
                if op == "interrupt" && !cancel_sent {
                    cancel_sent = true;
                    let cancel_msg = str("{\"jsonrpc\":\"2.0\",\"method\":\"session/cancel\",\"params\":{\"sessionId\":",
                        value::quoted(session_id)[..], "}}");
                    send_acp(slot, peer, cancel_msg[..]);
                } else if op == "detach" {
                    let cancel_msg = str("{\"jsonrpc\":\"2.0\",\"method\":\"session/cancel\",\"params\":{\"sessionId\":",
                        value::quoted(session_id)[..], "}}");
                    send_acp(slot, peer, cancel_msg[..]);
                    return false;
                }
            }
        }
        var line: u8[>..] = [];
        let status = recv_line_poll(peer, line);
        if status < 0 {
            desktopev::post(desktopev::HostEvent {
                kind: desktopev::ACP_TURN_DONE,
                slot: slot,
                key: if cancel_sent { "cancelled" } else { "error" },
                ..
            });
            return false;
        }
        if status == 0 { continue; }
        post_raw(slot, "received", line);
        var nodes: json::Node[>..] = [];
        var decoded: u8[>..] = [];
        let packet, issue = json::parse(line, nodes, decoded);
        if issue.len != 0 { continue; }
        let method = value::text(packet, "method");
        if method.len > 0 {
            let rpc_id = json::member(packet, "id");
            if rpc_id {
                let id_json = value::encode(rpc_id);
                let params = json::member(packet, "params");
                if method == "_aster/computer_use" {
                    var result: u8[>..] = [];
                    desktopcomputer::request(params, auto_approve, result);
                    let reply = str("{\"jsonrpc\":\"2.0\",\"id\":", id_json[..], ",\"result\":", result[..], "}");
                    send_acp(slot, peer, reply[..]);
                } else if method == "session/request_permission" {
                    if auto_approve && !value::flag(json::member(params, "_meta"), "aster/explicitReview") {
                        var chosen: u8[>..] = [];
                        let reply = if first_allow_option(params, chosen) {
                            str("{\"jsonrpc\":\"2.0\",\"id\":", id_json[..],
                                ",\"result\":{\"outcome\":{\"outcome\":\"selected\",\"optionId\":", value::quoted(chosen)[..], "}}}")
                        } else {
                            str("{\"jsonrpc\":\"2.0\",\"id\":", id_json[..], ",\"result\":{\"outcome\":{\"outcome\":\"cancelled\"}}}")
                        };
                        send_acp(slot, peer, reply[..]);
                    } else {
                        desktopev::post(desktopev::HostEvent {
                            kind: desktopev::ACP_PERMISSION,
                            slot: slot,
                            key: id_json[..],
                            data: value::encode(params)[..],
                            ..
                        });
                        // Wait for respond or interrupt command from central loop.
                        var resolved = false;
                        while !resolved {
                            var wait_raw: u8[>..] = [];
                            let w = channel::try_recv(cmd_ch, wait_raw);
                            if w < 0 { return false; }
                            if w == 0 { sleep_ms(10); continue; }
                            var wn: json::Node[>..] = [];
                            var wb: u8[>..] = [];
                            let wcmd, werr = json::parse(wait_raw, wn, wb);
                            if werr.len != 0 { continue; }
                            let wop = value::text(wcmd, "op");
                            if wop == "respond" {
                                let res = json::member(wcmd, "resolution");
                                let rtype = value::text(res, "type");
                                let reply = if rtype == "selected" {
                                    str("{\"jsonrpc\":\"2.0\",\"id\":", id_json[..],
                                        ",\"result\":{\"outcome\":{\"outcome\":\"selected\",\"optionId\":",
                                        value::quoted(value::text(res, "optionId"))[..], "}}}")
                                } else {
                                    str("{\"jsonrpc\":\"2.0\",\"id\":", id_json[..],
                                        ",\"result\":{\"outcome\":{\"outcome\":\"cancelled\"}}}")
                                };
                                send_acp(slot, peer, reply[..]);
                                resolved = true;
                            } else if wop == "interrupt" || wop == "detach" {
                                let reply = str("{\"jsonrpc\":\"2.0\",\"id\":", id_json[..],
                                    ",\"result\":{\"outcome\":{\"outcome\":\"cancelled\"}}}");
                                send_acp(slot, peer, reply[..]);
                                if !cancel_sent {
                                    cancel_sent = true;
                                    let cancel_msg = str("{\"jsonrpc\":\"2.0\",\"method\":\"session/cancel\",\"params\":{\"sessionId\":",
                                        value::quoted(session_id)[..], "}}");
                                    send_acp(slot, peer, cancel_msg[..]);
                                }
                                resolved = true;
                                if wop == "detach" { return false; }
                            }
                        }
                    }
                } else {
                    let reply = str("{\"jsonrpc\":\"2.0\",\"id\":", id_json[..],
                        ",\"error\":{\"code\":-32601,\"message\":\"Unsupported client request\"}}");
                    send_acp(slot, peer, reply[..]);
                }
            } else if method == "session/update" {
                handle_acp_update(slot, json::member(json::member(packet, "params"), "update"));
            } else if method == "_aster/session_notification" {
                handle_acp_update(slot, json::member(json::member(packet, "params"), "update"));
            }
            continue;
        }
        if value::number(packet, "id", -1) == prompt_id {
            let err_node = json::member(packet, "error");
            let status = value::number(json::member(err_node, "data"), "http_status", -1);
            let detail = value::text(err_node, "data");
            let message = if detail == "run.tool_refusal_cycle: duplicate_tool_call" {
                str("Paused because repeated tool calls produced no new information. Check the last tool result and try a different input.")
            } else if starts_with(detail, "run.tool_refusal_cycle:") {
                str("Paused after repeated tool refusals. Check the last denied operation, provide the required input or complete that step manually, then resume.")
            } else if status >= 400 && status <= 599 {
                str("Model request failed (HTTP ", status, ").")
            } else { str(value::text(err_node, "message")) };
            let stop_reason = if err_node { "error" }
                else if cancel_sent { "cancelled" }
                else {
                    let sr = value::text(json::member(packet, "result"), "stopReason");
                    if sr == "cancelled" { "cancelled" }
                    else if sr == "max_tokens" { "max_tokens" }
                    else if sr == "refusal" { "refusal" }
                    else { "end_turn" }
                };
            desktopev::post(desktopev::HostEvent {
                kind: desktopev::ACP_TURN_DONE,
                slot: slot,
                key: stop_reason,
                data: message[..],
                ..
            });
            return true;
        }
    }
    return false;
}

struct StandbyConfig {
    agent_id: u8[] = "aster",
    cwd: u8[],
    state: u8[],
    product: u8[],
    assign_ch: channel::ByteChannel,
    warm_ch: channel::ByteChannel,
    cmd_ch: channel::ByteChannel,
    ready_ch: channel::ByteChannel,
}

fn spawn_acp_peer(cwd: const u8[:], state: const u8[:], product: const u8[:], model: const u8[:],
                  auto_approve: bool, peer: rpc::Peer&, token: sync::CancelToken) -> bool {
    var binary: u8[>..] = [];
    if !find_acp_binary(binary) { return false; }
    var argv = str(binary[..], "\0--cwd\0", cwd, "\0");
    if auto_approve { argv.append("--always-approve\0"); }
    else { argv.append("--no-always-approve\0"); }
    let pref = desktopharness::settings(state, "aster");
    if strict_isolation(state) { argv.append("--strict-isolation\0"); }
    else { argv.append(pref.args); }
    let selected = if model.len > 0 { model } else { pref.model[..] };
    if selected.len > 0 { format(argv, "--model\0", selected, "\0"); }
    var towork_acl: u8[>..] = [];
    if product == "ToWork" && env("TOWORK_ACL", towork_acl) && stat_kind(towork_acl, true) == 1 {
        argv.append("--config\0");
        argv.append(towork_acl[..]);
        argv.push(0);
    }
    var env_block: u8[>..] = [];
    var storage: u8[>..] = [];
    quick_chat_root(state, storage);
    build_acp_env(state, env_block, "", storage);
    var policies: desktopharness::Preference[>..] = [];
    if !desktopharness::read_preferences(state, policies) { return false; }
    let allow_imports = !strict_isolation(state) && !desktopharness::preference(policies, "aster").deny;
    for client in policies {
        if !client.access.managed { continue; }
        if client.id == "codex" && !client.access.skills { env_block.append("ASTER_DISABLE_CODEX_SKILLS=1\0"); }
        if client.id == "claude" && !client.access.skills { env_block.append("ASTER_DISABLE_CLAUDE_SKILLS=1\0"); }
        if allow_imports && client.access.credentials { format(argv, "--import-accounts\0", client.id[..], "\0"); }
    }
    if !desktopconnections::prepare(state, argv, env_block) { return false; }
    argv.push(0);
    return env_block.len > 0 && rpc::open(peer, argv[..], cwd, token, 3600000, false, env_block[..]);
}

fn spawn_named_acp_peer(agent_id: const u8[:], cwd: const u8[:], state: const u8[:], product: const u8[:], model: const u8[:],
                        auto_approve: bool, peer: rpc::Peer&, token: sync::CancelToken) -> bool {
    if agent_id == "aster" { return spawn_acp_peer(cwd, state, product, model, auto_approve, peer, token); }
    var binary: u8[>..] = [];
    let pref = desktopharness::settings(state, agent_id);
    if !pref.enabled || !desktopharness::resolve_path(agent_id, binary, pref, state) || !desktopharness::is_acp(agent_id) { return false; }
    var argv: u8[>..] = [];
    if !desktopharness::append_argv(agent_id, binary[..], cwd, argv) { return false; }
    var env_block: u8[>..] = [];
    desktopharness::apply_arguments(pref, argv);
    build_acp_env(state, env_block, pref.search, "", if pref.access.managed { agent_id } else { "" });
    return env_block.len > 0 && rpc::open(peer, argv[..], cwd, token, 3600000, false, env_block[..]);
}

fn missing_node(binary: const u8[:], environment: const u8[:]) -> bool {
    if desktopharness::windows() { return false; }
    let fd = os_reader::open(binary);
    if fd == 0 { return false; }
    defer os_reader::close(fd);
    var prefix: u8[>..] = [];
    if os_reader::read(fd, prefix, 64) <= 0 || !starts_with(prefix, "#!/usr/bin/env node\n") { return false; }
    var node: u8[>..] = [];
    return !process::resolve_executable("node", node, environment);
}

fn open_codebuddy(cwd: const u8[:], state: const u8[:], product: const u8[:], peer: rpc::Peer&,
                  token: sync::CancelToken, probe: desktopharness::CodeBuddyProbe&) -> bool {
    let pref = desktopharness::settings(state, "codebuddy");
    if !pref.enabled { return false; }
    var candidates: u8[>..] = [];
    let automatic = desktopharness::codebuddy_candidates(pref, state, candidates);
    if candidates.len == 0 { return false; }
    var environment: u8[>..] = [];
    build_acp_env(state, environment, pref.search, "", if pref.access.managed { "codebuddy" } else { "" });
    if environment.len == 0 { return false; }
    let init = initialize_request(product);
    let deadline = clock_ns() + 12000000000;
    var started = false;
    var needs_node = false;
    for binary in split(candidates[..], 0) {
        let remaining = (deadline - clock_ns()) / 1000000;
        if remaining <= 0 || sync::cancel_token_is_canceled(token) { break; }
        if binary.len == 0 { continue; }
        if missing_node(binary, environment) { needs_node = true; continue; }
        var argv: u8[>..] = [];
        if !desktopharness::append_argv("codebuddy", binary, cwd, argv) { continue; }
        desktopharness::apply_arguments(pref, argv);
        if !rpc::open(peer, argv, cwd, token, min(remaining, 5000), false, environment) { continue; }
        started = true;
        var response: u8[>..] = [];
        if rpc::send(peer, init) && rpc::reply(peer, 1, response) {
            var nodes: json::Node[>..] = [];
            var buf: u8[>..] = [];
            let result, err = json::parse(response, nodes, buf);
            if err.len == 0 && value::number(result, "protocolVersion") == 1 && rpc::reset_deadline(peer, 3600000) {
                probe.binary.append(binary);
                let version = value::text(json::member(result, "agentInfo"), "version");
                if version.len <= 128 && config::clean(version) { probe.version.append(version); }
                if automatic && state.len > 0 {
                    store::write_private_fast(config::join_path(state, "codebuddy.path"), binary);
                }
                return true;
            }
        }
        rpc::close(peer);
        peer.incoming.clear(); peer.pos = 0; peer.total = 0;
    }
    probe.issue.append(if started { "CodeBuddy ACP initialize failed. Check Node.js and choose a standalone CLI supporting --acp." }
                 else if needs_node { "Node.js not found in the CodeBuddy PATH. Add the Node.js bin directory in agent settings." }
                 else { "CodeBuddy launch failed. Check executable permissions and the dependency PATH." });
    return false;
}

fn refresh_agents(state: const u8[:], product: const u8[:], out: u8[>..]&) {
    var peer = rpc::Peer { .. };
    let token = sync::cancel_token_new();
    defer sync::cancel_token_release(token);
    var probe = desktopharness::CodeBuddyProbe { .. };
    if open_codebuddy(state, state, product, peer, token, probe) { rpc::close(peer); }
    desktopharness::agents_json(product, out, state, probe);
}

fn initialize_request(product: const u8[:]) -> u8[>..] {
    let client_name = if product == "ToWork" { "towork" } else { "aster" };
    let computer_meta = if desktopcomputer::bridge_ready() {
        ",\"_meta\":{\"aster/computerUsePerTurn\":true,\"aster/computerUseLocalApproval\":true}"
    } else { "" };
    return str("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":1,\"clientCapabilities\":{},\"clientInfo\":{\"name\":",
        value::quoted(client_name)[..], ",\"version\":\"9.5.2\"}", computer_meta, "}}");
}

fn initialize_peer(slot: i64, peer: rpc::Peer&, product: const u8[:]) -> bool {
    let init = initialize_request(product);
    var resp: u8[>..] = [];
    if slot >= 0 {
        return send_acp(slot, peer, init[..]) && wait_reply_id(slot, peer, 1, resp);
    }
    if !rpc::send(peer, init[..]) { return false; }
    for _ in 0..8192 {
        var line: u8[>..] = [];
        let status = recv_line_poll(peer, line);
        if status < 0 { return false; }
        if status == 0 { continue; }
        var nodes: json::Node[>..] = [];
        var decoded: u8[>..] = [];
        let packet, issue = json::parse(line, nodes, decoded);
        if issue.len != 0 { continue; }
        if value::number(packet, "id", -1) == 1 {
            return !json::member(packet, "error");
        }
    }
    return false;
}

fn wire_posture(mode: const u8[:]) -> const u8[:] {
    if mode == "plan" || mode == "auto" || mode == "default" || mode == "yolo" { return mode; }
    if mode == "accept_edits" || mode == "acceptEdits" { return "auto"; }
    return "default";
}

fn build_session_meta(load: bool, model: const u8[:], mode: const u8[:], new_sid: const u8[:] = "", require_mcp: bool = false) -> u8[>..] {
    var out = str("{");
    if load { out.append("\"noReplay\":true,"); }
    if require_mcp { out.append("\"aster/requireAllMcpServers\":true,"); }
    let posture = wire_posture(mode);
    format(out, "\"permissionPosture\":", value::quoted(posture)[..]);
    if !load && new_sid.len > 0 {
        format(out, ",\"aster/newSessionId\":", value::quoted(new_sid)[..]);
    }
    if model.len > 0 {
        format(out, ",\"", if load { "aster/sessionModelId" } else { "aster/modelId" }, "\":", value::quoted(model)[..]);
    }
    out.append(",\"asterHost\":{\"officeTools\":true,\"mediaTools\":true,\"userDefinitions\":true,\"sessionWorkflows\":true,\"sessionLoops\":true,\"scheduledTaskDraft\":true}}");
    return out;
}

fn drive_initialized_peer(peer: rpc::Peer&, slot: i64, cwd: const u8[:], initial_session_id: const u8[:],
                          new_session: bool, model: const u8[:], mode: const u8[:], prompt: const u8[:],
                          resume_interrupted: bool, cmd_ch: channel::ByteChannel, ready_ch: channel::ByteChannel, directories: const u8[:] = "", servers: const u8[:] = "") {
    var auto_approve = mode != "ask" && mode != "default";
    var session_id = str(initial_session_id);
    var req_id: i64 = 2;
    var resp: u8[>..] = [];
    var pipelined_prompt_id: i64 = 0;
    let new_meta = build_session_meta(false, model, mode, if new_session { initial_session_id } else { "" }, servers.len > 0);
    if new_session {
        let create = str("{\"jsonrpc\":\"2.0\",\"id\":", req_id, ",\"method\":\"session/new\",\"params\":{\"cwd\":",
            value::quoted(cwd)[..], ",\"mcpServers\":", if servers.len > 0 { servers } else { "[]" }, ",\"_meta\":", new_meta[..], "}}");
        let cid = req_id; req_id++;
        if !send_acp(slot, peer, create[..]) {
            if ready_ch.id != 0 { channel::try_send(ready_ch, "ERR:new"); }
            desktopev::post(desktopev::HostEvent { kind: desktopev::ACP_ERROR, slot: slot, data: "K ACP session/new failed", .. });
            desktopev::post(desktopev::HostEvent { kind: desktopev::ACP_EXITED, slot: slot, .. });
            return;
        }
        // Pipeline session/prompt right behind session/new on FIFO stdin when UUID is pre-assigned.
        if servers.len == 0 && directories.len == 0 && initial_session_id.len > 0 && prompt.len > 0 && !resume_interrupted {
            pipelined_prompt_id = req_id; req_id++;
            let pmsg = str("{\"jsonrpc\":\"2.0\",\"id\":", pipelined_prompt_id,
                ",\"method\":\"session/prompt\",\"params\":{\"sessionId\":", value::quoted(initial_session_id)[..],
                ",\"prompt\":", prompt,
                if desktopcomputer::bridge_ready() { ",\"_meta\":{\"aster/computerUse\":true}" } else { "" },
                "}}");
            if !send_acp(slot, peer, pmsg[..]) { pipelined_prompt_id = 0; }
        }
        if !wait_reply_id(slot, peer, cid, resp) {
            if ready_ch.id != 0 { channel::try_send(ready_ch, "ERR:new"); }
            let err_msg = if resp.len > 0 { resp[..] } else { "K ACP session/new failed" };
            desktopev::post(desktopev::HostEvent { kind: desktopev::ACP_ERROR, slot: slot, data: err_msg, .. });
            desktopev::post(desktopev::HostEvent { kind: desktopev::ACP_EXITED, slot: slot, .. });
            return;
        }
        var rn: json::Node[>..] = [];
        var rb: u8[>..] = [];
        let res, rerr = json::parse(resp, rn, rb);
        if rerr.len == 0 {
            let sid = value::text(res, "sessionId");
            if sid.len > 0 { let s = str(sid); session_id.clear(); session_id.append(s[..]); }
        }
    } else {
        let load_meta = build_session_meta(true, model, mode);
        let load = str("{\"jsonrpc\":\"2.0\",\"id\":", req_id, ",\"method\":\"session/load\",\"params\":{\"cwd\":",
            value::quoted(cwd)[..], ",\"sessionId\":", value::quoted(session_id[..])[..],
            ",\"mcpServers\":[],\"_meta\":", load_meta[..], "}}");
        let lid = req_id; req_id++;
        if !send_acp(slot, peer, load[..]) || !wait_reply_id(slot, peer, lid, resp) {
            let fallback_meta = build_session_meta(false, model, mode);
            let create = str("{\"jsonrpc\":\"2.0\",\"id\":", req_id, ",\"method\":\"session/new\",\"params\":{\"cwd\":",
                value::quoted(cwd)[..], ",\"mcpServers\":[],\"_meta\":", fallback_meta[..], "}}");
            let cid = req_id; req_id++;
            if !send_acp(slot, peer, create[..]) || !wait_reply_id(slot, peer, cid, resp) {
                if ready_ch.id != 0 { channel::try_send(ready_ch, "ERR:load"); }
                let err_msg = if resp.len > 0 { resp[..] } else { "K ACP session/load failed" };
                desktopev::post(desktopev::HostEvent { kind: desktopev::ACP_ERROR, slot: slot, data: err_msg, .. });
                desktopev::post(desktopev::HostEvent { kind: desktopev::ACP_EXITED, slot: slot, .. });
                return;
            }
            var rn: json::Node[>..] = [];
            var rb: u8[>..] = [];
            let res, rerr = json::parse(resp, rn, rb);
            if rerr.len == 0 {
                let sid = value::text(res, "sessionId");
                if sid.len > 0 { let s = str(sid); session_id.clear(); session_id.append(s[..]); }
            }
        }
    }
    if ready_ch.id != 0 { channel::try_send(ready_ch, str("OK:", session_id[..])); }
    desktopev::post(desktopev::HostEvent {
        kind: desktopev::ACP_READY,
        slot: slot,
        key: session_id[..],
        ..
    });
    if resume_interrupted {
        if !run_prompt_turn(slot, peer, session_id[..], "", req_id, auto_approve, cmd_ch, true) {
            desktopev::post(desktopev::HostEvent { kind: desktopev::ACP_EXITED, slot: slot, .. });
            return;
        }
    } else if prompt.len > 0 {
        if !run_prompt_turn(slot, peer, session_id[..], prompt, req_id, auto_approve, cmd_ch, false, pipelined_prompt_id, directories) {
            desktopev::post(desktopev::HostEvent { kind: desktopev::ACP_EXITED, slot: slot, .. });
            return;
        }
    }
    // Keep the K ACP session warm for follow-up turns, option switches, or detach.
    var idle_polls: i64 = 0;
    loop {
        var cmd_raw: u8[>..] = [];
        let got = channel::try_recv(cmd_ch, cmd_raw);
        if got < 0 { break; }
        if got == 0 {
            idle_polls++;
            sleep_ms(if idle_polls < 50 { 1 } else if idle_polls < 200 { 4 } else { 12 });
            continue;
        }
        idle_polls = 0;
        var cn: json::Node[>..] = [];
        var cb: u8[>..] = [];
        let cmd, cerr = json::parse(cmd_raw, cn, cb);
        if cerr.len != 0 { continue; }
        let op = value::text(cmd, "op");
        if op == "detach" { break; }
        if op == "resume" {
            if !run_prompt_turn(slot, peer, session_id[..], "", req_id, auto_approve, cmd_ch, true) { break; }
        } else if op == "send" {
            let parts = json::member(cmd, "prompt");
            if value::is_array(parts) {
                let blocks = value::encode(parts);
                let roots = json::member(cmd, "additionalDirectories");
                let granted = if value::is_array(roots) { value::encode(roots) } else { str("") };
                if !run_prompt_turn(slot, peer, session_id[..], blocks[..], req_id, auto_approve, cmd_ch, false, 0, granted[..]) { break; }
            }
        } else if op == "set_option" {
            let oid = value::text(cmd, "optionId");
            let oval = value::text(cmd, "value");
            if oid == "model" && oval.len > 0 {
                let set_m = str("{\"jsonrpc\":\"2.0\",\"id\":", req_id, ",\"method\":\"session/set_model\",\"params\":{\"sessionId\":",
                    value::quoted(session_id[..])[..], ",\"modelId\":", value::quoted(oval)[..], "}}");
                let mid = req_id; req_id++;
                send_acp(slot, peer, set_m[..]);
                wait_reply_id(slot, peer, mid, resp);
            } else if oid == "mode" && oval.len > 0 {
                auto_approve = oval != "ask" && oval != "default";
                let set_mode = str("{\"jsonrpc\":\"2.0\",\"id\":", req_id, ",\"method\":\"session/set_mode\",\"params\":{\"sessionId\":",
                    value::quoted(session_id[..])[..], ",\"modeId\":", value::quoted(wire_posture(oval))[..], "}}");
                let mid = req_id; req_id++;
                send_acp(slot, peer, set_mode[..]);
                wait_reply_id(slot, peer, mid, resp);
            }
        }
    }
    desktopev::post(desktopev::HostEvent { kind: desktopev::ACP_EXITED, slot: slot, .. });
}

thread_fn standby_worker(cfg: StandbyConfig) {
    var peer = rpc::Peer { .. };
    let token = sync::cancel_token_new();
    defer sync::cancel_token_release(token);
    if !spawn_named_acp_peer(cfg.agent_id[..], cfg.cwd[..], cfg.state[..], cfg.product[..], "", false, peer, token) {
        if cfg.warm_ch.id != 0 { channel::try_send(cfg.warm_ch, "ERR"); }
        return;
    }
    defer rpc::close(peer);
    if !initialize_peer(-1, peer, cfg.product[..]) {
        if cfg.warm_ch.id != 0 { channel::try_send(cfg.warm_ch, "ERR"); }
        return;
    }
    if cfg.warm_ch.id != 0 { channel::try_send(cfg.warm_ch, "WARM"); }
    var raw: u8[>..] = [];
    var standby_polls: i64 = 0;
    loop {
        let got = channel::try_recv(cfg.assign_ch, raw);
        if got < 0 { return; }
        if got == 1 { break; }
        standby_polls++;
        sleep_ms(if standby_polls < 50 { 1 } else if standby_polls < 200 { 4 } else { 12 });
    }
    channel::release(cfg.assign_ch);
    var nodes: json::Node[>..] = [];
    var buf: u8[>..] = [];
    let req, err = json::parse(raw, nodes, buf);
    if err.len != 0 { return; }
    let slot = value::number(req, "slot", -1);
    if slot < 0 { return; }
    let cwd = str(value::text(req, "cwd"));
    let sid = str(value::text(req, "session_id"));
    let new_session = value::flag(req, "new_session");
    let model = str(value::text(req, "model"));
    let mode = str(value::text(req, "mode"));
    let prompt = str(value::text(req, "prompt"));
    let resume_interrupted = value::flag(req, "resume_interrupted");
    let use_ready = value::flag(req, "need_ready");
    drive_initialized_peer(peer, slot, if cwd.len > 0 { cwd[..] } else { cfg.cwd[..] }, sid[..],
        new_session, model[..], if mode.len > 0 { mode[..] } else { "default" }, prompt[..],
        resume_interrupted, cfg.cmd_ch, if use_ready { cfg.ready_ch } else { channel::ByteChannel { id: 0 } });
}

thread_fn session_worker(launch: Launch) {
    var peer = rpc::Peer { .. };
    let token = sync::cancel_token_new();
    defer sync::cancel_token_release(token);
    let auto_approve = launch.mode[..] != "ask" && launch.mode[..] != "default";
    var probe = desktopharness::CodeBuddyProbe { .. };
    let buddy = launch.agent_id[..] == "codebuddy";
    let opened = if buddy { open_codebuddy(launch.cwd, launch.state, launch.product, peer, token, probe) }
        else { spawn_named_acp_peer(launch.agent_id[..], launch.cwd[..], launch.state[..], launch.product[..], launch.model[..], auto_approve, peer, token) };
    if !opened {
        if launch.ready_ch.id != 0 { channel::try_send(launch.ready_ch, "ERR:spawn"); }
        desktopev::post(desktopev::HostEvent {
            kind: desktopev::ACP_ERROR,
            slot: launch.slot,
            data: if probe.issue.len > 0 { probe.issue[..] } else { str("Failed to spawn ", launch.agent_id[..], " ACP harness")[..] },
            ..
        });
        desktopev::post(desktopev::HostEvent { kind: desktopev::ACP_EXITED, slot: launch.slot, .. });
        return;
    }
    defer rpc::close(peer);
    if !buddy && !initialize_peer(launch.slot, peer, launch.product[..]) {
        if launch.ready_ch.id != 0 { channel::try_send(launch.ready_ch, "ERR:init"); }
        desktopev::post(desktopev::HostEvent { kind: desktopev::ACP_ERROR, slot: launch.slot, data: str(launch.agent_id[..], " ACP initialize failed"), .. });
        desktopev::post(desktopev::HostEvent { kind: desktopev::ACP_EXITED, slot: launch.slot, .. });
        return;
    }
    drive_initialized_peer(peer, launch.slot, launch.cwd[..], launch.session_id[..], launch.new_session,
        launch.model[..], if launch.mode.len > 0 { launch.mode[..] } else { "yolo" },
        launch.prompt[..], launch.resume_interrupted, launch.cmd_ch, launch.ready_ch, launch.directories[..], launch.servers[..]);
}
