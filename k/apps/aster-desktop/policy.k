// Pure transition predicates for the K Desktop Host.
// Verified by the K compiler built-in prover and cross-checked with Z3.
namespace desktop_policy;

// Connection authentication gate:
// - Before app.hello completes, only app.hello is permitted.
// - After app.hello completes, repeated app.hello is rejected.
// - When a secret is configured, app.hello succeeds iff already authenticated or token matches.
fn rpc_allowed(secret_present: bool, authenticated: bool, hello_done: bool, is_hello: bool, token_matches: bool) -> bool
    ensures hello_first: hello_done || is_hello || !result
    ensures no_repeat_hello: !hello_done || !is_hello || !result
    ensures auth_required: !secret_present || authenticated || token_matches || !result
    ensures non_hello_open: !hello_done || is_hello || (secret_present && !authenticated) || result
{
    if !hello_done {
        if !is_hello { return false; }
        if secret_present && !authenticated && !token_matches { return false; }
        return true;
    }
    if is_hello { return false; }
    if secret_present && !authenticated { return false; }
    return true;
}

// Per-thread monotonic sequence allocator (bounded to prevent overflow).
fn seq_next(current: i64) -> i64
    requires valid: current >= 0 && current < 1000000000
    ensures monotonic: result == current + 1 && result > current
{
    return current + 1;
}

// Subscription delivery guard: events are delivered only to authenticated,
// hello-completed connections subscribed to the thread, strictly after last_seq.
fn event_deliverable(hello_done: bool, subscribed: bool, last_seq: i64, event_seq: i64) -> bool
    ensures needs_hello: hello_done || !result
    ensures needs_sub: subscribed || !result
    ensures strict_order: !result || (last_seq >= 0 && event_seq > last_seq)
    ensures deliverable: !hello_done || !subscribed || last_seq < 0 || event_seq <= last_seq || result
{
    return hello_done && subscribed && last_seq >= 0 && event_seq > last_seq;
}

// Conditional Office package replacement (PUT /api/workspace/file).
// Never overwrites a stale revision, a read-only file, an invalid archive, or a save that drops parts.
fn office_replace_allowed(authenticated: bool, has_if_match: bool, same_revision: bool, writable: bool, valid_archive: bool, parts_preserved: bool) -> bool
    ensures needs_auth: authenticated || !result
    ensures needs_precondition: has_if_match || !result
    ensures no_stale_overwrite: same_revision || !result
    ensures no_readonly_write: writable || !result
    ensures archive_integrity: (valid_archive && parts_preserved) || !result
    ensures complete: !authenticated || !has_if_match || !same_revision || !writable || !valid_archive || !parts_preserved || result
{
    return authenticated && has_if_match && same_revision && writable && valid_archive && parts_preserved;
}

// Workspace containment guard for file writes.
fn path_within_workspace(same_root: bool, under_slash: bool, under_backslash: bool) -> bool
    ensures contained: !result || same_root || under_slash || under_backslash
    ensures complete: (!same_root && !under_slash && !under_backslash) || result
{
    return same_root || under_slash || under_backslash;
}

// Thread turn lifecycle states:
// 0 = Idle, 1 = Running, 2 = AwaitingInput, 3 = Stopping
// Actions:
// 0 = StartTurn, 1 = RequestInput, 2 = ResolveInput, 3 = Interrupt, 4 = TurnComplete
// Returns next state (0..3) or -1 if the transition is invalid.
fn turn_next(state: i64, action: i64) -> i64
    requires valid_state: state >= 0 && state <= 3
    requires valid_action: action >= 0 && action <= 4
    ensures bounded: result == -1 || (result >= 0 && result <= 3)
    ensures no_double_start: action != 0 || state == 0 || result == -1
    ensures start_runs: action != 0 || state != 0 || result == 1
    ensures input_only_when_running: action != 1 || state == 1 || result == -1
    ensures resolve_only_when_awaiting: action != 2 || state == 2 || result == -1
    ensures interrupt_idle_noop: action != 3 || state != 0 || result == -1
    ensures interrupt_stops: action != 3 || (state != 1 && state != 2) || result == 3
    ensures complete_settles: action != 4 || state == 0 || result == 0
{
    if action == 0 {
        return if state == 0 { 1 } else { -1 };
    }
    if action == 1 {
        return if state == 1 { 2 } else { -1 };
    }
    if action == 2 {
        return if state == 2 { 1 } else { -1 };
    }
    if action == 3 {
        if state == 1 || state == 2 { return 3; }
        if state == 3 { return 3; }
        return -1;
    }
    if state == 0 { return -1; }
    return 0;
}

// Concurrency slot reservation for HTTP/WebSocket connections (bounded to 64).
fn slot_admitted(active: i64, capacity: i64) -> bool
    requires valid_cap: capacity > 0 && capacity <= 64
    ensures bounded: !result || (active >= 0 && active < capacity)
    ensures available: active < 0 || active >= capacity || result
{
    return active >= 0 && active < capacity;
}
