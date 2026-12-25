namespace sdk;
import std;
import channel;
import aster_core;
import .sdk;

// The host owns handler threads and inboxes. Publishing a new policy only
// between turns keeps its lifetime aligned with all nested invocations.
fn governance_idle(app: const Agent&, id: i64) -> bool {
    if !valid(app, id) || app.sessions[id].active || app.sessions[id].family.children.len > 0 { return false; }
    for ticket in app.extraction { if ticket.thread >= 0 && ticket.owner == id { return false; } }
    return true;
}

fn set_budget_guard(app: Agent&, id: i64, handler: governance::Handler = governance::Handler { .. }) -> bool {
    if !governance_idle(app, id) || (handler.inbox.id != 0 && !governance::valid_handler(handler)) { return false; }
    app.sessions[id].budget = handler;
    return true;
}

fn budget_guard(app: const Agent&, id: i64) -> governance::Handler {
    if !valid(app, id) { return governance::Handler { .. }; }
    return app.sessions[id].budget;
}

fn hook_count(app: const Agent&, id: i64) -> i64 {
    if !valid(app, id) { return 0; }
    var count = 0;
    for entry in app.hooks { if entry.owner == id { count++; } }
    return count;
}

fn hook_index(app: const Agent&, id: i64, name: const u8[:]) -> i64 {
    for record, i in app.hooks {
        if record.owner == id && name == record.hook.id[..] { return i; }
    }
    return -1;
}

fn register_hook(app: Agent&, id: i64, hook: governance::Hook) -> bool {
    if !governance_idle(app, id) || hook_count(app, id) >= 128 || hook.id.len == 0 || !config::clean(hook.id) ||
       hook.retries < 0 || hook.retries > 16 || hook.phase < governance::PRE_TOOL_USE ||
       hook.phase > governance::POST_COMPACT || hook_index(app, id, hook.id) >= 0 ||
       (hook.handler.inbox.id != 0 && !governance::valid_handler(hook.handler)) { return false; }
    app.hooks.push(governance::Registration { owner: id, hook: hook });
    return true;
}

fn register_hook_handler(app: Agent&, id: i64, name: const u8[:], handler: governance::Handler) -> bool {
    if !governance_idle(app, id) || !governance::valid_handler(handler) { return false; }
    let index = hook_index(app, id, name);
    if index < 0 { return false; }
    app.hooks[index].hook.handler = handler;
    return true;
}

fn unregister_hook_handler(app: Agent&, id: i64, name: const u8[:]) -> bool {
    if !governance_idle(app, id) { return false; }
    let index = hook_index(app, id, name);
    if index < 0 { return false; }
    app.hooks[index].hook.handler = governance::Handler { .. };
    return true;
}

fn unregister_hook(app: Agent&, id: i64, name: const u8[:]) -> bool {
    return governance_idle(app, id) && name.len > 0 && governance::remove(app.hooks, id, name);
}
