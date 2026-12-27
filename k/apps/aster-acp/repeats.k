// The ACP owner thread holds the schedules. Closing the connection discards
// them, and uses the ordinary task cancellation path for in-flight children.
import std;
import json;
import sync;
import channel;
import crypto;
import text.unicode;
import aster_core;
import aster_core.recurring;
import .protocol;

fn repeat_list(server: const Server&, owner: i64) -> u8[>..] {
    var out: u8[>..] = [];
    let now = clock_ns() / 1000000;
    for job in server.repeats {
        if job.owner != owner { continue; }
        format(out, "loop-", job.number, "  every ", job.period / 1000, "s  ",
            if job.child.len > 0 { "running" } else { "waiting" },
            "  next in ", max(0, job.next - now + 999) / 1000, "s  ",
            unicode::truncate_utf8(job.prompt, 240), "\n");
    }
    return out;
}

fn cancel_repeat(server: Server&, owner: i64, id: const u8[:]) -> bool {
    for job, index in server.repeats {
        if job.owner != owner || str("loop-", job.number)[..] != id { continue; }
        if job.child.len > 0 { taskhost::cancel_task(server.sessions[owner].family, false, job.child); }
        recurring::erase(server.repeats, index);
        return true;
    }
    return false;
}

fn repeat_request(server: Server&, owner: i64, arg: const u8[:]) -> u8[>..] {
    let s: Session& = server.sessions[owner];
    if !s.session_loops { return str("Session loops are unavailable."); }
    if arg.len == 0 || arg == "list" || arg == "status" {
        let active = repeat_list(server, owner);
        return str(if active.len == 0 { "No scheduled loops.\n" } else { active[..] },
            "/loop 5m <prompt>   /loop cancel <id>\nLoops run in isolated read-only tasks until session close or 7 days.");
    }
    let action, param = commands::parts(arg);
    if action == "cancel" || action == "stop" {
        if cancel_repeat(server, owner, param) { return str("Cancelled ", param, "."); }
        return str("No such loop in this session.");
    }
    let seconds, prompt = recurring::parse(arg);
    if seconds == 0 { return str("How often? Add an interval, e.g. /loop 5m <prompt>."); }
    if seconds < 0 { return str("Use /loop 5m <prompt> or /loop <prompt> every hour (up to 7 days)."); }
    if permissions::restricted(s.denies, "task") || permissions::matches(s.denies, "task", true) {
        return str("Tasks are disabled for this session.");
    }
    if recurring::count(server.repeats, owner) >= recurring::LIMIT { return str("At most 50 active loops per session."); }
    let now = clock_ns() / 1000000;
    server.repeat_serial++;
    var job = recurring::Job { owner: owner, number: server.repeat_serial, model: s.model, effort: s.effort,
        period: seconds * 1000, next: now, expires: now + recurring::WEEK * 1000, .. };
    job.prompt.append(prompt);
    server.repeats.push(job);
    return str("Scheduled loop-", job.number, " every ", seconds, "s. First run now in a separate read-only task.\n",
        "Expires at session close or in 7 days. Cancel with /loop cancel loop-", job.number, ".");
}

fn repeat_update(s: const Session&, number: i64, status: const u8[:], text: const u8[:]) {
    update(s, str("{\"sessionUpdate\":\"loop_result\",\"id\":\"loop-", number, "\",\"status\":\"", status,
        "\",\"text\":", value::quoted(unicode::truncate_utf8(text, 16384))[..], "}"), "", true, false, true);
}

fn start_repeat(server: Server&, cat: const config::Catalog&, index: i64) -> bool {
    let job = server.repeats[index];
    let s: Session& = server.sessions[job.owner];
    if !s.session_loops || s.id.len == 0 || job.model < 0 || job.model >= cat.models.len ||
       permissions::restricted(s.denies, "task") || permissions::matches(s.denies, "task", true) { return false; }
    let selected = cat.models[job.model];
    let token = sync::cancel_token_new();
    defer sync::cancel_token_release(token);
    var run = agent::Run { owner: job.owner, session: s.id, workspace: s.workspace, client_workspace: s.client_workspace,
        root: s.state, directory: s.directory, model: selected, provider: cat.providers[selected.provider],
        role: "", mode: 1, cancel: token, replies: channel::ByteChannel { id: 0 }, english_ui: server.english_ui,
        effort: job.effort, denies: s.denies, allows: s.allows, governance: copy(server.governance), .. };
    let task = str("{\"agent\":\"explore\",\"background\":true,\"description\":\"loop-", job.number,
        "\",\"prompt\":", value::quoted(job.prompt)[..], "}");
    var digest: u8[>..] = [];
    crypto::sha256_hex(task, digest);
    let mailbox = channel::open_bytes(1);
    defer channel::release(mailbox);
    let event = agent::Event { kind: agent::TASK_START, owner: job.owner, token: sync::cancel_token_none(), data: task[..],
        metadata: digest[..], mailbox: mailbox, .. };
    var spawn: u8[>..] = [];
    // A user cancelling a foreground turn must not cancel a separate loop.
    if !taskhost::start(s.family, -1, run, event, spawn) { return false; }
    server.repeats[index].child = s.family.children[s.family.children.len-1].uid;
    taskview::observe(server.task_views, s.id, spawn);
    update(s, spawn, "", true, false, true);
    server.running++;
    return true;
}

fn repeat_deadline(server: Server&, cat: const config::Catalog&) -> i64 {
    let now = clock_ns() / 1000000;
    var wait = 60000;
    var index = server.repeats.len;
    while index > 0 {
        index--;
        let owner = server.repeats[index].owner;
        let number = server.repeats[index].number;
        if now >= server.repeats[index].expires {
            repeat_update(server.sessions[owner], number, "expired", "Reached the 7 day limit.");
            recurring::erase(server.repeats, index);
            continue;
        }
        if recurring::due(server.repeats[index], now) && !start_repeat(server, cat, index) {
            repeat_update(server.sessions[owner], number, "stopped", "Cannot start the background task.");
            recurring::erase(server.repeats, index);
            continue;
        }
        wait = min(wait, min(server.repeats[index].expires, server.repeats[index].next) - now);
    }
    return max(1, wait);
}

fn repeat_finished(server: Server&, event: const agent::Event&) {
    for job, i in server.repeats {
        if job.owner != event.owner || job.child[..] != event.key { continue; }
        server.repeats[i].child.clear();
        repeat_update(server.sessions[event.owner], job.number,
            if event.turns == 1 { "completed" } else { "failed" }, event.metadata);
        return;
    }
}
