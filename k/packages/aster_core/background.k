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
const OBSERVE_ATTEMPTS = 3;
const OBSERVE_MS = 3200;
const RECOVERY_MS = 12800;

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
    joined: bool = false,
    exit_code: i64 = -1,
    tail: u8[..16384] = "",
    disposition: u8[..32] = "",
    failure: u8[..256] = "",
}

struct Entry {
    observation_entries: i64,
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
    attempts: i64 = 0,
    observed_from: i64 = 0,
    observed_to: i64 = 0,
    observation_timeout: bool = false,
    incomplete: bool = false,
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
    if !owned_child::start(child, process::command_line(entry.command), entry.workspace, process::environment_with_augmented_path(), "\n") {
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

thread_fn limit_observation(token: sync::CancelToken, budget: i64) {
    if !sync::cancel_token_wait_done(token, budget) { sync::cancel_token_cancel(token); }
}

// Cancellation terminates the command, not its final workspace read. All
// retries use the pre-command baseline. Recovery has its own bounded deadline.
fn observe_exit(before: const effects::Snapshot&, workspace: const u8[:], code: i64, count: i64, settled: bool, prior: i64 = 0) -> Chunk {
    let recovery = prior > 0;
    var token = sync::cancel_token_new();
    let budget: i64 = if recovery { RECOVERY_MS } else { OBSERVE_MS };
    let timer = thread_spawn(limit_observation, token, budget);
    defer {
        sync::cancel_token_mark_done(token);
        thread_wait(timer);
        sync::cancel_token_release(token);
    }
    var attempts = 0;
    var first = 0;
    var incomplete = true;
    var data: u8[>..] = [];
    for i in OBSERVE_ATTEMPTS {
        if i > 0 {
            sleep_ms(25 * i);
            if sync::cancel_token_is_canceled(token) { break; }
        }
        attempts++;
        var after = effects::Snapshot { entry_limit: before.entry_limit, .. };
        first = clock_ns();
        effects::capture(after, workspace, token);
        var changed = false;
        let delta = effects::delta(before, after, changed);
        var nodes: json::Node[>..] = [];
        var strings: u8[>..] = [];
        let result, issue = json::parse(delta, nodes, strings);
        incomplete = issue.len > 0 || value::text(result, "completeness") != "complete";
        data.clear();
        data.append(delta[..]);
        if recovery || !incomplete || sync::cancel_token_is_canceled(token) || before.partial || value::flag(result, "budget_exceeded") { break; }
    }
    let expired = sync::cancel_token_is_canceled(token);
    return Chunk { stream: 0, code: code, count: count, settled: release_proven(code, settled), attempts: attempts + prior,
        observed_from: first, observed_to: clock_ns(),
        observation_timeout: expired, incomplete: incomplete || expired, text: data[..] };
}

fn release_proven(code: i64, settled: bool) -> bool {
    return settled && (code >= 0 || code == process::TIMED_OUT || code == process::CANCELLED || code == process::OUTPUT_LIMIT);
}

fn recoverable_observation_failure(message: const u8[:]) -> bool {
    return starts_with(message, "Background workspace observation is incomplete");
}

fn observation_status(chunk: const Chunk&) -> const u8[:] {
    return if !chunk.settled || chunk.incomplete { "unresolved" } else { "complete" };
}

fn observation_reason(chunk: const Chunk&) -> const u8[:] {
    if !chunk.settled { return "background_process_unsettled"; }
    if chunk.incomplete { return "background_observation_incomplete"; }
    return "";
}

fn observe_settled(before: const effects::Snapshot&, entry: const Entry&, status: i64, count: i64, settled: bool) -> Chunk {
    let terminal = observe_exit(before, entry.workspace, status, count, settled);
    if terminal.incomplete && settled && status >= 0 && !before.partial &&
       (terminal.attempts == OBSERVE_ATTEMPTS || terminal.observation_timeout) &&
       !sync::cancel_token_is_canceled(entry.parent) {
        let prior_attempts = terminal.attempts;
        let notice = str("{\"sessionUpdate\":\"retry_state\",\"type\":\"retrying\",\"attempt\":1,\"maxRetries\":1,",
            "\"reason\":\"Retrying background workspace observation\",\"observation_attempts\":", prior_attempts, "}");
        agent::post(agent::Event { kind: agent::NOTICE, owner: entry.owner, data: notice[..], .. });
        sleep_ms(150);
        return observe_exit(before, entry.workspace, status, count, settled, prior_attempts);
    }
    return terminal;
}

thread_fn monitor(entry: Entry, job: Job) {
    var parent = entry.parent;
    defer sync::cancel_token_release(parent);
    var before = effects::Snapshot { entry_limit: entry.observation_entries, .. };
    effects::capture(before, entry.workspace, entry.parent);
    var count = 0;
    var settled = false;
    let status = supervise(entry, job, count, settled);
    let terminal = observe_settled(before, entry, status, count, settled);
    publish(job, terminal);
    channel::close(job.out);
    let disposition = if !terminal.settled { "unknown" } else if status == process::TIMED_OUT { "timed_out" }
        else if status == process::CANCELLED { "cancelled" } else if status >= 0 { "completed" } else { "failed" };
    let result = if !terminal.settled { "error" } else if terminal.incomplete { "unresolved" } else if status == 0 { "completed" }
        else if status == process::CANCELLED { "stopped" } else { "error" };
    let observation = observation_status(terminal);
    let reason = observation_reason(terminal);
    let code = if status >= 0 { str(status) } else { str("null") };
    let update = str("{\"sessionUpdate\":\"subagent_finished\",\"subagent_id\":\"", job.uid[..],
        "\",\"child_session_id\":\"", job.uid[..], "\",\"status\":\"", result, "\",\"exitCode\":", code[..],
        ",\"disposition\":\"", disposition, "\",\"duration_ms\":", max(0, time_ns() / 1000000 - entry.started),
        ",\"tool_calls\":0,\"turns\":0,\"tokens_used\":0,\"will_wake\":false,\"output\":\"",
        if reason.len > 0 { reason } else { disposition }, "\",\"observation_status\":\"", observation,
        "\",\"reason_code\":\"", if reason.len > 0 { reason } else { "none" },
        "\",\"observation_attempts\":", terminal.attempts, ",\"observation_timed_out\":", terminal.observation_timeout, "}");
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
        let observation = observation_status(chunk);
        let reason = observation_reason(chunk);
        let code = if chunk.code < 0 { str("null") } else { str(chunk.code) };
        job.disposition.append(status);
        job.done = true;
        job.exit_code = chunk.code;
        if job.failure.len == 0 {
            if !chunk.settled || chunk.code == process::OUTPUT_LIMIT {
                format(job.failure, "Background process release or exit code is unproved (task ", job.uid[..], ")");
            } else if chunk.incomplete {
                format(job.failure, "Background workspace observation is incomplete (task ", job.uid[..], ", attempts ", chunk.attempts, ")");
            }
        }
        format(data, ",\"event\":\"exited\",\"line\":\"", status, "\",\"exit_code\":", code[..],
            ",\"disposition\":\"", status, "\",\"timed_out\":", timeout, ",\"cancelled\":", cancelled,
            ",\"process_settlement_basis\":\"", basis, "\",\"process_settled\":", chunk.settled, ",\"execution_future_released\":true",
            ",\"output_facts_retained\":true,\"output_observed_bytes\":", chunk.count, ",\"output_complete\":", chunk.code >= 0,
            ",\"observation_attempts\":", chunk.attempts, ",\"observation_timed_out\":", chunk.observation_timeout,
            ",\"observed_from_ns\":", chunk.observed_from, ",\"observed_to_ns\":", chunk.observed_to,
            ",\"observation_status\":\"", observation, "\",\"reason_code\":\"", if reason.len > 0 { reason } else { "none" }, "\"",
            ",\"observation_incomplete\":", chunk.incomplete, ",\"effects\":", chunk.text, "}");
        if log.background.len != 0 { log.background.push(','); }
        json::format_string(log.background, key);
    }
    if effects::append(log, "background.output", key, "", data) { return true; }
    job.failure.clear();
    job.failure.append(effects::UNAVAILABLE);
    return false;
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

fn finish_status(active: Job[>..]&, log: effects::Journal&, error: u8[>..]&, unresolved: bool&) -> bool {
    var ok = true;
    unresolved = false;
    for job in active { if !job.done && !job.joined { sync::cancel_token_cancel(job.stop); } }
    for j in active.len {
        let job: Job& = active[j];
        if !job.joined {
            thread_wait(job.thread);
            job.joined = true;
            if (!drain(job, log) || !job.done) && job.failure.len == 0 {
                format(job.failure, "Background terminal evidence is missing (task ", job.uid[..], ")");
            }
            sync::cancel_token_release(job.stop);
            channel::close(job.extend);
            channel::release(job.extend);
            channel::release(job.out);
        }
        if job.failure.len > 0 {
            if recoverable_observation_failure(job.failure[..]) {
                unresolved = true;
            } else if ok {
                ok = false;
                error.clear();
                error.append(job.failure[..]);
            }
        }
    }
    return ok;
}

fn finish(active: Job[>..]&, log: effects::Journal&, error: u8[>..]&) -> bool {
    var unresolved = false;
    return finish_status(active, log, error, unresolved);
}

fn handle(active: Job[>..]&, log: effects::Journal&, run: const agent::Run&, args: json::Node?, out: u8[>..]&, exit_code: i64&) -> bool {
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
        let uid = store::unique();
        let binding = str("{\"event\":\"started\",\"task_id\":\"", uid[..], "\",\"source_run\":", value::quoted(log.run_id)[..], "}");
        if log.pending.len >= 4096 || !effects::append(log, "background.output", str("bg:", uid[..], ":start"), "", binding) {
            out.append(effects::UNAVAILABLE); return false;
        }
        var job = Job { timeout: duration, stop: sync::cancel_token_new(), out: channel::open_bytes(64, 2097152), extend: channel::open<i64>(8), .. };
        job.uid.append(uid[..]);
        job.name.append(name);
        let entry = Entry { observation_entries: run.observation_entries, owner: run.owner, workspace: run.workspace, command: command, parent: sync::cancel_token_clone(run.cancel), started: time_ns() / 1000000 };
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
    if job.done && job.exit_code >= 0 { exit_code = job.exit_code; }
    if job.failure.len > 0 {
        out.append(job.failure[..]);
        return recoverable_observation_failure(job.failure[..]);
    }
    if job.done && job.exit_code > 0 {
        format(out, name, " failed (exit status ", job.exit_code, ")\n", job.tail[..]);
        return false;
    }
    format(out, name, " ", if job.done { job.disposition[..] } else { "running" }, "\n", job.tail[..]);
    return true;
}
