// Only the ACP dispatcher owns this connection table. A generation belongs
// to one accepted transport, even when the OS later reuses the same handle.
namespace wire;
import std;
import os;
import net;
import net.ws;
import aster_core;
import .websocket;

// Negotiated capabilities and permission rules apply to one connection.
struct Client {
    initialized: bool = false,
    denies: u8[..4096] = "",
    allows: u8[..4096] = "",
    read_files: bool = false,
    write_files: bool = false,
    computer: bool = false,
    per_turn: bool = false,
    local_approval: bool = false,
    model_discovery: bool = false,
    refresh: bool = false,
    terminal_markdown: bool = false,
    english_ui: bool = false,
}

struct Peer {
    socket: i64 = 0,
    thread: i64 = 0,
    generation: i64 = 0,
    client: Client = Client { .. },
    ready: bool = false,
}

var peers: Peer[64] = [Peer { .. }; 64];
var enabled = false;
var serial = 0;
var notifications = 0;
var incoming = 0;

fn register(index: i64, socket: i64, reader: i64) {
    serial++;
    peers[index] = Peer { socket: socket, thread: reader, generation: serial, .. };
}

fn retire(index: i64) {
    if notifications == peers[index].generation { notifications = 0; }
    peers[index] = Peer { .. };
}

fn accept(socket: i64, secret: const u8[:]) {
    for i in peers.len {
        if peers[i].socket != 0 { continue; }
        let reader = thread_spawn(agentws::read_client, socket, i, secret);
        register(i, socket, reader);
        return;
    }
    agentws::reject(socket, "503 Service Unavailable", "");
    net::close(socket);
}

fn manage(event: const agent::Event&, secret: const u8[:]) {
    let index = event.owner;
    if event.kind == agentws::ACCEPTED { accept(index, secret); return; }
    if index < 0 || index >= peers.len { return; }
    let peer = peers[index];
    if event.kind == agentws::OPENED {
        peers[index].ready = true;
        notifications = peer.generation;
    } else if event.kind == agentws::DISCONNECTED {
        thread_wait(peer.thread);
        net::close(peer.socket);
        retire(index);
    } else if event.kind == agentws::CONTROL && peer.ready {
        if !agentws::send(peer.socket, event.turns as! u8, event.data) {
            peers[index].ready = false;
            net::shutdown_write(peer.socket);
        }
    }
}

fn begin(index: i64) -> Client {
    incoming = peers[index].generation;
    return peers[index].client;
}

fn finish(index: i64, client: const Client&) {
    peers[index].client = client;
    incoming = 0;
}

// The queue can outlive a socket and two clients can use the same RPC id.
// The envelope below is internal. Only the original scalar id goes on the wire.
fn request_id(id: const u8[:]) -> u8[>..] {
    if !enabled || incoming == 0 { return str(id); }
    return str("[", incoming, ",", id, "]");
}

// Deferred work keeps the request id after the reader has moved on. Recover
// its connection generation so a session opened after MCP discovery retains
// the same notification route as the original request.
fn request_generation(id: const u8[:]) -> i64 {
    if !enabled || id.len < 4 || id[0] != '[' || id[id.len - 1] != ']' { return 0; }
    let comma = find(id, ",");
    if comma <= 1 { return 0; }
    let generation, valid = parse_int(id[1..comma]);
    return if valid && generation > 0 { generation } else { 0 };
}

fn deliver(generation: i64, message: const u8[:]) {
    for peer, i in peers {
        if !policy::agent_recipient(peer.ready, generation, peer.generation) { continue; }
        if !agentws::send(peer.socket, ws::OP_TEXT, message) {
            peers[i].ready = false;
            net::shutdown_write(peer.socket);
        }
        return;
    }
}

fn emit(message: const u8[:], id: const u8[:] = "") {
    if !enabled { print(message); flush_stdout(); return; }
    if id.len == 0 { deliver(notifications, message); return; }
    if id[0] != '[' { deliver(incoming, message); return; }
    var payload: u8[>..] = [];
    let target = reply_target(id, message, payload);
    if target > 0 { deliver(target, payload); }
}

// Notifications produced after the request boundary must retain the session's
// connection generation. The global latest-opened connection is only a
// fallback for process-wide events with no session owner.
fn emit_for(generation: i64, message: const u8[:]) {
    if !enabled { print(message); flush_stdout(); return; }
    if generation > 0 { deliver(generation, message); }
    else { emit(message); }
}

fn reply_target(id: const u8[:], message: const u8[:], payload: u8[>..]&) -> i64 {
    let first = find(id, ",");
    if first <= 1 || id[0] != '[' || id[id.len-1] != ']' { return 0; }
    let generation, valid = parse_int(id[1..first]);
    let header = "{\"jsonrpc\":\"2.0\",\"id\":";
    if !valid || !starts_with(message, header) || !starts_with(message[header.len..], id) { return 0; }
    format(payload, header, id[first+1..id.len-1], message[header.len+id.len..]);
    return generation;
}
