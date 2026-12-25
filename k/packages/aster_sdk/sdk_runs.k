namespace sdk;
import std;
import os;
import sync;
import aster_core;
import .traces;
import .sdk;

fn set_retention_limits(app: Agent&, id: i64, runs: i64, events: i64, bytes: i64) -> bool {
    if !valid(app, id) || app.sessions[id].active || runs < 1 || events < 0 || bytes < 0 { return false; }
    app.sessions[id].limits = runview::Limits { runs: runs, events: events, bytes: bytes };
    runview::retire(app.views, app.blocks, id, runs);
    return true;
}

fn runs(app: const Agent&, id: i64) -> u8[>..] {
    if !valid(app, id) { return str(""); }
    var out = str("[");
    for item in app.views {
        if item.owner != id { continue; }
        if out.len > 1 { out.push(','); }
        out.append(runview::snapshot(item, app.blocks));
    }
    out.push(']');
    return out;
}

fn run_snapshot(app: const Agent&, id: i64, run_id: const u8[:]) -> u8[>..] {
    if !valid(app, id) { return str(""); }
    let i = runview::find_run(app.views, id, run_id);
    if i < 0 { return str(""); }
    return runview::snapshot(app.views[i], app.blocks);
}

fn run_events(app: const Agent&, id: i64, run_id: const u8[:]) -> u8[>..] {
    if !valid(app, id) { return str(""); }
    let i = runview::find_run(app.views, id, run_id);
    if i < 0 { return str(""); }
    return runview::page(app.views[i], app.blocks, -1, app.views[i].total, true);
}

fn run_event_page(app: const Agent&, id: i64, run_id: const u8[:], after: i64 = -1, limit: i64 = 100) -> u8[>..] {
    if !valid(app, id) { return str(""); }
    let i = runview::find_run(app.views, id, run_id);
    if i < 0 { return str(""); }
    return runview::page(app.views[i], app.blocks, after, limit, false);
}

fn cancel_run(app: Agent&, id: i64, run_id: const u8[:]) -> bool {
    let state, active = run_control_snapshot(app, id);
    return active && state.active && state.run_id[..] == run_id && cancel(app, id, state.epoch);
}

fn active_tools(app: const Agent&, id: i64) -> u8[>..] {
    if !valid(app, id) { return str(""); }
    var out = str("[");
    for call in app.active_calls {
        if call.owner != id { continue; }
        if out.len > 1 { out.push(','); }
        format(out, "{\"id\":", value::quoted(call.id)[..], ",\"name\":", value::quoted(call.name)[..],
            ",\"started_at_ms\":", call.started, "}");
    }
    out.push(']');
    return out;
}

fn pending_confirmations(app: const Agent&, id: i64) -> u8[>..] {
    if !valid(app, id) { return str(""); }
    let s = app.sessions[id];
    if !s.active || s.pending.len == 0 || sync::cancel_token_is_canceled(s.cancel) { return str("[]"); }
    let now = time_ns()/1000000;
    for item in app.confirmations {
        if item.owner != id || item.epoch != s.epoch || item.key != s.pending[..] { continue; }
        if item.expires > 0 && item.expires <= now { return str("[]"); }
        let remaining = if item.expires == 0 { 0 } else { item.expires-now };
        return str("[{\"tool_id\":", value::quoted(item.key)[..], ",\"tool_name\":", value::quoted(item.name)[..],
            ",\"args\":", item.args, ",\"remaining_ms\":", remaining, "}]");
    }
    return str("[]");
}

// Cancellation uses the same event reducer as stream(). Hold events for other
// owners until their consumer asks, and do not apply those events a second time.
fn cancel_run_and_wait_for_release(app: Agent&, id: i64, run_id: const u8[:], timeout_ms: i64 = 5000) -> bool {
    if timeout_ms <= 0 || timeout_ms > 60000 || !cancel_run(app, id, run_id) { return false; }
    let until = clock_ns() + timeout_ms * 1000000;
    while app.sessions[id].active {
        let remaining = until - clock_ns();
        if remaining <= 0 || app.deferred_updates.len >= 4096 { return false; }
        let update, ready = pump(app, min(20, (remaining + 999999) / 1000000));
        if ready && update.owner != id { app.deferred_updates.push(copy(update)); }
    }
    return true;
}
