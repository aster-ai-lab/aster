// Jobs are owned by one Run. The supervisor owns the process group. The
// original session writer alone commits output and terminal receipts.
namespace jobs;
import std;
import aster_os;
import os;
import json;
import sync;
import channel;
import .turn;
import .process;
import .effect_workspace;
import .effect_log;

const MAX_ACTIVE = 8;
const BYTE_CAP = 1048576;
const LIMIT_MS = 28800000;

struct Job {
    uid: u8[..128] = "",
    name: u8[..128] = "",
    timeout: i64,
    stop: sync::CancelToken,
    out: channel::ByteChannel,
    extend: channel::Channel<i64>,
    thread: i64 = 0,
    sequence: i64 = 0,
    done: bool = false,
    tail: u8[..16384] = "",
    disposition: u8[..32] = "",
}

struct Entry {
    owner: i64,
    workspace: u8[..4096],
    command: u8[],
    parent: sync::CancelToken,
    started: i64,
}

struct Chunk {
    stream: i64,
    code: i64 = -1,
    count: i64 = 0,
    settled: bool = false,
    changed: bool = false,
    text: u8[] = "",
}

fn publish(job: const Job&, chunk: const Chunk&) -> bool {
    let frame = to_bytes([copy(chunk)]);
    return channel::try_send(job.out, frame) == 1;
}

fn supervise(entry: const Entry&, job: const Job&, observed: i64&, settled: bool&) -> i64 {
    if sync::cancel_token_is_canceled(entry.parent) || sync::cancel_token_is_canceled(job.stop) {
        settled = true;
        return process::CANCELLED;
    }
    var child = owned_child::Handle { .. };
    if !owned_child::start(child, process::command_line(entry.command), entry.workspace, process::environment(), "\n") {
        settled = true; return -1;
    }
    defer { owned_child::close(child); }
    let began = clock_ns();
    var lifetime = job.timeout;
    var stdout: u8[>..] = [];
    var stderr: u8[>..] = [];
    var failed = 0;
    loop {
        let mask = owned_child::poll(child, "\n", 20);
        let increment, got = channel::try_recv<i64>(job.extend);
        if got == 1 { lifetime = min(LIMIT_MS, lifetime + increment); }
        if mask < 0 { failed = -1; }
        else if sync::cancel_token_is_canceled(entry.parent) || sync::cancel_token_is_canceled(job.stop) { failed = process::CANCELLED; }
        else if (clock_ns() - began) / 1000000 >= lifetime { failed = process::TIMED_OUT; }
        if failed != 0 { break; }
        let a = owned_child::read_stream(child, false, stdout, 16384);
        let b = owned_child::read_stream(child, true, stderr, 16384);
        if a == -1 || b == -1 { failed = -1; break; }
        observed += max(0, a) + max(0, b);
        if observed > BYTE_CAP { failed = process::OUTPUT_LIMIT; break; }
        // Reserve a terminal frame even when the caller is blocked on HTTP.
        if channel::len(job.out) < 60 {
            if stdout.len > 0 && publish(job, Chunk { stream: 1, text: stdout[..], .. }) { stdout.clear(); }
            if stderr.len > 0 && publish(job, Chunk { stream: 2, text: stderr[..], .. }) { stderr.clear(); }
        }
        if mask & 4 != 0 && a <= 0 && b <= 0 { break; }
    }
    if stdout.len > 0 { publish(job, Chunk { stream: 1, text: stdout[..], .. }); }
    if stderr.len > 0 { publish(job, Chunk { stream: 2, text: stderr[..], .. }); }
    if failed != 0 {
        settled = owned_child::stop(child);
        return failed;
    }
    let status = owned_child::wait(child);
    settled = status >= 0;
    return status;
}

thread_fn monitor(entry: Entry, job: Job) {
    var parent = entry.parent;
    defer sync::cancel_token_release(parent);
    var before = effects::Snapshot { .. };
    var after = effects::Snapshot { .. };
    effects::capture(before, entry.workspace, entry.parent);
    var count = 0;
    var settled = false;
    let status = supervise(entry, job, count, settled);
    effects::capture(after, entry.workspace, entry.parent);
    var changed = false;
    let delta = effects::delta(before, after, changed);
    publish(job, Chunk { stream: 0, code: status, count: count, settled: settled, changed: changed, text: delta[..] });
    channel::close(job.out);
    let disposition = if !settled { "unknown" } else if status == process::TIMED_OUT { "timed_out" }
        else if status == process::CANCELLED { "cancelled" } else if status >= 0 { "completed" } else { "failed" };
    let result = if status == 0 && settled { "completed" } else if status == process::CANCELLED { "stopped" } else { "error" };
    let code = if status >= 0 { str(status) } else { str("null") };
    let update = str("{\"sessionUpdate\":\"subagent_finished\",\"subagent_id\":\"", job.uid[..],
        "\",\"child_session_id\":\"", job.uid[..], "\",\"status\":\"", result, "\",\"exitCode\":", code[..],
        ",\"disposition\":\"", disposition, "\",\"duration_ms\":", max(0, time_ns() / 1000000 - entry.started),
        ",\"tool_calls\":0,\"turns\":0,\"tokens_used\":0,\"will_wake\":false,\"output\":\"", disposition, "\"}");
    agent::post(agent::Event { kind: agent::JOB_END, owner: entry.owner, key: job.uid[..], data: update[..], .. });
}

fn record(job: Job&, chunk: const Chunk&, log: effects::Journal&) -> bool {
    let key = str("bg:", job.uid[..], ":", job.sequence);
    job.sequence++;
    var data = str("{\"name\":", value::quoted(job.name)[..], ",\"task_id\":\"", job.uid[..], "\",\"source_run\":", value::quoted(log.run_id)[..], ",\"run\":", value::quoted(log.run_id)[..]);
    if chunk.stream > 0 {
        var text: u8[>..] = [];
        each_utf8(chunk.text) { cp => push_utf8(text, cp); }
        let tail = str(job.tail[..], text[..]);
        var start = max(0, tail.len - job.tail.cap);
        while start < tail.len && tail[start] & 192 == 128 { start++; }
        job.tail.clear();
        job.tail.append(tail[start..]);
        format(data, ",\"stream\":\"", if chunk.stream == 1 { "stdout" } else { "stderr" }, "\",\"line\":", value::quoted(text)[..], "}");
    } else {
        let timeout = chunk.code == process::TIMED_OUT;
        let cancelled = chunk.code == process::CANCELLED;
        let basis = if !chunk.settled { "unproven" } else if timeout || cancelled { "backend_drop_contract" } else { "execution_returned" };
        let status = if !chunk.settled { "unknown" } else if timeout { "timed_out" } else if cancelled { "cancelled" } else if chunk.code >= 0 { "completed" } else { "failed" };
        let code = if chunk.code < 0 { str("null") } else { str(chunk.code) };
        job.disposition.append(status);
        job.done = true;
        log.changed = log.changed || chunk.changed;
        format(data, ",\"event\":\"exited\",\"line\":\"", status, "\",\"exit_code\":", code[..],
            ",\"disposition\":\"", status, "\",\"timed_out\":", timeout, ",\"cancelled\":", cancelled,
            ",\"process_settlement_basis\":\"", basis, "\",\"process_settled\":", chunk.settled, ",\"execution_future_released\":true",
            ",\"output_facts_retained\":true,\"output_observed_bytes\":", chunk.count, ",\"output_complete\":", chunk.code >= 0,
            ",\"observation_incomplete\":", find(chunk.text, "\"completeness\":\"incomplete\"") >= 0, ",\"effects\":", chunk.text, "}");
        if log.background.len != 0 { log.background.push(','); }
        json::format_string(log.background, key);
    }
    return effects::append(log, "background.output", key, "", data);
}

fn drain(job: Job&, log: effects::Journal&) -> bool {
    while !job.done {
        var bytes: u8[>..] = [];
        let received = channel::try_recv(job.out, bytes);
        if received < 0 { return false; }
        if received == 0 { return true; }
        let chunks, ok = from_bytes<Chunk[>..]>(bytes);
        if !ok || chunks.len != 1 { return false; }
        for chunk in chunks { if !record(job, chunk, log) { return false; } }
    }
    return true;
}

fn finish(active: Job[>..]&, log: effects::Journal&) -> bool {
    var ok = true;
    for job in active { if !job.done { sync::cancel_token_cancel(job.stop); } }
    for j in active.len {
        let job: Job& = active[j];
        thread_wait(job.thread);
        if !drain(job, log) || !job.done { ok = false; }
        sync::cancel_token_release(job.stop);
        channel::close(job.extend);
        channel::release(job.extend);
        channel::release(job.out);
    }
    return ok;
}

fn handle(active: Job[>..]&, log: effects::Journal&, run: const agent::Run&, args: json::Node?, out: u8[>..]&) -> bool {
    let action = value::text(args, "action");
    let name = trim(value::text(args, "name"));
    if name.len == 0 || name.len > 128 || !config::clean(name) { out.append("Invalid background task name"); return false; }
    var index = -1;
    var running = 0;
    for old, i in active {
        if old.name[..] == name { index = i; }
        if !old.done { running++; }
    }
    let duration = value::number(args, "execution_timeout_ms", 3600000);
    if duration < 1000 || duration > LIMIT_MS { out.append("Invalid task lifetime"); return false; }
    if action == "start" {
        let command = value::text(args, "command");
        if command.len == 0 || command.len > 65536 || contains(command, 0) { out.append("Invalid command"); return false; }
        if index >= 0 || running >= MAX_ACTIVE || active.len >= 64 { out.append("Duplicate task name or task limit reached"); return false; }
        var job = Job { timeout: duration, stop: sync::cancel_token_new(), out: channel::open_bytes(64, 2097152), extend: channel::open<i64>(8), .. };
        job.uid.append(store::unique()[..]);
        job.name.append(name);
        let entry = Entry { owner: run.owner, workspace: run.workspace, command: command, parent: sync::cancel_token_clone(run.cancel), started: time_ns() / 1000000 };
        let started = str("{\"sessionUpdate\":\"subagent_spawned\",\"subagent_id\":\"", job.uid[..],
            "\",\"parent_session_id\":\"", run.session[..], "\",\"child_session_id\":\"", job.uid[..],
            "\",\"subagent_type\":\"local_bash\",\"description\":", value::quoted(name)[..],
            ",\"command\":", value::quoted(command)[..], ",\"startedAt\":", entry.started, "}");
        agent::post(agent::Event { kind: agent::JOB_START, owner: run.owner, token: sync::cancel_token_clone(job.stop), key: job.uid[..], data: started[..], .. });
        job.thread = thread_spawn(monitor, copy(entry), job);
        active.push(job);
        format(out, "Background task ", name, " started. Task id ", job.uid[..]);
        return true;
    }
    if index < 0 { out.append("Unknown task in this run"); return false; }
    let job: Job& = active[index];
    if action == "stop" { sync::cancel_token_cancel(job.stop); }
    else if action == "extend" {
        if job.done || duration > LIMIT_MS - job.timeout || channel::try_send(job.extend, duration) != 1 { out.append("Cannot extend task"); return false; }
        job.timeout += duration;
        format(out, "Task lifetime extended to ", job.timeout, " ms");
        return true;
    } else if action != "tail" { out.append("Invalid background action"); return false; }
    let needle = value::text(args, "wait_for");
    let wait = clamp(value::number(args, "timeout_ms", 5000), 0, 30000);
    let start = clock_ns();
    let previous = job.sequence;
    while !job.done {
        if !drain(job, log) { out.append(effects::UNAVAILABLE); return false; }
        if job.done || sync::cancel_token_is_canceled(run.cancel) { break; }
        if action != "stop" && ((needle.len == 0 && job.sequence > previous) ||
           (needle.len > 0 && find(job.tail[..], needle) >= 0) || (clock_ns() - start) / 1000000 >= wait) { break; }
        sleep_ms(10);
    }
    format(out, name, " ", if job.done { job.disposition[..] } else { "running" }, "\n", job.tail[..]);
    return true;
}
