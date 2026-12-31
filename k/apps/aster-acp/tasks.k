import std;
import sync;
import channel;
import json;
import aster_core;
import .protocol;
import .repeats;
import .workflow_runs;

fn stop_job(server: Server&, index: i64, uid: const u8[:], extraction: bool) -> bool {
    let s: Session& = server.sessions[index];
    let at = taskview::index(server.task_views, s.id, uid);
    if at < 0 || server.task_views[at].finished > 0 { return false; }
    if taskhost::cancel_task(s.family, s.active, uid) {
        if server.task_views[at].child.len > 0 { server.task_views[at].cancelled = true; }
        return true;
    }
    if extraction {
        for ticket in server.extraction {
            if ticket.thread >= 0 && ticket.session[..] == s.id[..] && ticket.uid[..] == uid {
                return retention::cancel(ticket.gate, ticket.cancel);
            }
        }
    }
    return false;
}

fn tasks_request(server: Server&, index: i64, id: const u8[:], method: const u8[:], params: json::Node?) {
    let stop = method == "_aster/session/background-tasks/stop/v1";
    let cancel = method == "_aster/subagent/cancel";
    let fields = if cancel { " sessionId subagentId " } else if stop { " schema sessionId taskId " } else { " schema sessionId " };
    if index < 0 || !value::fields(params, fields) || (!cancel && value::text(params, "schema") != taskview::SCHEMA) {
        invalid(id, "Invalid session, schema or task parameters");
        return;
    }
    let s: Session& = server.sessions[index];
    if !stop && !cancel { send_result(id, taskview::render(server.task_views, s.id)); return; }
    let uid = value::text(params, if cancel { "subagentId" } else { "taskId" });
    if trim(uid).len == 0 || uid.len > 4096 { invalid(id, "Invalid task identity"); return; }
    let cancelled = stop_job(server, index, uid, stop);
    if stop { send_result(id, if cancelled { "true" } else { "false" }); return; }
    let at = taskview::index(server.task_views, s.id, uid);
    let running = at >= 0 && server.task_views[at].finished == 0;
    if !cancelled && running { failure(id, -32603, "Task is still running but the cancellation handle is unavailable"); return; }
    let outcome = if cancelled { str("""{"kind":"cancelled"}""") } else if at < 0 { str("""{"kind":"not_found"}""") }
        else { str("{\"kind\":\"already_finished\",\"status\":\"", taskview::terminal_status(server.task_views[at].status), "\"}") };
    send_result(id, str("{\"result\":{\"subagentId\":", value::quoted(uid)[..], ",\"cancelled\":", cancelled,
        ",\"outcome\":", outcome[..], "},\"error\":null}"));
}

fn start_shell(server: Server&, event: const agent::Event&) {
    let s: Session& = server.sessions[event.owner];
    if taskhost::start_shell(s.family, server.task_views, s.id, event) { update(s, event.data, "", true); }
}

fn control_child(server: Server&, event: const agent::Event&) {
    let s: Session& = server.sessions[event.owner];
    taskhost::control(s.family, server.task_views, s.id, s.active, event);
}

fn start_child(server: Server&, cat: const config::Catalog&, event: const agent::Event&) {
    let s: Session& = server.sessions[event.owner];
    if !s.active || server.reader_done {
        agent::settle(event.mailbox, false, "Task cancelled before launch.");
        return;
    }
    // Reconstruct the selected model locally. No provider secret is copied
    // to the task queue, lifecycle records or child completion messages.
    let selected = cat.models[s.model];
    var run = agent::Run { owner: event.owner, session: s.id, workspace: s.workspace, client_workspace: s.client_workspace,
        root: s.state, directory: s.directory, model: selected, provider: cat.providers[selected.provider],
        role: s.role, mode: s.mode, cancel: s.cancel, replies: channel::ByteChannel { id: 0 },
        unattended: server.unattended, english_ui: server.client.english_ui, reply_language: s.language,
        observation_entries: cat.observation_entries, effort: s.effort, search: if s.source_review { channel::Channel<agent::SearchJob> { id: 0 } } else { server.search },
        denies: s.denies, allows: s.allows, profiles: workers::select(server.worker_definitions, event.owner)[..], .. };
    run.host.selection = s.host.selection;
    run.host.disable_web_search = s.host.disable_web_search;
    var spawn: u8[>..] = [];
    if !taskhost::start(s.family, s.epoch, run, event, spawn) { return; }
    taskview::observe(server.task_views, s.id, spawn);
    update(s, spawn, "", true);
    server.running++;
}

fn child_event(server: Server&, event: const agent::Event&, cat: const config::Catalog&) {
    let s: Session& = server.sessions[event.owner];
    var index = -1;
    for slot, i in s.family.children { if event.key == slot.uid[..] { index = i; break; } }
    if index < 0 && (event.kind != agent::CHILD_PROGRESS || !s.active || s.family.child_id[..] != event.key) { return; }
    let current = index < 0 || s.family.children[index].epoch == s.epoch;
    if event.kind == agent::CHILD_TOOL {
        update(s, event.data, "", false, current);
        return;
    }
    taskview::observe(server.task_views, s.id, event.data);
    update(s, event.data, "", true, current, event.kind == agent::CHILD_PROGRESS && index >= 0 && s.family.children[index].detached);
    if event.kind == agent::CHILD_PROGRESS { return; }
    repeat_finished(server, event);
    if taskhost::finish(s.family, index, event) {
        if server.unattended { agent::accumulate(s.usage, event.usage); }
        else { background_usage(s, cat.sessions_dir, event.usage); }
    }
    server.running--;
    workflow_finished(server, cat, event);
}
