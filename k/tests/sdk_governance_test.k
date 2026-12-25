import std;
import os;
import sync;
import channel;
import aster_core;
import aster_sdk;
import .sdk_fixture;

thread_fn policy_worker(inbox: channel::Channel<governance::Event>, observations: channel::ByteChannel) {
    var history: u8[>..] = [];
    var attempt = 0;
    loop {
        let event, ready = governance::receive(inbox);
        if ready < 0 { break; }
        if ready == 0 { sleep_ms(1); continue; }
        format(history, if event.budget { "budget" } else { event.hook }, "/", event.phase,
            "/", event.tool, if event.success { "+" } else { "-" }, " ");
        var action = governance::ALLOW;
        if event.hook == "retry" && attempt == 0 { action = governance::RETRY; attempt++; }
        if event.hook == "first" { action = governance::SKIP; }
        if event.hook == "block" || (event.budget && (event.tool == "bash" || event.phase == governance::GENERATE_START)) {
            action = governance::DENY;
        }
        if event.budget && event.tool == "write" { action = governance::SOFT_LIMIT; }
        governance::respond(event, governance::Decision { action: action, .. });
    }
    channel::try_send(observations, history);
}

fn test_sdk_hook_budget_order_scope_and_nested_denial() {
    var app = sdk::Agent { .. };
    var dir: u8[>..] = [];
    let id = local_sdk(app, dir);
    defer os::remove_dir_all(dir);
    let inbox = channel::open<governance::Event>(8, 131072);
    let mailbox = channel::open_bytes(1, 8192);
    let worker = thread_spawn(policy_worker, inbox, mailbox);
    let handler = governance::Handler { inbox: inbox, timeout_ms: 2500 };
    assert(sdk::set_budget_guard(app, id, handler));
    assert(sdk::budget_guard(app, id).inbox.id == inbox.id);
    let blocker = governance::Hook { id: "block", phase: governance::PRE_TOOL_USE, tool: "write", .. };
    assert(sdk::register_hook(app, id, blocker));
    assert(!sdk::register_hook(app, id, blocker));
    assert(sdk::register_hook_handler(app, id, "block", handler));
    assert(sdk::register_hook(app, id, governance::Hook { id: "first", phase: governance::PRE_TOOL_USE,
        tool: "write", priority: 9, handler: handler, .. }));
    assert(sdk::register_hook(app, id, governance::Hook { id: "retry", phase: governance::PRE_TOOL_USE,
        tool: "write", priority: 1, retries: 1, handler: handler, .. }));
    assert(sdk::register_hook(app, id, governance::Hook { id: "post", phase: governance::POST_TOOL_USE,
        tool: "write", handler: handler, .. }));
    assert(sdk::hook_count(app, id) == 4);
    var out: u8[>..] = [];
    assert(sdk::write_file(app, id, "yes.txt", "ok", out));
    assert(sdk::unregister_hook(app, id, "first") && sdk::unregister_hook(app, id, "retry"));
    let args = """{"invocations":[{"id":"n","tool":"write","args":{"file_path":"nested.txt","content":"forbidden"}}]}""";
    assert(!sdk::tool(app, id, "batch", args, out));
    assert(!sdk::bash(app, id, "echo no > shell.txt", out));
    assert(!sdk::write_file(app, id, "blocked.txt", "bad", out));
    for name in ["blocked.txt", "nested.txt", "shell.txt"] {
        assert(stat_kind(config::join_path(dir, name), false) == 0);
    }
    let other = sdk::session(app);
    assert(sdk::hook_count(app, other) == 0 && sdk::budget_guard(app, other).inbox.id == 0);
    assert(sdk::write_file(app, other, "allowed.txt", "ok", out));
    assert(sdk::set_budget_guard(app, id));
    assert(sdk::unregister_hook(app, id, "block"));
    assert(sdk::unregister_hook(app, id, "post"));
    sdk::close(app);
    channel::close(inbox);
    thread_wait(worker);
    var trace: u8[>..] = [];
    assert(channel::try_recv(mailbox, trace) == 1);
    channel::release(mailbox);
    channel::release(inbox);
    assert(trace[..] == "budget/1/write- retry/1/write- retry/1/write- first/1/write- post/2/write+ budget/1/batch- budget/1/write- block/1/write- post/2/write- budget/1/bash- budget/1/write- block/1/write- post/2/write- ");
}

fn test_sdk_closed_timeout_and_stale_hook_reply_cannot_approve() {
    var app = sdk::Agent { .. };
    var dir: u8[>..] = [];
    let id = local_sdk(app, dir);
    defer os::remove_dir_all(dir);
    let inbox = channel::open<governance::Event>(8, 131072);
    let handler = governance::Handler { inbox: inbox, timeout_ms: 25 };
    assert(sdk::register_hook(app, id, governance::Hook { id: "hold", phase: governance::PRE_TOOL_USE,
        handler: handler, .. }));
    var out: u8[>..] = [];
    assert(!sdk::write_file(app, id, "blocked.txt", "x", out));
    let event, ok = governance::receive(inbox);
    assert(ok == 1 && event.session == app.sessions[id].session[..]);
    assert(!governance::respond(event, governance::Decision { action: governance::ALLOW, .. }));
    channel::close(inbox);
    assert(!sdk::write_file(app, id, "blocked.txt", "y", out));
    assert(!sdk::set_budget_guard(app, id, handler));
    assert(stat_kind(config::join_path(dir, "blocked.txt"), false) == 0);
    assert(sdk::unregister_hook_handler(app, id, "hold"));
    assert(sdk::tool_with_events(app, id, "write", """{"file_path":"allowed.txt","content":"z"}"""));
    var notifications = 0;
    while app.sessions[id].active {
        let e, ready = sdk::stream(app);
        if ready && e.kind == agent::HOST_HOOK_EVENT && e.key == "hold" { notifications++; }
    }
    assert(notifications == 1 && stat_kind(config::join_path(dir, "allowed.txt"), false) == 1);
    sdk::close(app);
    channel::release(inbox);
}

fn test_sdk_model_guard_stops_before_transport_and_reports_no_usage() {
    var app = sdk::Agent { .. };
    var dir: u8[>..] = [];
    let id = local_sdk(app, dir);
    defer os::remove_dir_all(dir);
    let inbox = channel::open<governance::Event>(8, 131072);
    let mailbox = channel::open_bytes(1, 8192);
    let worker = thread_spawn(policy_worker, inbox, mailbox);
    let handler = governance::Handler { inbox: inbox, timeout_ms: 1500 };
    assert(sdk::set_budget_guard(app, id, handler));
    assert(sdk::send(app, id, "never transmitted"));
    assert(!sdk::set_budget_guard(app, id));
    var refused = false;
    while app.sessions[id].active {
        let event, ok = sdk::stream(app);
        if ok && event.kind == agent::ERROR && find(event.data, "Budget guard") >= 0 { refused = true; }
    }
    assert(refused && app.sessions[id].totals.calls == 0);
    sdk::close(app);
    channel::close(inbox);
    thread_wait(worker);
    var trace: u8[>..] = [];
    assert(channel::try_recv(mailbox, trace) == 1 && trace[..] == "budget/3/- ");
    channel::release(inbox);
    channel::release(mailbox);
}
