namespace acprun;
// The main thread serializes JSON-RPC output and owns all mutable session state.
// Blocking model work and partial input frames must never block each other.
import std;
import aster_web.circuit;
import os;
import json;
import sync;
import channel;
import aster_core;
import aster_vec;
import aster_os;
import .protocol;
import .connections;
import .dispatch;
import .history;
import .discovery;
import .suggestions;
import .btw;
import .retention;
import .maintenance;
import .unattended;
import .repeats;
import .media;

import .transport;
import .websocket;
import aster_core.store_files;

thread_fn read_frames() {
    var line: u8[>..] = [];
    var chunk: u8[16384] = [0; 16384];
    loop {
        let n = duplex::stdin_chunk(chunk[..]);
        if n <= 0 {
            if n < 0 { line.clear(); }
            break;
        }
        var cursor = 0;
        while cursor < n {
            let status = frames::consume(line, chunk[..n], cursor);
            if status < 0 {
                agent::post(agent::Event { kind: agent::OVERSIZE, .. });
                return;
            }
            if status == 1 {
                agent::post(agent::Event { kind: agent::INPUT, data: line[..], .. });
                line.clear();
            }
        }
    }
    agent::post(agent::Event { kind: agent::CLOSED, data: line[..], .. });
}

fn serve(server: Server&, cat: config::Catalog&, listener: i64 = -1, secret: const u8[:] = "") {
    let started = clock_ns();
    qlimit<agent::Event>(128);
    // The runtime may return worker id 0. Reserve the first worker for the
    // lifetime of the server before using 0 as an empty slot in its tables.
    let reader = if listener >= 0 { listener } else { thread_spawn(read_frames) };
    var memory_view = memory::View { keep_files: true, .. };
    defer memory::close_sources(memory_view);
    var collection = avec::Collection { .. };
    if listener < 0 { phases::finish(server.trace, "stdio_ready", started); }
    while !server.reader_done || server.running > 0 || server.searching > 0 || server.catalog_thread != 0 || server.discovering > 0 || server.opening > 0 {
        let timeout = if !server.reader_done && server.repeats.len > 0 { repeat_deadline(server, cat) } else { 60000 };
        let event, available = qget<agent::Event>(timeout);
        if !available { continue; }
        if listener >= 0 && event.kind < 0 { wire::manage(event, secret); continue; }
        if event.kind == agent::INPUT {
            if listener >= 0 { server.client = wire::begin(event.owner); }
            dispatch_with(server, cat, event.data, memory_view, collection);
            refresh_model(server, cat);
            if listener >= 0 { wire::finish(event.owner, server.client); }
        }
        else if event.kind == agent::MCP_RESULT { finish_peers(server, cat, event); refresh_model(server, cat); }
        else if event.kind == agent::MODEL_RESULT { discovered_model(server, cat, event); }
        else if event.kind == agent::HISTORY_RESULT { history_result(server, event); }
        else if event.kind == agent::BTW_RESULT { side_result(server, event); }
        else if event.kind == agent::SUGGESTION_RESULT { finish_suggestion(server, event); }
        else if event.kind == agent::TITLE_RESULT { finish_title(server, event, cat.sessions_dir); }
        else if event.kind == agent::EXTRACT_RESULT { finish_memory(server, event, cat.sessions_dir); }
        else if event.kind == agent::WORKTREE_RESULT { finish_worktree(server, event); }
        else if event.kind == agent::CATALOG_RESULT {
            thread_wait(server.catalog_thread);
            server.catalog_thread = 0;
            if event.owner == 1 { send_result(event.key, event.data); }
            else { failure(event.key, -32603, "Internal error", "session catalog could not be read"); }
        } else if event.kind == agent::STATUS_RESULT {
            thread_wait(server.status_threads[event.owner]);
            server.status_threads[event.owner] = 0;
            server.searching--;
            send_result(event.key, event.data);
        } else if event.kind == agent::SEARCH_RESULT {
            server.searching--;
            send_result(event.key, event.data);
        } else if event.kind == agent::CLOSED {
            if event.data.len > 0 { validate_eof(event.data); }
            server.reader_done = true;
            clear_side(server, -1);
            for job in server.suggestions { if job.thread != 0 { sync::cancel_token_cancel(job.cancel); } }
            for pending in server.groups { if pending.thread != 0 { sync::cancel_token_cancel(pending.cancel); } }
            for s, i in server.sessions {
                if s.active { cancel_active(server.sessions[i]); }
                for child in s.family.children { retention::cancel(child.gate, child.stop); }
            }
        } else if event.kind == agent::OVERSIZE {
            write_stderr("ACP frame exceeds 64 MiB\n");
            exit(2);
        } else { worker_event(server, cat, event); }
        // All prompt paths (including queued work) transfer ownership at
        // this event boundary before the next frame can be consumed.
        for start in server.starts {
            server.sessions[start.run.owner].thread = if start.media {
                thread_spawn(media_worker, copy(start.run), copy(start.job.text))
            } else { thread_spawn(agent::worker, copy(start.run), copy(start.job)) };
        }
        server.starts.clear();
    }
    thread_wait(reader);
    for s in server.sessions { breaker::dispose(s.circuit); }
    if server.search.id != 0 {
        channel::close(server.search);
        thread_wait(server.index_thread);
        channel::release(server.search);
    }
}

fn worker() { programs::worker(); }

// Start the persistent session runtime only once a WebSocket has upgraded.
// A disconnected transport has no effect on sessions or in-flight model work.
fn start(socket: i64, secret: const u8[:], model: const u8[:], effort: const u8[:], approve: bool) -> i32 {
    wire::enabled = true;
    qlimit<agent::Event>(128);
    let reader = thread_spawn(agentws::accept_loop, socket);
    loop {
        let event, available = qget<agent::Event>(60000);
        if !available { continue; }
        if event.kind == agent::CLOSED { thread_wait(reader); return 1; }
        wire::manage(event, secret);
        if event.kind == agentws::OPENED { break; }
    }
    var server = Server { default_yolo: approve, .. };
    var cat = config::Catalog { .. };
    if config::env_flag("ASTER_STRICT_ISOLATION") { config::enable_strict_isolation(cat); }
    var directory: u8[>..] = [];
    var resolved: u8[>..] = [];
    if !cwd(directory) || !realpath(directory, resolved) || resolved.len > 3800 {
        write_stderr("Invalid ACP working directory\n");
        return 1;
    }
    server.workspace.append(resolved[..]);
    server.state.append(config::join_path(resolved, ".aster")[..]);
    phases::prepare(server.trace);
    var overlays: u8[][>..] = [];
    // The persistent shell starts before a client selects a workspace.
    // Resolve only host configuration here, never the listener's checkout.
    config::load(cat, "", "", overlays);
    accounts::load(cat);
    config::select_default(cat);
    if model.len > 0 {
        cat.current = config::lookup(cat, model);
        if cat.current < 0 && cat.error.len == 0 { cat.error.append("Unknown launch model"); }
    }
    if effort.len > 0 {
        if !launch_option(server, "--reasoning-effort", effort) { write_stderr("Invalid reasoning effort\n"); return 1; }
    } else { server.effort = cat.effort; }
    if cat.error.len > 0 { write_stderr(str(cat.error[..], "\n")); return 1; }
    let home = store::product_home();
    if home.len > 0 && make_dir_all(home) {
        let file = config::join_path(home, "shell-agent.log");
        let kind = stat_kind(file, false);
        if kind == 0 || kind == 1 { append_file(file, "constructed in-process shell agent\n"); }
    }
    serve(server, cat, reader, secret);
    return 0;
}
