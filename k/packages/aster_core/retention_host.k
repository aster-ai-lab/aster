// Retention runs after the turn commit, independently of the next prompt.
// Tickets for a session serialize by waiting on their predecessor's completion.
namespace retention_host;
import std;
import json;
import sync;
import channel;
import .agent;
import .config;
import .retention;
import .task_view;
import .memory_store;
import .store;
import .value;

struct Slot {
    owner: i64 = -1,
    epoch: i64 = 0,
    thread: i64 = -1,
    serial: i64 = 0,
    gate: sync::AtomicI64 = sync::AtomicI64 { .. },
    cancel: sync::CancelToken = sync::CancelToken { .. },
    done: sync::CancelToken = sync::CancelToken { .. },
    start: i64 = 0,
    session: u8[..128] = "",
    uid: u8[..128] = "",
}

thread_fn expire_memory(token: sync::CancelToken, done: sync::CancelToken, gate: sync::AtomicI64) {
    if !sync::cancel_token_wait_done(done, 30000) { retention::cancel(gate, token); }
}

thread_fn extract_memory(slot: i64, run: agent::Run, prompt: u8[], answer: u8[], previous: sync::CancelToken, done: sync::CancelToken, gate: sync::AtomicI64) {
    let timer = thread_spawn(expire_memory, run.cancel, done, gate);
    if sync::cancel_token_valid(previous) {
        while !sync::cancel_token_wait_done(previous, 100) {}
        sync::cancel_token_release(previous);
    }
    var totals = agent::Usage { .. };
    let stored = if sync::cancel_token_is_canceled(run.cancel) { retention::CANCELLED } else { retention::extract(run, prompt, answer, gate, totals) };
    sync::atomic_i64_cas(gate, 0, 1);
    sync::cancel_token_mark_done(done);
    thread_wait(timer);
    let stopped = sync::atomic_i64_load(gate) == 2;
    let status = if stopped { "stopped" } else if stored < 0 { "error" } else { "completed" };
    let summary = if stopped { str("Memory extraction cancelled") } else if stored < 0 { str("Could not complete memory extraction") }
        else { str("Retained ", stored, " memories") };
    agent::post(agent::Event { kind: agent::EXTRACT_RESULT, owner: slot, key: status, data: summary[..], usage: totals,
        retention_error: if stopped { retention::CANCELLED } else { min(stored, 0) }, .. });
}

fn start(queue: Slot[16]&, serial: i64&, views: taskview::State[>..]&, run: agent::Run&, epoch: i64, event: const agent::Event&) -> bool {
    var newest = -1;
    var slot = -1;
    for job, i in queue {
        if job.thread < 0 { slot = i; }
        else if job.session[..] == run.session[..] && (newest < 0 || queue[newest].serial < job.serial) { newest = i; }
    }
    let uid = str("memory-", store::unique()[..]);
    let start = time_ns() / 1000000;
    let notice = str("{\"sessionUpdate\":\"subagent_spawned\",\"subagent_id\":", value::quoted(uid)[..],
        ",\"subagent_type\":\"memory_extraction\",\"description\":\"Memory extraction\",\"startedAt\":", start, "}");
    taskview::observe(views, run.session, notice);
    if slot < 0 {
        taskview::observe(views, run.session, str("{\"sessionUpdate\":\"subagent_finished\",\"subagent_id\":",
            value::quoted(uid)[..], ",\"status\":\"error\",\"error\":\"Memory queue is full\"}"));
        return false;
    }
    var job = Slot { owner: event.owner, epoch: epoch, serial: serial, gate: sync::atomic_i64_new(), cancel: sync::cancel_token_new(), done: sync::cancel_token_new(), start: start, .. };
    serial++;
    job.session.append(run.session[..]);
    job.uid.append(uid[..]);
    let previous = if newest < 0 { sync::cancel_token_none() } else { sync::cancel_token_clone(queue[newest].done) };
    run.cancel = job.cancel;
    run.recalled.append(event.retention_related[..]);
    if run.model.max_output <= 0 || run.model.max_output > 2048 { run.model.max_output = 2048; }
    for level in split("none minimal low", ' ') {
        if config::supports(run.model.control, level) { run.effort.append(level); break; }
    }
    job.thread = thread_spawn(extract_memory, slot, copy(run), event.retention_prompt[..], event.retention_answer[..], previous, job.done, job.gate);
    queue[slot] = job;
    return true;
}

fn finish(queue: Slot[16]&, views: taskview::State[>..]&, event: const agent::Event&) {
    var job = queue[event.owner];
    thread_wait(job.thread);
    sync::atomic_i64_free(job.gate);
    sync::cancel_token_release(job.cancel);
    sync::cancel_token_release(job.done);
    let end = str("{\"sessionUpdate\":\"subagent_finished\",\"subagent_id\":", value::quoted(job.uid)[..],
        ",\"status\":", value::quoted(event.key)[..], ",\"output\":", value::quoted(event.data)[..],
        ",\"duration_ms\":", max(0, time_ns() / 1000000 - job.start), "}");
    taskview::observe(views, job.session, end);
    queue[event.owner] = Slot { .. };
}
