// In-process SDK handlers receive typed messages. A fresh, single-use reply
// channel prevents a delayed approval from authorizing a subsequent request.
namespace governance;
import std;
import sync;
import channel;
import .policy;

const PRE_TOOL_USE = 1;
const POST_TOOL_USE = 2;
const GENERATE_START = 3;
const GENERATE_END = 4;
const PERMISSION_REQUEST = 5;
const PRE_PROMPT = 6;
const POST_RESPONSE = 7;
const PRE_COMPACT = 8;
const POST_COMPACT = 9;

const ALLOW = 0;
const DENY = 1;
const SKIP = 2;
const SOFT_LIMIT = 3;
const RETRY = 4;

struct Decision {
    action: i64 = DENY,
    delay_ms: i64 = 0,
    reason: u8[..1024] = "",
}

struct Event {
    session: u8[],
    hook: u8[] = "",
    budget: bool = false,
    phase: i64,
    tool: u8[] = "",
    payload: u8[] = "",
    success: bool = false,
    estimated_prompt_tokens: i64 = 0,
    input: i64 = 0,
    output: i64 = 0,
    cached: i64 = 0,
    reply: channel::Channel<Decision> = channel::Channel<Decision> { id: 0 },
}

struct Handler {
    inbox: channel::Channel<Event> = channel::Channel<Event> { id: 0 },
    timeout_ms: i64 = 30000,
}

struct Hook {
    id: u8[..128] = "",
    phase: i64,
    tool: u8[..128] = "",
    priority: i64 = 100,
    retries: i64 = 0,
    handler: Handler = Handler { .. },
}

struct Registration {
    owner: i64,
    hook: Hook,
}

struct Rules {
    budget: Handler = Handler { .. },
    hooks: Hook[] = [],
}

fn valid_handler(handler: const Handler&) -> bool {
    return handler.inbox.id != 0 && !channel::is_closed(handler.inbox) &&
        handler.timeout_ms > 0 && handler.timeout_ms <= 600000;
}

fn remove(all: Registration[>..]&, owner: i64, name: const u8[:]) -> bool {
    var write = 0;
    for i in all.len {
        let row = all[i];
        if row.owner == owner && (name.len == 0 || row.hook.id[..] == name) { continue; }
        if write < i { all[write] = row; }
        write++;
    }
    let changed = write != all.len;
    while all.len > write { all.pop(); }
    return changed;
}

fn enabled(rules: const Rules&) -> bool {
    return rules.budget.inbox.id != 0 || rules.hooks.len > 0;
}

fn select(all: const Registration[:], owner: i64, budget: Handler) -> Rules {
    var hooks: Hook[>..] = [];
    for record in all {
        if record.owner != owner { continue; }
        var i = hooks.len;
        hooks.push(record.hook);
        while i > 0 && hooks[i-1].priority > record.hook.priority {
            hooks[i] = hooks[i-1];
            i--;
        }
        hooks[i] = record.hook;
    }
    return Rules { budget: budget, hooks: hooks[..] };
}

fn respond(event: const Event&, decision: Decision) -> bool {
    return event.reply.id != 0 && channel::try_send(event.reply, decision) == 1;
}

fn receive(inbox: channel::Channel<Event>) -> Event, i64 {
    let reading = channel::try_recv_any(inbox);
    match reading {
        Value v => { return copy(v.item), 1; },
        Empty => { return Event { session: "", phase: 0, .. }, 0; },
        Closed => { return Event { session: "", phase: 0, .. }, -1; },
    }
}

fn dispatch(handler: const Handler&, event: const Event&, id: const u8[:], budget: bool,
            cancel: sync::CancelToken, deadline: i64) -> Decision {
    if !valid_handler(handler) || clock_ns() >= deadline || sync::cancel_token_is_canceled(cancel) {
        return Decision { reason: "Host guard unavailable", .. };
    }
    let reply = channel::open<Decision>(1, 2048);
    if reply.id == 0 { return Decision { reason: "Host guard unavailable", .. }; }
    defer channel::release(reply);
    let message = Event { session: copy(event.session), hook: id, budget: budget, phase: event.phase,
        tool: copy(event.tool), payload: copy(event.payload), success: event.success,
        estimated_prompt_tokens: event.estimated_prompt_tokens, input: event.input,
        output: event.output, cached: event.cached, reply: reply };
    if channel::try_send(handler.inbox, copy(message)) != 1 {
        return Decision { reason: "Host guard queue unavailable", .. };
    }
    while !sync::cancel_token_is_canceled(cancel) && clock_ns() < deadline {
        let result, ready = channel::try_recv(reply);
        if ready > 0 { return result; }
        if ready < 0 || channel::is_closed(handler.inbox) { break; }
        sleep_ms(1);
    }
    return Decision { reason: "Host guard did not reply", .. };
}

fn allowed(rules: const Rules&, event: const Event&, token: sync::CancelToken, problem: u8[>..]&) -> bool {
    if rules.budget.inbox.id != 0 && (event.phase == PRE_TOOL_USE || event.phase == GENERATE_START || event.phase == GENERATE_END) {
        let decision = dispatch(rules.budget, event, "", true, token, clock_ns() + rules.budget.timeout_ms * 1000000);
        if !policy::host_decision(true, sync::cancel_token_is_canceled(token), true, decision.action) {
            problem.append("Budget guard refused the operation");
            if decision.reason.len > 0 { format(problem, ". ", decision.reason[..]); }
            return false;
        }
    }
    for hook in rules.hooks {
        if hook.phase != event.phase || (hook.tool.len > 0 && hook.tool[..] != event.tool) { continue; }
        if hook.handler.inbox.id == 0 { continue; }
        let deadline = clock_ns() + hook.handler.timeout_ms * 1000000;
        var retries = 0;
        loop {
            let answer = dispatch(hook.handler, event, hook.id, false, token, deadline);
            if answer.action == RETRY && retries < hook.retries && answer.delay_ms >= 0 &&
               answer.delay_ms <= hook.handler.timeout_ms {
                let until = min(deadline, clock_ns() + answer.delay_ms * 1000000);
                while clock_ns() < until && !sync::cancel_token_is_canceled(token) { sleep_ms(1); }
                retries++;
                continue;
            }
            if !policy::host_decision(true, sync::cancel_token_is_canceled(token), false, answer.action) {
                format(problem, "Operation blocked by hook ", hook.id[..]);
                if answer.reason.len > 0 { format(problem, ". ", answer.reason[..]); }
                return false;
            }
            if answer.action == SKIP { return true; }
            break;
        }
    }
    return true;
}
