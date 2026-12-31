import std;
import os;
import json;
import aster_core;
import .protocol;

fn result_page(dir: const u8[:], workspace: const u8[:], sid: const u8[:], params: json::Node?, out: u8[>..]&) -> bool {
    var raw: u8[>..] = [];
    var page: u8[>..] = [];
    let file = config::join_path(dir, str(sid, ".jsonl"));
    if !store::matches(dir, workspace, sid) || !store::read_bounded(file, store::MAX_HISTORY, raw) ||
       !store::verify_source(dir, sid, raw) || !transcript::page(sid, raw, params, page) { return false; }
    format(out, "{\"schema\":\"", commands::TRANSCRIPT, "\",\"sessionId\":\"", sid, "\",\"operationId\":",
        value::quoted(value::text(params, "operationId"))[..], ",\"page\":", page[..], "}");
    return true;
}

struct HistoryQuery {
    slot: i64,
    fork: bool,
    id: u8[],
    frame: u8[],
    dir: u8[],
    root: u8[],
    sid: u8[],
    workspace: u8[],
    model: u8[],
}

thread_fn read_history(job: HistoryQuery) {
    var nodes: json::Node[>..] = [];
    var bytes: u8[>..] = [];
    let params, error = json::parse(job.frame, nodes, bytes);
    var result: u8[>..] = [];
    var path: u8[>..] = [];
    var turns = 0;
    let ok = error.len == 0 && (if job.fork {
        transcript::fork(job.root, job.sid, job.dir, job.workspace, job.model, params, path, turns, result)
    } else { result_page(job.dir, job.workspace, job.sid, params, result) });
    agent::post(agent::Event { kind: agent::HISTORY_RESULT, owner: job.slot, key: job.id[..],
        data: if ok { result[..] } else { "" }, directory: path[..], turns: turns, .. });
}

fn history_booking(server: const Server&, sid: const u8[:]) -> bool {
    if sid.len == 0 { return false; }
    for work in server.history {
        if work.thread != 0 && work.target.len > 0 &&
           (work.target[..] == sid || server.sessions[work.owner].id[..] == sid) { return true; }
    }
    return false;
}

fn history_request(server: Server&, cat: const config::Catalog&, index: i64, id: const u8[:], params: json::Node?, fork: bool) {
    if index < 0 { invalid(id, "unknown session id"); return; }
    let s: Session& = server.sessions[index];
    let child = value::text(json::member(params, "request"), "target_session_id");
    if fork && (s.active || s.family.children.len > 0 || !store::valid_id(child) || find_session(server, child) >= 0 || history_booking(server, child) ||
       stat_kind(store::snapshot_path(store::snapshot_root(cat.sessions_dir), child), false) != 0 ||
       (server.plugins.handle != 0 && !plugin::workspace_ok(server.plugins, s.workspace))) {
        invalid(id, "Source busy or target unavailable");
        return;
    }
    let frame = value::encode(params);
    if frame.len > 65536 { invalid(id, "History request exceeds budget"); return; }
    for work, index_slot in server.history {
        if work.thread != 0 { continue; }
        var slot = HistorySlot { owner: index, .. };
        if fork { slot.target.append(child); }
        let model = config::model_id(cat, s.model);
        let job = HistoryQuery { slot: index_slot, fork: fork, id: id, frame: frame[..],
            dir: s.directory[..], root: s.state[..], sid: s.id[..], workspace: s.workspace[..], model: model[..] };
        slot.thread = thread_spawn(read_history, copy(job));
        server.history[index_slot] = slot;
        server.searching++;
        return;
    }
    failure(id, -32603, "History worker limit reached");
}

fn history_result(server: Server&, event: const agent::Event&) {
    let done = server.history[event.owner];
    thread_wait(done.thread);
    server.history[event.owner] = HistorySlot { .. };
    server.searching--;
    if event.data.len == 0 { invalid(event.key, "Invalid transcript cursor, fork boundary or source snapshot"); return; }
    if done.target.len > 0 {
        let s = server.sessions[done.owner];
        if event.directory.len > s.directory.cap || find_session(server, done.target) >= 0 {
            failure(event.key, -32603, "Fork target registration failed");
            return;
        }
        var child = Session { id: done.target, workspace: s.workspace, state: s.state, turns: event.turns,
            client_workspace: s.client_workspace, connectors: s.connectors, host: s.host, wiki_root: s.wiki_root,
            role: s.role, source_review: s.source_review, model: s.model, mode: s.mode,
            confirmation_sec: s.confirmation_sec, documents: s.documents, denies: s.denies, allows: s.allows,
            engineering: s.engineering, language: s.language, connection: s.connection, .. };
        child.directory.append(event.directory);
        server.sessions.push(child);
    }
    send_result(event.key, event.data);
}
