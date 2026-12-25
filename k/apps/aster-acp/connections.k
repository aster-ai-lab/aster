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
    var group = ConnectorSet { first: server.peers.len, count: peers.len, cancel: token, .. };
    if load { group.loading.append(s.id[..]); }
    for peer in peers { server.peers.push(copy(peer)); }
    group.thread = thread_spawn(mcp::handshake, copy(request));
    server.groups.push(group);
    server.opening++;
    return false;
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
    var table: json::Node[>..] = [];
    var buf: u8[>..] = [];
    let params, err = json::parse(event.directory, table, buf);
    if err.len > 0 { invalid(event.key, "Invalid session request"); return; }
    var catalog = str(event.data);
    var workspace: u8[>..] = [];
    if realpath(value::text(params, "cwd"), workspace) && workspace[..] == server.workspace[..] {
        plugin::offer(server.surfaces, catalog);
    }
    server.groups[index].start = server.remote.len;
    server.groups[index].size = catalog.len;
    server.remote.append(catalog[..]);
    open_session(server, cat, event.key, params, event.turns == 1, index);
}
