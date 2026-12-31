namespace taskhost;
import std;
import sync;
import channel;
import json;
import .agent;
import .retention;
import .task_view;
import .task_batch;
import .delegation;
import .effect_run;
import .value;
import .worker_profiles;
import .policy;

struct ActiveTask {
    uid: u8[..128] = "",
    name: u8[..128] = "",
    stop: sync::CancelToken = sync::CancelToken { .. },
}

struct ActiveChild {
    uid: u8[..128],
    signature: u8[..64] = "",
    epoch: i64,
    detached: bool,
    mailbox: channel::ByteChannel,
    gate: sync::AtomicI64,
    stop: sync::CancelToken,
    thread: i64 = 0,
}

struct Family {
    tasks: ActiveTask[..8] = [],
    children: ActiveChild[..32] = [],
    child: sync::CancelToken = sync::CancelToken { .. },
    child_id: u8[..128] = "",
}

fn cancel_task(s: Family&, active: bool, uid: const u8[:]) -> bool {
    for job in s.children {
        if job.uid[..] == uid { return retention::cancel(job.gate, job.stop); }
    }
    if !active { return false; }
    if uid == s.child_id[..] && sync::cancel_token_valid(s.child) {
        sync::cancel_token_cancel(s.child);
        return true;
    }
    for job in s.tasks {
        if uid == job.uid[..] && sync::cancel_token_valid(job.stop) {
            sync::cancel_token_cancel(job.stop);
            return true;
        }
    }
    return false;
}

fn cancel_turn(session: Family&, epoch: i64) {
    if sync::cancel_token_valid(session.child) { sync::cancel_token_cancel(session.child); }
    for child in session.children {
        if child.epoch == epoch { retention::cancel(child.gate, child.stop); }
    }
}

fn observe(s: Family&, parent: sync::CancelToken, event: const agent::Event&) {
    if event.kind == agent::CHILD_START {
        if sync::cancel_token_valid(s.child) { sync::cancel_token_release(s.child); }
        s.child = event.token;
        s.child_id.clear();
        s.child_id.append(event.key);
        if sync::cancel_token_is_canceled(parent) { sync::cancel_token_cancel(s.child); }
    }
    if event.kind == agent::CHILD_END {
        if sync::cancel_token_valid(s.child) { sync::cancel_token_release(s.child); }
        s.child = sync::CancelToken { .. };
        s.child_id.clear();
    }
}

fn start_shell(s: Family&, views: taskview::State[>..]&, sid: const u8[:], event: const agent::Event&) -> bool {
    var slot = ActiveTask { stop: event.token, .. };
    taskview::observe(views, sid, event.data);
    let at = taskview::index(views, sid, event.key);
    if s.tasks.len >= s.tasks.cap || at < 0 || views[at].name.len > slot.name.cap || event.key.len > slot.uid.cap {
        sync::cancel_token_cancel(slot.stop);
        sync::cancel_token_release(slot.stop);
        return false;
    }
    slot.uid.append(event.key);
    slot.name.append(views[at].name[..]);
    s.tasks.push(slot);
    return true;
}

fn finish_shell(s: Family&, uid: const u8[:]) {
    for i in s.tasks.len {
        if s.tasks[i].uid[..] == uid {
            sync::cancel_token_release(s.tasks[i].stop);
            if i + 1 < s.tasks.len { s.tasks[i] = s.tasks[s.tasks.len - 1]; }
            s.tasks.pop();
            break;
        }
    }
}

// Task ID resolution and cancellation execute on the same event loop as
// session lifecycle changes. A name cannot be rebound between these steps.
fn control(s: Family&, views: taskview::State[>..]&, sid: const u8[:], active: bool, event: const agent::Event&) {
    let at = taskview::resolve(views, sid, event.key);
    var answer: u8[>..] = [];
    if at == -2 { answer.append("!\nAmbiguous child task description. Use the exact task_id."); }
    else if at < 0 { answer.append("!\nUnknown child task in this session."); }
    else {
        let row: taskview::State& = views[at];
        if event.turns == 1 {
            let requested = row.finished == 0 && !row.cancelled && cancel_task(s, active, row.task);
            if requested { row.cancelled = true; }
            format(answer, ".\n{\"cancellation_requested\":", requested, ",\"task\":", taskview::snapshot(row)[..], "}");
        } else {
            format(answer, if row.finished == 0 && !row.cancelled { row.task[..] } else { "." }, "\n", taskview::snapshot(row)[..]);
        }
    }
    if channel::try_send(event.mailbox, answer) != 1 { channel::close(event.mailbox); }
}

// A child receives a fresh cancellation token. The caller supplies a
// model bound locally to its session, never credentials from the queue.
fn start(s: Family&, epoch: i64, run: agent::Run&, event: const agent::Event&, spawn: u8[>..]&) -> bool {
    let detached = !sync::cancel_token_valid(event.token);
    if sync::cancel_token_is_canceled(run.cancel) ||
        (!detached && sync::cancel_token_is_canceled(event.token)) {
        agent::settle(event.mailbox, false, "Task cancelled before launch.");
        return false;
    }
    if s.children.len == s.children.cap || event.metadata.len != 64 {
        agent::settle(event.mailbox, false, "Too many active children.");
        return false;
    }
    for active in s.children {
        if active.signature[..] == event.metadata {
            agent::settle(event.mailbox, false, str("Identical task is already running. Use get_task_output with task_id ", active.uid[..]));
            return false;
        }
    }
    var nodes: json::Node[>..] = [];
    var text: u8[>..] = [];
    let task, problem = json::parse(event.data, nodes, text);
    if problem.len > 0 || detached != value::flag(task, "background") {
        agent::settle(event.mailbox, false, "Invalid child request.");
        return false;
    }
    let name = value::text(task, "agent");
    let profile = workers::index(run.profiles, name, true);
    var limited = false;
    var rules: u8[>..] = [];
    var steps = value::number(task, "max_steps", 8);
    var verification = name == "verification";
    var implementation = name == "general";
    if profile >= 0 {
        let spec = run.profiles[profile];
        let ceiling = workers::limit(spec);
        steps = if json::member(task, "max_steps") { min(ceiling, steps) } else { ceiling };
        if spec.prompt.len > 0 { run.role = spec.prompt; }
        else { run.role.append(spec.description[..]); }
        if spec.denies.len > 0 {
            if run.denies.len + spec.denies.len + 1 > run.denies.cap {
                agent::settle(event.mailbox, false, "Worker permissions exceed the session limit.");
                return false;
            }
            if run.denies.len > 0 { run.denies.push('\n'); }
            run.denies.append(spec.denies[..]);
        }
        verification = spec.kind == workers::VERIFIER;
        implementation = spec.kind == workers::IMPLEMENTER || spec.kind == workers::CUSTOM;
        limited = spec.kind == workers::CUSTOM || spec.permissions.len > 0;
        rules.append(spec.permissions[..]);
    }
    run.cancel = sync::cancel_token_new();
    let files = policy::worker_files(implementation, !detached, run.mode);
    if files { run.host.disk = !run.host.strict; }
    run.instructions.append(event.directory);
    var child = children::Tracker { .. };
    if !children::init(child, run, task, event.key) {
        sync::cancel_token_release(run.cancel);
        agent::settle(event.mailbox, false, effects::UNAVAILABLE);
        return false;
    }
    let rule = json::member(task, "output_schema");
    let document = if rule { value::encode(rule) } else { str("") };
    let child_prompt = agent::child_prompt(task, event.task_prefix);
    var slot = ActiveChild { uid: child.task, epoch: epoch, detached: detached,
        mailbox: event.mailbox, gate: sync::atomic_i64_new(), stop: run.cancel, .. };
    slot.signature.append(event.metadata);
    let work = agent::BranchWork { started: child.started, monotonic: child.monotonic,
        session: child.session, task: child.task, call: child.call[..], directory: child.directory[..],
        spawn: child.spawn[..], prompt: child_prompt[..], verification: verification,
        steps: steps, schema: document[..], scoped: limited, permissions: rules[..],
        files: files, prefix: event.task_prefix.messages[..], group: event.token, gate: slot.gate };
    spawn.append(child.spawn[..]);
    slot.thread = thread_spawn(agent::child_worker, copy(run), copy(work));
    if detached {
        slot.mailbox = channel::ByteChannel { id: 0 };
        agent::settle(event.mailbox, true, str("{\"task_id\":\"", child.task[..], "\",\"child_session_id\":\"", child.session[..],
            "\",\"status\":\"running\",\"background\":true}"));
    }
    s.children.push(slot);
    return true;
}

fn finish(s: Family&, index: i64, event: const agent::Event&) -> bool {
    var slot = s.children[index];
    thread_wait(slot.thread);
    sync::atomic_i64_free(slot.gate);
    sync::cancel_token_release(slot.stop);
    if !slot.detached {
        let message = str("Task ", slot.uid[..], if event.turns == 1 { " completed\n" } else { " failed or cancelled\n" }, event.metadata);
        agent::settle(slot.mailbox, event.turns == 1, message, event.usage);
    }
    if index + 1 < s.children.len { s.children[index] = s.children[s.children.len - 1]; }
    s.children.pop();
    return slot.detached;
}
