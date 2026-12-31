import std;
import json;
import sync;
import aster_core;
import .protocol;

struct ConnectorSet {
    first: i64,
    count: i64,
    thread: i64 = 0,
    cancel: sync::CancelToken = sync::CancelToken { .. },
    start: i64 = 0,
    size: i64 = 0,
    loading: u8[..128] = "",
    statuses: u8[..65536] = "",
    summary: u8[..8192] = "",
    strict: bool = false,
    degraded: bool = false,
    refreshing: u8[..128] = "",
}

fn require_all_mcp(params: json::Node?, bad: bool&) -> bool {
    bad = false;
    let meta = json::member(params, "_meta");
    let requested = json::member(params, "mcpServers");
    let required = if requested && requested.first { true } else { false };
    if !meta || !value::is_object(meta) { return required; }
    var found = false;
    var flag = false;
    let flat = json::member(meta, "aster/requireAllMcpServers");
    if flat {
        let b, ok = json::as_bool(flat);
        if !ok { bad = true; return false; }
        found = true;
        flag = b;
    }
    let nested_owner = json::member(meta, "aster");
    if nested_owner && value::is_object(nested_owner) {
        let nested = json::member(nested_owner, "requireAllMcpServers");
        if nested {
            let b, ok = json::as_bool(nested);
            if !ok { bad = true; return false; }
            if found && b != flag { bad = true; return false; }
            found = true;
            flag = b;
        }
    }
    return if found { flag } else { required };
}

fn mcp_meta_for(server: const Server&, s: const Session&) -> const u8[:] {
    if s.connectors < 0 || s.connectors >= server.groups.len { return "[]"; }
    return server.groups[s.connectors].statuses[..];
}

fn mcp_summary_for(server: const Server&, s: const Session&) -> const u8[:] {
    if s.connectors < 0 || s.connectors >= server.groups.len { return ""; }
    return server.groups[s.connectors].summary[..];
}

fn harness(meta: json::Node?) -> i64 {
    let harness = json::member(meta, "asterHarness");
    if !harness { return 0; }
    let parts = value::encode(json::member(harness, "components"));
    if parts[..] == """["system","tools","budget","compact","infer"]""" { return 0; }
    if parts[..] == """["system","tools","budget","infer"]""" { return 1; }
    if parts[..] == """["system","tools","host:intent_stamp","budget","compact","infer"]""" { return 2; }
    return -1;
}

fn offers(server: const Server&, s: const Session&) -> const u8[:] {
    if s.connectors < 0 { return ""; }
    let set = server.groups[s.connectors];
    return server.remote[set.start..set.start+set.size];
}

fn connections(server: const Server&, s: const Session&, out: connector::Declaration[>..]&) {
    if s.connectors < 0 { return; }
    let set = server.groups[s.connectors];
    for peer, i in server.peers {
        if i >= set.first && i < set.first + set.count { out.push(copy(peer)); }
    }
}

fn reserved(server: const Server&, slot: i64, replaced: const u8[:]) -> bool {
    if server.groups[slot].thread != 0 { return true; }
    for live in server.sessions {
        if live.connectors == slot && live.id[..] != replaced { return true; }
    }
    return false;
}

fn conflict(server: const Server&, peers: const connector::Declaration[:], replaced: const u8[:]) -> u8[>..] {
    var slot = 0;
    for registered, i in server.peers {
        while slot < server.groups.len && i >= server.groups[slot].first + server.groups[slot].count { slot++; }
        if slot >= server.groups.len || !reserved(server, slot, replaced) { continue; }
        for peer in peers {
            if registered.name == peer.name && connector::digest("", registered)[..] != connector::digest("", peer)[..] {
                return str("MCP server name ", peer.name, " is already held by another session with a different definition.");
            }
        }
    }
    return str("");
}

// Session publication is deferred until discovery settles. Keep the old live
// session valid on load failure and reserve the new definitions while opening.
fn configure_peers(server: Server&, cat: const config::Catalog&, s: Session&, params: json::Node?,
                   id: const u8[:], load: bool, ready: i64) -> bool {
    var bad_strict = false;
    let strict = require_all_mcp(params, bad_strict);
    if bad_strict { invalid(id, "requireAllMcpServers must be a boolean"); return false; }
    if ready >= 0 {
        s.connectors = ready;
        return true;
    }
    var requested: connector::Declaration[>..] = [];
    if !connector::session(json::member(params, "mcpServers"), requested) { invalid(id, "Invalid MCP server declaration"); return false; }
    if s.source_review { return true; }
    var peers: connector::Declaration[>..] = [];
    let baseline = s.workspace[..] == server.workspace[..];
    if baseline {
        for peer in cat.connectors {
            if mcp::allowed(s.workspace, peer) { peers.push(copy(peer)); }
        }
    }
    for client in requested {
        var found = false;
        for item in cat.connectors {
            if client.name == item.name {
                if !baseline || !mcp::allowed(s.workspace, item) || connector::digest("", client)[..] != connector::digest("", item)[..] {
                    invalid(id, str("MCP server conflicts with the configuration baseline: ", client.name));
                    return false;
                }
                found = true;
            }
        }
        if !found { peers.push(copy(client)); }
    }
    if peers.len == 0 && (!baseline || server.surfaces.len == 0) { return true; }
    let encoded = value::encode(params);
    if server.opening >= 8 || server.groups.len >= 4096 || server.peers.len + peers.len > 4096 ||
        server.remote.len > 67108864 || encoded.len > 1048576 || peers.len > 64 {
        invalid(id, "MCP discovery capacity exceeded");
        return false;
    }
    if load {
        for pending in server.groups {
            if pending.thread != 0 && pending.loading[..] == s.id[..] { invalid(id, "Session load already in progress"); return false; }
        }
    }
    let issue = conflict(server, peers, s.id);
    if issue.len != 0 { invalid(id, issue); return false; }
    let slot = server.groups.len;
    let token = sync::cancel_token_new();
    let request = mcp::Opening { slot: slot, request: id, params: encoded[..], load: load, workspace: s.workspace[..],
        peers: peers[..], cancel: token };
    var group = ConnectorSet { first: server.peers.len, count: peers.len, cancel: token, strict: strict, .. };
    group.statuses.append("[]");
    if load { group.loading.append(s.id[..]); }
    for peer in peers { server.peers.push(copy(peer)); }
    group.thread = thread_spawn(mcp::handshake, copy(request));
    server.groups.push(group);
    server.opening++;
    return false;
}

fn refresh_peers(server: Server&, s: Session&, id: const u8[:]) {
    var peers: connector::Declaration[>..] = [];
    connections(server, s, peers);
    let params = str("{\"cwd\":", value::quoted(s.workspace)[..], "}");
    let token = sync::cancel_token_new();
    let request = mcp::Opening { slot: s.connectors, request: id, params: params[..], load: false,
        workspace: s.workspace[..], peers: peers[..], cancel: token };
    server.groups[s.connectors].refreshing.clear();
    server.groups[s.connectors].refreshing.append(s.id[..]);
    server.groups[s.connectors].cancel = token;
    server.groups[s.connectors].thread = thread_spawn(mcp::handshake, copy(request));
    server.opening++;
}

fn finish_peers(server: Server&, cat: const config::Catalog&, event: const agent::Event&) {
    let index = event.owner;
    let thread = server.groups[index].thread;
    let token = server.groups[index].cancel;
    thread_wait(thread);
    sync::cancel_token_release(token);
    server.opening--;
    server.groups[index].thread = 0;
    if server.reader_done { return; }
    let refresh = str(server.groups[index].refreshing[..]);
    server.groups[index].refreshing.clear();
    var mdoc: json::Node[>..] = [];
    var mraw: u8[>..] = [];
    let mroot, merr = json::parse(event.metadata, mdoc, mraw);
    var failed = 0;
    if merr.len == 0 && value::is_object(mroot) {
        failed = value::number(mroot, "failed", 0);
    } else if event.metadata.len > 0 {
        if refresh.len > 0 {
            let owner = find_session(server, refresh);
            if owner >= 0 && server.sessions[owner].connectors == index { server.sessions[owner].prompt_id.clear(); }
        }
        failure_object(event.key, -32603, "MCP discovery failed", "{\"server\":\"\",\"stage\":\"probe\",\"reason_code\":\"transport_failed\",\"retryable\":true}");
        return;
    }
    if failed > 0 && server.groups[index].strict {
        if refresh.len > 0 {
            let owner = find_session(server, refresh);
            if owner >= 0 && server.sessions[owner].connectors == index { server.sessions[owner].prompt_id.clear(); }
        }
        var detail = str("{\"server\":\"\",\"stage\":\"discovery\",\"reason_code\":\"transport_failed\",\"retryable\":false}");
        let failures = json::member(mroot, "failures");
        if failures && value::is_array(failures) && failures.first {
            detail.clear();
            value::write(detail, failures.first);
        }
        failure_object(event.key, -32603, "MCP discovery failed", detail);
        return;
    }
    var table: json::Node[>..] = [];
    var buf: u8[>..] = [];
    let params, err = json::parse(event.directory, table, buf);
    if err.len > 0 {
        if refresh.len > 0 {
            let owner = find_session(server, refresh);
            if owner >= 0 && server.sessions[owner].connectors == index { server.sessions[owner].prompt_id.clear(); }
        }
        invalid(event.key, "Invalid session request");
        return;
    }
    server.groups[index].degraded = failed > 0;
    var statuses_json: u8[>..] = [];
    if merr.len == 0 { value::write(statuses_json, json::member(mroot, "statuses")); }
    if statuses_json.len == 0 { statuses_json.append("[]"); }
    server.groups[index].statuses.clear();
    if statuses_json.len <= server.groups[index].statuses.cap { server.groups[index].statuses.append(statuses_json[..]); }
    else { server.groups[index].statuses.append("[]"); }
    let summary_text = mcp::summary_from_statuses(server.groups[index].statuses[..]);
    server.groups[index].summary.clear();
    if summary_text.len <= server.groups[index].summary.cap { server.groups[index].summary.append(summary_text[..]); }
    var catalog = str(event.data);
    var workspace: u8[>..] = [];
    if realpath(value::text(params, "cwd"), workspace) && workspace[..] == server.workspace[..] {
        plugin::offer(server.surfaces, catalog);
    }
    server.groups[index].start = server.remote.len;
    server.groups[index].size = catalog.len;
    server.remote.append(catalog[..]);
    if refresh.len > 0 {
        let owner = find_session(server, refresh);
        if owner < 0 || server.sessions[owner].connectors != index {
            invalid(event.key, "Session closed during MCP discovery");
            return;
        }
        let s: Session& = server.sessions[owner];
        notify_for(s.connection, "_aster/session/tooling/update", commands::tooling(s.id, s.mode, "", offers(server, s), s.host));
        local_command(server, owner, cat, event.key, "/mcp", offers(server, s));
        remember(server, owner, s.prompt_id, "end_turn");
        s.prompt_id.clear();
        return;
    }
    open_session(server, cat, event.key, params, event.turns == 1, index);
}
